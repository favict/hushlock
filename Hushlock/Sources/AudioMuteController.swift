import CoreAudio
import Foundation
import os

private let log = Logger(subsystem: "io.github.favict.Hushlock", category: "audio")

/// Which input devices a mute applies to.
enum MuteScope: String {
    /// Every input device that can be muted. An app that switches to another
    /// microphone stays muted (this closes the "pick another input" bypass).
    case allInputs
    /// Only the system default input device.
    case defaultInput
}

/// How a given device is muted.
enum MuteMethod: Equatable {
    /// Real device mute (`kAudioDevicePropertyMute`).
    case hardware
    /// Fallback: input gain (`kAudioDevicePropertyVolumeScalar`) driven to exactly 0.
    case gain
    /// Neither property is usable: this device cannot be muted from CoreAudio.
    case unsupported

}

/// A fresh read of one device. Only `.muted` counts as muted.
enum Reading: Equatable {
    case muted
    case live
    /// Some channels muted, others not.
    case partial
    /// A read failed, or the device cannot be muted.
    case unknown
}

/// Overall microphone state, built only from fresh reads.
enum MicState: Equatable {
    case noInput
    case live
    /// Every target input read back as muted, and every one of them is being watched.
    case muted(usesGainFallback: Bool)
    /// Some inputs muted, some not, some unreadable, or changes could go unnoticed.
    case mixed

    var isMuted: Bool { if case .muted = self { return true } else { return false } }
}

struct InputDevice {
    let id: AudioObjectID
    let uid: String
    let name: String
    let channels: Int
    /// Elements with a settable mute (main element, or every channel).
    let muteElements: [AudioObjectPropertyElement]
    /// Elements with a settable input volume (main element, or every channel).
    let volumeElements: [AudioObjectPropertyElement]

    /// The exact set of properties we read; listeners are rebuilt when it changes.
    var watchSignature: String {
        "m" + muteElements.map(String.init).joined(separator: ",") + "|v" + volumeElements.map(String.init).joined(separator: ",")
    }
}

struct DeviceStatus {
    let name: String
    let isDefault: Bool
    let isTarget: Bool
    let method: MuteMethod
    let reading: Reading
    let monitored: Bool
    /// Has an input volume (gain) control, whether or not the fallback may use it.
    let hasVolume: Bool
}

/// Event-driven controller for input-device mute. Everything runs on the main queue;
/// CoreAudio property listeners deliver changes, so nothing is polled.
///
/// Rules:
/// * State is rebuilt from fresh reads. `.muted` means every target read back muted *and* is
///   being watched, so the indicator can never outlive the subscription that justifies it.
/// * Every write is part of an action that records, per device, what it expects to read back.
///   Outside-change detection is paused until it is verified, and a failed verdict stays
///   visible until the state actually changes or the next action.
/// * Hushlock only gives back what it took: hardware mute per channel, and saved gains.
///   Something is given back only after an explicit unmute or a scope change, never because
///   another app unmuted a different microphone.
final class AudioMuteController {
    // MARK: settings

    var scope: MuteScope {
        didSet {
            guard scope != oldValue else { return }
            UserDefaults.standard.set(scope.rawValue, forKey: Keys.scope)
            resync(reason: "scope changed")
        }
    }

    /// When true, devices without a settable mute are silenced by setting their input gain
    /// to 0. Off by default: it is a fallback, not a real mute, and must be chosen explicitly.
    var gainFallbackEnabled: Bool {
        didSet {
            guard gainFallbackEnabled != oldValue else { return }
            UserDefaults.standard.set(gainFallbackEnabled, forKey: Keys.gainFallback)
            if !gainFallbackEnabled { owedGainRestores.formUnion(gains.entries.keys) }
            resync(reason: "gain fallback changed")   // resync restores gains no longer allowed
        }
    }

    // MARK: outputs

    /// Called whenever the state, problem or device list changes.
    var onChange: (() -> Void)?
    /// Called when an action could not be verified.
    var onActionFailed: (() -> Void)?

    private(set) var state: MicState = .noInput
    /// Why the last action could not be verified, one sentence per issue, if it could not.
    private(set) var problems: [String] = []
    var problem: String? { problems.isEmpty ? nil : problems.joined(separator: "; ") }
    static func cantMuteDefault(_ name: String) -> String {
        "Your default microphone, \u{201C}\(name)\u{201D}, can\u{2019}t be muted"
    }
    /// What the key will do next: true = the next press unmutes.
    private(set) var engaged = false

