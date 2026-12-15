import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os

private let log = Logger(subsystem: "io.github.favict.Hushlock", category: "hotkey")

/// An exclusive system hot key on one key code (F18).
///
/// Carbon hot keys need no permission and deliver only this key, so no other keyboard input
/// reaches the app, and the key never reaches other apps. The plain key is required; the
/// modifier combinations (so a held Shift or Command does not leak F18 to apps) are best effort.
///
/// Carbon cannot tell which keyboard sent F18, so the hot key is registered only while a
/// selected keyboard is connected. While it is, a physical F18 key on any keyboard also toggles mute.
final class HotKey {
    private let keyCode: UInt32
    /// Called on key-down with the event time (seconds since boot).
    private let onPress: (TimeInterval) -> Void
    /// Called once per press when it ends: the release time, and whether it is unknown how the
    /// press ended (keyboard gone, sleep, missed or overdue release).
    private let onRelease: (_ time: TimeInterval, _ uncertain: Bool) -> Void
    private var handler: EventHandlerRef?
    private var refs: [EventHotKeyRef] = []
    private var pressedAt: TimeInterval?
    /// The release of a press used to recover from a missed release is swallowed.
    private var swallowRelease = false
    private var watchdog: Timer?
    private var seenUp = false
    private static let signature: OSType = 0x4D_55_54_45 // 'MUTE'

    /// Why the last registration failed, if it did.
    private(set) var failure: OSStatus = noErr
    /// Modifier combinations (e.g. Shift+F18) another app holds; with those held, the key does nothing.
    private(set) var unavailableModifierCombos = 0
    var isRegistered: Bool { !refs.isEmpty }

    init(keyCode: UInt32, onPress: @escaping (TimeInterval) -> Void,
         onRelease: @escaping (_ time: TimeInterval, _ uncertain: Bool) -> Void) {
        self.keyCode = keyCode
        self.onPress = onPress
        self.onRelease = onRelease
        var spec = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                    EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let read = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                         nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard read == noErr, id.signature == HotKey.signature else { return OSStatus(eventNotHandledErr) }
            // Use the event's own timestamp: the main thread may handle down and up late,
            // back to back, and a hold must not then look like a tap.
            Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
                .handle(pressed: GetEventKind(event) == UInt32(kEventHotKeyPressed), time: GetEventTime(event))
            return noErr
        }, spec.count, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if status != noErr {
            failure = status
            log.error("InstallEventHandler failed: \(status)")
        }
    }

    deinit {
        unregister()
        if let handler { RemoveEventHandler(handler) }
    }

    /// Registers F18 exclusively. Returns false (and registers nothing) if the plain key
    /// is unavailable, e.g. because another app holds it.
    @discardableResult
    func register() -> Bool {
        guard refs.isEmpty else { return true }
        guard handler != nil else { return false }
        unavailableModifierCombos = 0
        let modifierBits = [cmdKey, shiftKey, optionKey, controlKey]
        for combo in 0..<(1 << modifierBits.count) {
            var modifiers = 0
            for (bit, flag) in modifierBits.enumerated() where combo & (1 << bit) != 0 { modifiers |= flag }
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(keyCode, UInt32(modifiers),
                                             EventHotKeyID(signature: Self.signature, id: UInt32(combo)),
                                             GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
            if let ref, status == noErr {
                refs.append(ref)
            } else if combo == 0 {
                failure = status
                log.error("F18 hot key unavailable: \(status) (another app may hold it)")
                unregister()
                return false
            } else {
                unavailableModifierCombos += 1
                log.notice("F18 with modifiers \(modifiers) unavailable: \(status)")
            }
        }
        failure = noErr
        return true
    }

    func unregister() {
        cancelPress()
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
    }

    /// Ends the open press without its release (keyboard disconnected, sleep, unregister).
    func cancelPress() {
        finish(at: GetCurrentEventTime(), uncertain: true)
    }

    private func handle(pressed: Bool, time: TimeInterval) {
        if pressed {
            if pressedAt != nil {
                // Carbon hot keys do not auto-repeat, so a second down means the last release
                // was lost. End that press, and spend this one on the recovery: with a stuck
                // push-to-talk the user is pressing to mute, and that is what ending it does.
                log.notice("a key release was missed; ending that press")
                finish(at: time, uncertain: true)
                swallowRelease = true
                return
            }
            swallowRelease = false
            pressedAt = time
            // Sample the key before the (synchronous) audio work, so a quick hold is still seen down.
            let watchable = keyIsDown()
            onPress(time)
            if watchable { startWatchdog() }
        } else {
            if swallowRelease { swallowRelease = false; return }
            finish(at: time, uncertain: false)
        }
    }

    private func finish(at time: TimeInterval, uncertain: Bool) {
        watchdog?.invalidate()
        watchdog = nil
        guard pressedAt != nil else { return }
        pressedAt = nil
        onRelease(time, uncertain)
    }

    private func keyIsDown() -> Bool {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode))
    }

    /// A backstop for a lost key-up, active only while the key is held: once a second, check
    /// whether the key is still physically down. Used only if that check saw the key down at
    /// key-down, so an unusable check never cuts a hold short. A key seen up twice in a row
    /// with no release event ends the press as uncertain (its release time is unknown).
    private func startWatchdog() {
        watchdog?.invalidate()
        seenUp = false
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.pressedAt != nil else { return }
            if self.keyIsDown() {
                self.seenUp = false
            } else if self.seenUp {
                log.notice("key is up but no release arrived; ending the press")
                self.finish(at: GetCurrentEventTime(), uncertain: true)
            } else {
                self.seenUp = true
            }
        }
        RunLoop.main.add(timer, forMode: .common)   // keeps running while a menu is open
        watchdog = timer
    }
}
