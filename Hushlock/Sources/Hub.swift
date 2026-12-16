import AppKit
import Combine
import ServiceManagement

/// Push-to-talk settings, shared by the key handling and the Settings window.
enum Prefs {
    private static let pushToTalkKey = "pushToTalkEnabled"
    private static let holdThresholdKey = "holdThresholdSeconds"
    static let welcomeShownKey = "welcomeShown"
    private static let lightOnWhenNotMutedKey = "lightOnWhenNotMuted"

    /// Inverted light, for keyboards whose Caps Lock light is green: on unless verified muted.
    static var lightOnWhenNotMuted: Bool {
        get { UserDefaults.standard.bool(forKey: lightOnWhenNotMutedKey) }
        set { UserDefaults.standard.set(newValue, forKey: lightOnWhenNotMutedKey) }
    }
    static let holdRange: ClosedRange<Double> = 0.2...1.0

    /// A hold makes the change temporary: hold to talk while muted.
    static var pushToTalk: Bool {
        get { UserDefaults.standard.object(forKey: pushToTalkKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: pushToTalkKey) }
    }

    /// Presses at least this long count as a hold. Taps are usually well under 0.2 s.
    static var holdThreshold: TimeInterval {
        get {
            // Clamped on read too: 1.0 documented a `defaults write` with no upper limit.
            let v = UserDefaults.standard.double(forKey: holdThresholdKey)
            guard v.isFinite, v > 0 else { return 0.4 }
            return min(max(v, holdRange.lowerBound), holdRange.upperBound)
        }
        set { UserDefaults.standard.set(min(max(newValue, holdRange.lowerBound), holdRange.upperBound), forKey: holdThresholdKey) }
    }
}

/// User-facing words, in one place so the menu and the windows say the same thing.
enum Copy {
    static func headline(_ state: MicState) -> String {
        switch state {
        case .muted(let usesGain): return usesGain ? "Muted (some at volume 0)" : "Muted"
        case .live: return "Microphone on"
        case .mixed: return "Not fully muted"
        case .noInput: return "No microphone"
        }
    }

    static func microphone(_ d: DeviceStatus) -> String {
        if !d.isTarget { return "Not included" }
        if d.method == .unsupported { return d.hasVolume ? "Can\u{2019}t mute (volume fallback is off)" : "Can\u{2019}t mute" }
        switch d.reading {
        case .muted: return d.method == .gain ? "Muted (volume 0)" : "Muted"
        case .live: return "On"
        case .partial: return "Partly muted"
        case .unknown: return "Unreadable"
        }
    }

    static func light(_ status: KeyboardController.LEDStatus) -> String {
        switch status {
        case .ok: return "Light available"
        case .fault: return "Light not responding, retrying"
        case .needsPermission: return "Light needs permission"
        case .noLight: return "No Caps Lock light"
        case .unavailable: return "Couldn\u{2019}t open the keyboard"
        }
    }
}

/// What the Settings and Welcome windows show and change. The app delegate calls `changed()`
/// whenever the microphones, keyboards or permissions change, so open windows stay current.
final class Hub: ObservableObject {
    struct KeyboardRow: Identifiable {
        let id: KeyboardID
        let selected: Bool
        let detail: String
    }

    struct MicrophoneRow: Identifiable {
        let id: Int
        let name: String
        let isDefault: Bool
        let status: String
        let warning: Bool
    }

    let audio: AudioMuteController
    let keyboard: KeyboardController
    /// Ends a hold in progress before the keyboards change (set by the app delegate).
    var beforeKeyboardChange: () -> Void = {}
    /// Ends a hold in progress before a mute setting changes, so it is muted with the old ones.
    var beforeMuteSettingChange: () -> Void = {}
    /// True during a push-to-talk hold. Mute settings can't change then: the hold must end
    /// muted under the settings it started with.
    var holdInProgress: () -> Bool = { false }
    var flashLight: () -> Void = {}
    var lightModeChanged: () -> Void = {}
    /// nil when pressing Caps Lock will toggle the mute, otherwise why it won't yet.
    var keyReadiness: () -> String? = { nil }

    /// Set when the mute key is pressed, for the Welcome window's test step.
    @Published var keyPressed = false
    @Published private(set) var loginError: String?

    init(audio: AudioMuteController, keyboard: KeyboardController) {
        self.audio = audio
        self.keyboard = keyboard
    }

    func changed() { objectWillChange.send() }

    // MARK: general

    var headline: String { Copy.headline(audio.state) }
    var isMuted: Bool { audio.state.isMuted }