    /// What could make a change go unnoticed (listener registration or discovery failed).
    var unmonitoredDevices: [String] {
        var names = devices.filter { deviceListeners[$0.id] == nil }.map(\.name)
        if !systemMonitoringOK { names.append("the microphone list") }
        if discoveryIncomplete { names.append("a microphone that couldn\u{2019}t be read") }
        if defaultUnreadable { names.append("the default microphone") }
        return names
    }

    var deviceStatuses: [DeviceStatus] {
        devices.map { d in
            DeviceStatus(name: d.name, isDefault: d.id == defaultInputID, isTarget: isTarget(d),
                         method: method(for: d), reading: reading(d), monitored: deviceListeners[d.id] != nil,
                         hasVolume: !d.volumeElements.isEmpty)
        }
    }

    // MARK: internal state

    /// What an action expects to read back once its writes have settled, per device UID.
    private struct PendingAction {
        var generation = 0
        var userMute = false                         // key/menu mute: report an unmutable default
        var explicit = false                         // a key/menu command, not a repair
        var expectMuted: Set<String> = []
        var expectLive: Set<String> = []
        var expectHardwareReleased: Set<String> = []
        var expectGainRestored: Set<String> = []

        var isEmpty: Bool {
            !userMute && expectMuted.isEmpty && expectLive.isEmpty
                && expectHardwareReleased.isEmpty && expectGainRestored.isEmpty
        }

        mutating func merge(_ o: PendingAction) {
            // The latest explicit command decides whether an unmutable default is reported;
            // a repair keeps whatever the command in flight asked for.
            userMute = o.explicit ? o.userMute : (userMute || o.userMute)
            // A newer expectation about a device replaces an older, opposite one.
            expectMuted.subtract(o.expectLive.union(o.expectHardwareReleased).union(o.expectGainRestored))
            expectLive.subtract(o.expectMuted); expectHardwareReleased.subtract(o.expectMuted); expectGainRestored.subtract(o.expectMuted)
            expectMuted.formUnion(o.expectMuted)
            expectLive.formUnion(o.expectLive)
            expectHardwareReleased.formUnion(o.expectHardwareReleased)
            expectGainRestored.formUnion(o.expectGainRestored)
        }
    }

    private var devices: [InputDevice] = []
    private var defaultInputID: AudioObjectID?
    private var defaultUnreadable = false
    /// The device list itself could not be read: device membership and targets are uncertain.
    private var listUnreadable = false
    private var topologyUncertain: Bool { listUnreadable || defaultUnreadable }
    /// Channels whose hardware mute Hushlock turned on (live -> muted), per device UID.
    /// Kept across disconnects and failed writes until they read back as live.
    private var mutedByUs: [String: Set<AudioObjectPropertyElement>] = [:]
    /// Devices whose owned hardware mutes must be given back (explicit unmute or scope change),
    /// including devices that are currently disconnected.
    private var owedReleases: Set<String> = []
    /// Devices whose saved gains must be given back (explicit unmute, scope change, fallback
    /// turned off). Never because another microphone was unmuted elsewhere.
    private var owedGainRestores: Set<String> = [] {
        // Persisted: an unmute issued while a fallback mic was absent must survive a restart.
        didSet { if owedGainRestores != oldValue { UserDefaults.standard.set(Array(owedGainRestores), forKey: Keys.owedGains) } }
    }
    /// True only while the latest explicit command was a mute. `engaged` also follows outside
    /// changes; only an explicit mute may void a debt to give something back.
    private var engagedByCommand = false
    /// Former targets re-muted to end a push-to-talk hold: muted as before the press, not
    /// owed back by a scope change. Persisted with the saved gains they protect.
    private var keepOutsideScope: Set<String> = [] {
        didSet { if keepOutsideScope != oldValue { UserDefaults.standard.set(Array(keepOutsideScope), forKey: Keys.keepOutside) } }
    }
    /// Devices a push-to-talk release could not re-mute because they were absent: muted as
    /// soon as they return.
    private var owedRemutes: Set<String> = []
    private let gains = GainStore()

    private var actionGeneration = 0
    private var pendingAction: PendingAction?
    private var holdUntil = Date.distantPast
    private var holdWork: DispatchWorkItem?

    private typealias Listener = (address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)
    private var systemListeners: [Listener] = []
    private var systemMonitoringOK = true
    private var deviceListeners: [AudioObjectID: (signature: String, listeners: [Listener])] = [:]
    /// The device list, or a device's channels, UID or controls, could not be read.
    private var discoveryIncomplete = false
    private var recoveryWork: DispatchWorkItem?
    private var recoveryAttempts = 0

    private enum Keys {
        static let scope = "muteScope"
        static let gainFallback = "gainFallbackEnabled"
        static let owedGains = "owedGainRestores"
        static let keepOutside = "keepOutsideScope"
    }

    init() {
        let defaults = UserDefaults.standard
        scope = MuteScope(rawValue: defaults.string(forKey: Keys.scope) ?? "") ?? .allInputs
        gainFallbackEnabled = defaults.bool(forKey: Keys.gainFallback)
        // Only UIDs that still have saved gains mean anything.
        let saved = Set(gains.entries.keys)
        owedGainRestores = Set(defaults.stringArray(forKey: Keys.owedGains) ?? []).intersection(saved)
        keepOutsideScope = Set(defaults.stringArray(forKey: Keys.keepOutside) ?? []).intersection(saved)
    }

    func start() {
        addSystemListeners()
        refreshTopology()
        recompute()
        // Finish anything owed from the last run (e.g. a gain restore for a mic that was absent).
        resync(reason: "startup")
        log.info("started: \(self.devices.count) inputs, state=\(String(describing: self.state), privacy: .public)")
    }

    func stop() {
        recoveryWork?.cancel()
        holdWork?.cancel()
        removeAllListeners()
    }

    // MARK: actions

    func toggle() {
        if nextPressUnmutes { unmuteAll() } else { muteAll() }
    }

    /// What the key does next, from fresh reads: it unmutes only if Hushlock's intent is muted
    /// *and* no target reads live. While live, or partly live, a press always mutes, even
    /// inside a verification window where `engaged` has not caught up with an outside unmute.
    var nextPressUnmutes: Bool {
        guard engaged else { return false }
        let readings = devices.filter { isTarget($0) && method(for: $0) != .unsupported }.map(reading)
        return !readings.contains { $0 == .live || $0 == .partial }
    }

    /// Mutes every target. `alsoMute` names other devices to mute without claiming them
    /// (used to undo a push-to-talk hold on a mic that stopped being a target meanwhile).
    func muteAll(alsoMute: Set<String> = []) {
        engaged = true
        engagedByCommand = true
        problems = []
        if scope == .allInputs {
            // Every device is a target, including absent ones when they return: this mute
            // supersedes older debts to give something back. Gain restores survive when the
            // fallback is off, because then this mute cannot hold a gain at zero.
            owedReleases.removeAll()
            if gainFallbackEnabled { owedGainRestores.removeAll() }
        }
        var action = PendingAction(userMute: true, explicit: true)
        for d in devices where isTarget(d) {
            owedReleases.remove(d.uid)
            if method(for: d) == .gain && gainFallbackEnabled { owedGainRestores.remove(d.uid) }
            keepOutsideScope.remove(d.uid)   // held by this command now
            mute(d)
            if method(for: d) != .unsupported { action.expectMuted.insert(d.uid) }
        }
        let present = Set(devices.map(\.uid))
        owedRemutes.formUnion(alsoMute.subtracting(present))
        for d in devices where !isTarget(d) && alsoMute.contains(d.uid) {
            if remuteUnclaimed(d) { action.expectMuted.insert(d.uid) }
        }
        begin(action)
        recompute()
    }

    /// Mutes a former target as it was before a push-to-talk press, without claiming it.
    @discardableResult
    private func remuteUnclaimed(_ d: InputDevice) -> Bool {
        owedRemutes.remove(d.uid)
        switch method(for: d) {
        case .hardware:
            for e in d.muteElements {
                let status = CA.setU32(d.id, Self.muteAddress(e), 1)
                if status != noErr { log.error("re-mute \(d.name, privacy: .public) el\(e) failed: \(status)") }
            }
            return true
        case .gain:
            guard mute(d) else { return false }
            keepOutsideScope.insert(d.uid)
            return true
        case .unsupported:
            return false
        }
    }

    /// Gives back what Hushlock took. A target it took nothing from (muted elsewhere, e.g.
    /// before the key showed "muted") is opened completely, since the user asked for live.
    /// Returns the devices written, so a push-to-talk release can mute them again.
    @discardableResult
    func unmuteAll() -> Set<String> {
        engaged = false
        engagedByCommand = false
        problems = []
        keepOutsideScope = []
        owedRemutes = []
        owedReleases.formUnion(mutedByUs.keys)
        owedGainRestores.formUnion(gains.entries.keys)
        var action = PendingAction(explicit: true)
        var written: Set<String> = []
        for d in devices {
            let tookSomething = mutedByUs[d.uid] != nil || gains[d.uid] != nil
            if tookSomething {
                if mutedByUs[d.uid] != nil { releaseHardware(d); action.expectHardwareReleased.insert(d.uid) }
                if gains[d.uid] != nil { restoreGain(d); action.expectGainRestored.insert(d.uid) }
                written.insert(d.uid)
            } else if isTarget(d) && method(for: d) == .hardware && reading(d) != .live {
                written.insert(d.uid)
                for e in d.muteElements {
                    let status = CA.setU32(d.id, Self.muteAddress(e), 0)
                    if status != noErr { log.error("unmute \(d.name, privacy: .public) el\(e) failed: \(status)") }
                }
                action.expectLive.insert(d.uid)
            }
        }
        begin(action)
        recompute()
        return written
    }