    var pushToTalk: Bool {
        get { Prefs.pushToTalk }
        set { Prefs.pushToTalk = newValue; changed() }
    }

    var holdThreshold: Double {
        get { Prefs.holdThreshold }
        set { Prefs.holdThreshold = newValue; changed() }
    }

    /// "Requires approval" is already registered: it waits for the user in Login Items.
    var openAtLogin: Bool {
        get { [.enabled, .requiresApproval].contains(SMAppService.mainApp.status) }
        set {
            if newValue && loginNeedsApproval { openLoginItemsSettings(); return }
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                loginError = nil
            } catch {
                loginError = "Couldn\u{2019}t change this: \(error.localizedDescription)"
            }
            changed()
        }
    }

    var loginNeedsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    // MARK: microphones

    var muteEveryMicrophone: Bool {
        get { audio.scope == .allInputs }
        set {
            guard newValue != muteEveryMicrophone, !holdInProgress() else { changed(); return }
            beforeMuteSettingChange()
            audio.scope = newValue ? .allInputs : .defaultInput
            changed()
        }
    }

    var volumeFallback: Bool {
        get { audio.gainFallbackEnabled }
        set {
            guard newValue != audio.gainFallbackEnabled, !holdInProgress() else { changed(); return }
            beforeMuteSettingChange()
            audio.gainFallbackEnabled = newValue
            changed()
        }
    }

    var microphones: [MicrophoneRow] {
        audio.deviceStatuses.enumerated().map { i, d in
            MicrophoneRow(id: i, name: d.name, isDefault: d.isDefault, status: Copy.microphone(d),
                          warning: d.isTarget && (d.method == .unsupported || d.reading == .unknown))
        }
    }

    /// Included microphones that Hushlock cannot mute: apps that use them can still hear you.
    var uncontrolledMicrophones: [DeviceStatus] {
        audio.deviceStatuses.filter { $0.isTarget && $0.method == .unsupported }
    }

    // MARK: keyboards

    var allKeyboards: Bool {
        get { keyboard.selection.all }
        set {
            guard newValue != keyboard.selection.all else { return }
            beforeKeyboardChange()
            keyboard.selection.all = newValue
            keyPressed = false
            changed()
        }
    }

    var hasSelection: Bool { !keyboard.selection.isEmpty }

    /// Attached keyboards, then selected keyboards that are not connected.
    var keyboards: [KeyboardRow] {
        let selection = keyboard.selection
        let attached = keyboard.attached
        let attachedIDs = Set(attached.map(\.id))
        let connected = Set(keyboard.connected.map(\.id))
        var rows = attached.map { k -> KeyboardRow in
            let selected = selection.all || selection.ids.contains(k.id)
            var parts = [k.transports.joined(separator: " and ")]
            if selected && connected.contains(k.id) { parts.append(Copy.light(keyboard.ledStatus(for: k.id))) }
            return KeyboardRow(id: k.id, selected: selected, detail: parts.joined(separator: " \u{00B7} "))
        }
        rows += selection.ids.subtracting(attachedIDs).sorted { $0.displayName < $1.displayName }
            .map { KeyboardRow(id: $0, selected: true, detail: "Not connected") }
        return rows
    }

    func setKeyboard(_ id: KeyboardID, selected: Bool) {
        guard !keyboard.selection.all, keyboard.selection.ids.contains(id) != selected else { return }
        beforeKeyboardChange()
        if selected { keyboard.selection.ids.insert(id) } else { keyboard.selection.ids.remove(id) }
        keyPressed = false
        changed()
    }

    // MARK: light

    var lightOnWhenNotMuted: Bool {
        get { Prefs.lightOnWhenNotMuted }
        set {
            guard newValue != Prefs.lightOnWhenNotMuted else { return }
            Prefs.lightOnWhenNotMuted = newValue
            lightModeChanged()
            changed()
        }
    }

    var lightAllowed: Bool { keyboard.access == .granted }

    /// Only while verified muted: the test blinks the light off and back on, so it never
    /// lights up for a microphone that is on.
    var canFlashLight: Bool {
        audio.state.isMuted && keyboard.connected.contains { keyboard.ledStatus(for: $0.id) == .ok }
    }

    func allowInputMonitoring() {
        keyboard.refreshAccess(request: true)
        if keyboard.access != .granted,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
        changed()
    }

    /// Re-reads the permission, e.g. when a window comes back to the front after System Settings.
    func refreshPermission() {
        if loginError != nil { loginError = nil }
        keyboard.refreshAccess()
        keyboard.retryLEDAccessIfNeeded()
        changed()
    }
}