    /// Re-reads the device list and default input, then repairs anything that does not match
    /// the key's intent: new, reset or reconnected devices, owed releases, settings changes.
    func resync(reason: String) {
        log.info("resync: \(reason, privacy: .public)")
        refreshTopology()
        var action = PendingAction()
        // With the device list or default unknown, targets are unknown: only mute, and leave
        // every release for the recovery rescan.
        let uncertain = topologyUncertain
        for d in devices where owedRemutes.contains(d.uid) {
            log.info("re-muting \(d.name, privacy: .public): a push-to-talk ended while it was away")
            if remuteUnclaimed(d) { action.expectMuted.insert(d.uid) }
        }
        for d in devices {
            let heldByKey = engaged && isTarget(d)
            // Saved gains are held at zero only by an engaged, in-scope gain-fallback device.
            let gainHeld = heldByKey && gainFallbackEnabled && method(for: d) == .gain
            if heldByKey && engagedByCommand {
                // A newer explicit mute holds this device: older debts for what it holds are void.
                if method(for: d) == .hardware { owedReleases.remove(d.uid) }
                if gainHeld { owedGainRestores.remove(d.uid) }
            } else if engaged && !heldByKey && !uncertain && !keepOutsideScope.contains(d.uid) {
                // Scope narrowed while muted: what we took from this device is owed back.
                if mutedByUs[d.uid] != nil { owedReleases.insert(d.uid) }
                if gains[d.uid] != nil { owedGainRestores.insert(d.uid) }
            }
            if !uncertain && !heldByKey && owedReleases.contains(d.uid) && releaseHardware(d) {
                action.expectHardwareReleased.insert(d.uid)
            }
            // Saved gains go back only when owed and no longer held at zero by the key.
            if !uncertain && !gainHeld && owedGainRestores.contains(d.uid) && gains[d.uid] != nil && restoreGain(d) {
                action.expectGainRestored.insert(d.uid)
            }
            if gains[d.uid] == nil { owedGainRestores.remove(d.uid) }
            if heldByKey && method(for: d) != .unsupported && reading(d) != .muted {
                mute(d)
                action.expectMuted.insert(d.uid)
            }
        }
        if !action.isEmpty { begin(action) }
        recompute()
    }

    /// Re-reads everything without writing anything (e.g. screen wake, before an LED write).
    func refresh() {
        let wasUncertain = topologyUncertain
        refreshTopology()
        // Releases deferred while the topology was unknown are due now.
        if wasUncertain && !topologyUncertain { resync(reason: "topology readable again") } else { recompute() }
    }

    /// Call on wake: devices re-enumerate and may reset, which must not be read as the user
    /// changing anything. Reads fresh state immediately so indicators never show a stale mute.
    func handleWake() {
        hold(for: 6)
        resync(reason: "wake")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.resync(reason: "wake +1.5s") }
    }

    // MARK: per-device operations

    private func isTarget(_ d: InputDevice) -> Bool {
        scope == .allInputs || d.id == defaultInputID
    }

    private func method(for d: InputDevice) -> MuteMethod {
        if !d.muteElements.isEmpty { return .hardware }
        if !d.volumeElements.isEmpty && (gainFallbackEnabled || gains[d.uid] != nil) { return .gain }
        return .unsupported
    }

    private static func muteAddress(_ e: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        CA.address(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeInput, element: e)
    }

    private static func volumeAddress(_ e: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        CA.address(kAudioDevicePropertyVolumeScalar, scope: kAudioObjectPropertyScopeInput, element: e)
    }

    private func reading(_ d: InputDevice) -> Reading {
        switch method(for: d) {
        case .hardware:
            let values = d.muteElements.map { CA.u32(d.id, Self.muteAddress($0)) }
            guard values.allSatisfy({ $0 != nil }) else { return .unknown }
            if values.allSatisfy({ $0 == 1 }) { return .muted }
            if values.allSatisfy({ $0 == 0 }) { return .live }
            return .partial
        case .gain:
            let values = d.volumeElements.map { CA.f32(d.id, Self.volumeAddress($0)) }
            guard values.allSatisfy({ $0 != nil }) else { return .unknown }
            if values.allSatisfy({ $0 == 0 }) { return .muted }   // exactly zero, nothing else
            if values.allSatisfy({ ($0 ?? 0) > 0 }) { return .live }
            return .partial
        case .unsupported:
            return .unknown
        }
    }

    /// Mutes one device. Returns true if anything was written.
    @discardableResult
    private func mute(_ d: InputDevice) -> Bool {
        switch method(for: d) {
        case .hardware:
            var claimed = mutedByUs[d.uid] ?? []
            for e in d.muteElements {
                let wasLive = CA.u32(d.id, Self.muteAddress(e)) == 0
                let status = CA.setU32(d.id, Self.muteAddress(e), 1)
                if status != noErr { log.error("mute \(d.name, privacy: .public) el\(e) failed: \(status)") }
                // Claim only channels we turned from live to muted; a mute set by the user stays theirs.
                if wasLive && status == noErr { claimed.insert(e) }
            }
            mutedByUs[d.uid] = claimed.isEmpty ? nil : claimed
            return true

        case .gain:
            guard gainFallbackEnabled else { return false }
            // Snapshot every element, durably, before zeroing any. A gain the user has raised
            // since an older snapshot replaces it, so unmute restores their newer choice.
            var snapshot = gains[d.uid] ?? [:]
            for e in d.volumeElements {
                guard let value = CA.f32(d.id, Self.volumeAddress(e)) else {
                    log.error("cannot read gain of \(d.name, privacy: .public) el\(e); leaving it untouched")
                    return false
                }
                if value > 0 { snapshot[String(e)] = value }
                else if snapshot[String(e)] == nil { snapshot[String(e)] = 0 }
            }
            if gains[d.uid] == nil && snapshot.values.allSatisfy({ $0 == 0 }) { return false } // already silent
            guard gains.update(d.uid, snapshot) else { return false }
            for e in d.volumeElements {
                let status = CA.setF32(d.id, Self.volumeAddress(e), 0)
                if status != noErr { log.error("gain->0 \(d.name, privacy: .public) el\(e) failed: \(status)") }
            }
            return true

        case .unsupported:
            return false
        }
    }

    /// Unmutes only the channels Hushlock muted. Ownership of a channel is kept until it
    /// reads back as live, so a failed write or a disconnect does not lose it.
    @discardableResult
    private func releaseHardware(_ d: InputDevice) -> Bool {
        guard let owned = mutedByUs[d.uid], !owned.isEmpty else { owedReleases.remove(d.uid); return false }
        var wrote = false
        for e in owned where d.muteElements.contains(e) {
            let status = CA.setU32(d.id, Self.muteAddress(e), 0)
            if status != noErr { log.error("release \(d.name, privacy: .public) el\(e) failed: \(status)") }
            wrote = true
        }
        forgetLiveChannels(d)
        if mutedByUs[d.uid] == nil { owedReleases.remove(d.uid) }
        return wrote
    }

    /// Drops ownership of channels that read back live. Channels absent from the device stay owed.
    private func forgetLiveChannels(_ d: InputDevice) {
        guard let owned = mutedByUs[d.uid] else { return }
        let keep = owned.filter { e in !d.muteElements.contains(e) || CA.u32(d.id, Self.muteAddress(e)) != 0 }
        mutedByUs[d.uid] = keep.isEmpty ? nil : keep
    }

    /// Drops saved gains that now read back as their saved value.
    private func forgetRestoredGains(_ d: InputDevice) {
        guard var saved = gains[d.uid] else { return }
        for (key, value) in saved {
            guard let e = UInt32(key), d.volumeElements.contains(e),
                  let now = CA.f32(d.id, Self.volumeAddress(e)) else { continue }
            if value == 0 ? now == 0 : (now > 0 && abs(now - value) <= 0.02) { saved[key] = nil }
        }
        gains.update(d.uid, saved)
        if gains[d.uid] == nil { owedGainRestores.remove(d.uid) }
    }

    /// Restores saved gains. An element is forgotten only when its saved value reads back, or
    /// when it already reads above zero (the user set it). Absent or unreadable elements stay saved.
    @discardableResult
    private func restoreGain(_ d: InputDevice) -> Bool {
        guard var saved = gains[d.uid] else { return false }
        var wrote = false
        for (key, value) in saved {
            guard let e = UInt32(key), d.volumeElements.contains(e) else { continue }
            guard let current = CA.f32(d.id, Self.volumeAddress(e)) else { continue }   // retry later
            if current > 0 { saved[key] = nil; continue }   // raised by the user: theirs now
            let status = CA.setF32(d.id, Self.volumeAddress(e), value)
            wrote = true
            let back = CA.f32(d.id, Self.volumeAddress(e))
            let confirmed = status == noErr && back.map { value == 0 ? $0 == 0 : ($0 > 0 && abs($0 - value) <= 0.02) } == true
            if confirmed { saved[key] = nil }
            else { log.error("restore gain \(d.name, privacy: .public) el\(e) not confirmed (status \(status)); kept for retry") }
        }
        gains.update(d.uid, saved)
        return wrote
    }

    // MARK: verification

    private func begin(_ action: PendingAction) {
        var merged = pendingAction ?? PendingAction()
        merged.merge(action)
        actionGeneration += 1
        merged.generation = actionGeneration
        pendingAction = merged
        let generation = actionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.finishPendingAction(generation)
        }
    }

    private func finishPendingAction(_ generation: Int) {
        guard let action = pendingAction, action.generation == generation else { return }
        pendingAction = nil
        verify(action)
        // Keep the verdict through this recompute; only a later state change or action clears it.
        recompute(keepProblem: true)
    }

    /// Checks each device against what the action expected of it.
    private func verify(_ action: PendingAction) {
        // Writes settle asynchronously: take fresh reads before judging releases and restores.
        for d in devices {
            if action.expectHardwareReleased.contains(d.uid) { forgetLiveChannels(d) }
            if action.expectGainRestored.contains(d.uid) { forgetRestoredGains(d) }
        }
        var issues: [String] = []
        if action.userMute, let def = devices.first(where: { $0.id == defaultInputID }), method(for: def) == .unsupported {
            issues.append(Self.cantMuteDefault(def.name))
        }
        for d in devices {
            if action.expectMuted.contains(d.uid), method(for: d) != .unsupported, reading(d) != .muted {
                issues.append("Couldn\u{2019}t confirm that \u{201C}\(d.name)\u{201D} is muted")
            }
            if action.expectLive.contains(d.uid), reading(d) != .live {
                issues.append("Couldn\u{2019}t confirm that \u{201C}\(d.name)\u{201D} is on")
            }
            if action.expectHardwareReleased.contains(d.uid),
               let owned = mutedByUs[d.uid], owned.contains(where: d.muteElements.contains) {
                issues.append("Couldn\u{2019}t confirm that \u{201C}\(d.name)\u{201D} was fully unmuted")
            }
            if action.expectGainRestored.contains(d.uid),
               let saved = gains[d.uid], saved.keys.contains(where: { UInt32($0).map(d.volumeElements.contains) == true }) {
                issues.append("Couldn\u{2019}t fully restore the volume of \u{201C}\(d.name)\u{201D}")
            }
        }
        problems = issues
        if !issues.isEmpty {
            log.error("verification failed: \(self.problem ?? "", privacy: .public)")
            onActionFailed?()
        }
    }

    private func hold(for seconds: TimeInterval) {
        holdUntil = max(holdUntil, Date().addingTimeInterval(seconds))
        scheduleHoldEnd(after: holdUntil.timeIntervalSinceNow + 0.1)
    }

    private func scheduleHoldEnd(after delay: TimeInterval) {
        holdWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Let a repair still in flight finish first, or its writes could hide an outside change.
            if self.pendingAction != nil { self.scheduleHoldEnd(after: 1.6); return }
            // Accept what was observed (e.g. the user unmuting during the hold),
            // then repair only what still disagrees with that intent.
            self.recompute()
            self.resync(reason: "hold ended")
        }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func recompute(keepProblem: Bool = false) {
        let def = devices.first { $0.id == defaultInputID }
        let mutable = devices.filter { isTarget($0) && method(for: $0) != .unsupported }
        let readings = mutable.map(reading)
        let fullyWatched: Bool
        switch scope {
        case .allInputs:
            // An input we could not read might be live, so "muted" cannot be claimed.
            fullyWatched = systemMonitoringOK && !discoveryIncomplete && !defaultUnreadable
                && mutable.allSatisfy { deviceListeners[$0.id] != nil }
        case .defaultInput:
            fullyWatched = systemMonitoringOK && !topologyUncertain && def.map { deviceListeners[$0.id] != nil } == true
        }

        var newState: MicState
        if let def {
            if method(for: def) == .unsupported {
                // Apps using the default input cannot be muted, whatever the others say.
                newState = readings.contains(where: { $0 != .live }) ? .mixed : .live
            } else if readings.allSatisfy({ $0 == .muted }) {
                newState = .muted(usesGainFallback: mutable.contains { method(for: $0) == .gain })
            } else if readings.allSatisfy({ $0 == .live }) {
                newState = .live
            } else {
                newState = .mixed
            }
        } else {
            newState = defaultUnreadable ? .mixed : .noInput
        }
        // Never show "muted" when a change to these inputs could go unnoticed.
        if newState.isMuted && !fullyWatched { newState = .mixed }

        let quiet = pendingAction == nil && Date() >= holdUntil
        if quiet {
            for d in devices {
                // Gains the user raised themselves are theirs now: stop tracking those elements.
                if var saved = gains[d.uid] {
                    for key in saved.keys {
                        if let e = UInt32(key), d.volumeElements.contains(e),
                           let now = CA.f32(d.id, Self.volumeAddress(e)), now > 0 { saved[key] = nil }
                    }
                    gains.update(d.uid, saved)
                }
                // A channel we muted that is now observed live is no longer ours to release.
                forgetLiveChannels(d)
            }
            // Keep the key's intent in step with changes made outside Hushlock. This only
            // changes what the next press does; it never writes to another device.
            if engaged, readings.contains(where: { $0 == .live || $0 == .partial }) {
                log.info("an input was unmuted outside Hushlock")
                engaged = false
            } else if !engaged, newState.isMuted, !devices.contains(where: { owedReleases.contains($0.uid) || owedGainRestores.contains($0.uid) }) {
                // Not while an explicit unmute is still unfinished: its retries must not be
                // cancelled by observing the very mute it is trying to undo.
                log.info("inputs muted outside Hushlock")
                engaged = true
            }
            let consistent = (engaged && newState.isMuted) || (!engaged && newState == .live)
            if !keepProblem, consistent, newState != state { problems = [] }
        }

        if newState != state {
            log.info("state \(String(describing: self.state), privacy: .public) -> \(String(describing: newState), privacy: .public)")
        }
        state = newState
        onChange?()
    }

    // MARK: device tracking

    private func refreshTopology() {
        guard let ids = CA.deviceIDs() else {
            // Keep the last known devices; a failed read is not "no devices". The default is
            // still read on its own, and nothing is released until the list is readable again.
            log.error("cannot read the audio device list")
            listUnreadable = true
            discoveryIncomplete = true
            readDefaultInput()
            scheduleRecoveryIfNeeded()
            return
        }
        listUnreadable = false
        var fresh: [InputDevice] = []
        var incomplete = false
        for id in ids {
            guard let channels = CA.inputChannelCount(id) else {
                log.error("cannot read channel layout of device \(id)")
                incomplete = true
                continue
            }
            guard channels > 0 else { continue }   // confirmed output-only
            guard let uid = CA.string(id, kAudioDevicePropertyDeviceUID) else {
                log.error("input device \(id) has no readable UID")
                incomplete = true
                continue
            }
            let name = CA.string(id, kAudioObjectPropertyName) ?? uid
            guard let muteEls = Self.settableElements(id, channels, kAudioDevicePropertyMute),
                  let volumeEls = Self.settableElements(id, channels, kAudioDevicePropertyVolumeScalar) else {
                log.error("cannot read the controls of \(name, privacy: .public)")
                incomplete = true
                continue
            }
            fresh.append(InputDevice(id: id, uid: uid, name: name, channels: channels,
                                     muteElements: muteEls, volumeElements: volumeEls))
        }
        discoveryIncomplete = incomplete
        let freshIDs = Set(fresh.map(\.id))
        for id in Array(deviceListeners.keys) where !freshIDs.contains(id) { removeDeviceListeners(id) }
        for d in fresh {
            if deviceListeners[d.id]?.signature == d.watchSignature { continue }
            removeDeviceListeners(d.id)
            addDeviceListeners(d)
        }
        devices = fresh

        readDefaultInput()
        scheduleRecoveryIfNeeded()
    }

    private func readDefaultInput() {
        switch CA.defaultInputDevice() {
        case .device(let id): defaultInputID = id; defaultUnreadable = false
        case .none: defaultInputID = nil; defaultUnreadable = false
        case .unreadable:
            // Keep the previous default: a failed read must not put every device out of scope.
            log.error("cannot read the default input device")
            defaultUnreadable = true
        }
    }

    /// Retries when discovery or monitoring is incomplete. Not polling: it stops as soon as
    /// everything is readable and watched. Five quick attempts; after that, once a minute only
    /// while the device list, default input or system listeners are broken, because those
    /// defer releases and withhold the red LED. A single odd device gets only the five.
    private func scheduleRecoveryIfNeeded() {
        let critical = topologyUncertain || !systemMonitoringOK
        let degraded = critical || discoveryIncomplete || devices.contains { deviceListeners[$0.id] == nil }
        guard degraded else { recoveryAttempts = 0; recoveryWork?.cancel(); recoveryWork = nil; return }
        guard recoveryWork == nil, recoveryAttempts < 5 || critical else { return }
        recoveryAttempts += 1
        let delay = recoveryAttempts <= 5 ? 2.0 * Double(recoveryAttempts) : 60
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recoveryWork = nil
            if !self.systemMonitoringOK { self.removeAllListeners(); self.addSystemListeners() }
            self.resync(reason: "monitoring recovery")
        }
        recoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The main element if it is settable, otherwise every channel (all must be settable).
    /// nil when a capability query failed, so a failure is never taken for "no control".
    private static func settableElements(_ id: AudioObjectID, _ channels: Int,
                                         _ selector: AudioObjectPropertySelector) -> [AudioObjectPropertyElement]? {
        func check(_ e: AudioObjectPropertyElement) -> Bool? {
            let a = CA.address(selector, scope: kAudioObjectPropertyScopeInput, element: e)
            guard CA.has(id, a) else { return false }
            return CA.settable(id, a)
        }
        guard let main = check(kAudioObjectPropertyElementMain) else { return nil }
        if main { return [kAudioObjectPropertyElementMain] }
        let elements = (1...channels).map { AudioObjectPropertyElement($0) }
        var all = true
        for e in elements {
            guard let ok = check(e) else { return nil }
            all = all && ok
        }
        return all ? elements : []
    }

    // MARK: listeners

    private func addSystemListeners() {
        systemMonitoringOK = true
        let handlers: [(AudioObjectPropertySelector, (AudioMuteController) -> Void)] = [
            (kAudioHardwarePropertyDevices, { $0.resync(reason: "topology") }),
            (kAudioHardwarePropertyDefaultInputDevice, { $0.resync(reason: "default input") }),
            // After a CoreAudio restart every listener is gone and must be re-established.
            (kAudioHardwarePropertyServiceRestarted, { $0.serviceRestarted() }),
        ]
        for (selector, handler) in handlers {
            var a = CA.address(selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in if let self { handler(self) } }
            if AudioObjectAddPropertyListenerBlock(CA.system, &a, .main, block) == noErr {
                systemListeners.append((a, block))
            } else {
                log.error("cannot listen for system property \(selector)")
                systemMonitoringOK = false
            }
        }
    }

    private func serviceRestarted() {
        log.notice("CoreAudio restarted; re-registering listeners")
        removeAllListeners()
        addSystemListeners()
        hold(for: 3)
        resync(reason: "coreaudio restarted")
    }

    private func removeAllListeners() {
        for l in systemListeners {
            var a = l.address
            AudioObjectRemovePropertyListenerBlock(CA.system, &a, .main, l.block)
        }
        systemListeners.removeAll()
        for id in Array(deviceListeners.keys) { removeDeviceListeners(id) }
    }

    /// Listens on exactly the elements we read, plus channel-layout and control-list changes
    /// (which trigger a rescan). All-or-nothing: if any registration fails the device stays
    /// unregistered, which withholds "muted", and registration is retried.
    private func addDeviceListeners(_ d: InputDevice) {
        var wanted: [AudioObjectPropertyAddress] =
            d.muteElements.map(Self.muteAddress) + d.volumeElements.map(Self.volumeAddress)
        wanted.append(CA.address(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput))

        var registered: [Listener] = []
        for address in wanted {
            var a = address
            let rescan = address.mSelector == kAudioDevicePropertyStreamConfiguration
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                if rescan { self?.resync(reason: "device configuration") } else { self?.recompute() }
            }
            guard AudioObjectAddPropertyListenerBlock(d.id, &a, .main, block) == noErr else {
                log.error("cannot monitor \(d.name, privacy: .public); changes made elsewhere may be missed")
                for l in registered {
                    var r = l.address
                    AudioObjectRemovePropertyListenerBlock(d.id, &r, .main, l.block)
                }
                return
            }
            registered.append((a, block))
        }
        // Best effort: a control added or removed in place triggers a rescan. Not required,
        // because the mute/gain listeners above already cover every control we rely on.
        var controls = CA.address(kAudioObjectPropertyControlList)
        let controlBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.resync(reason: "device controls") }
        if AudioObjectAddPropertyListenerBlock(d.id, &controls, .main, controlBlock) == noErr {
            registered.append((controls, controlBlock))
        }
        deviceListeners[d.id] = (d.watchSignature, registered)
    }

    private func removeDeviceListeners(_ id: AudioObjectID) {
        for l in deviceListeners[id]?.listeners ?? [] {
            var a = l.address
            AudioObjectRemovePropertyListenerBlock(id, &a, .main, l.block)
        }
        deviceListeners[id] = nil
    }
}
