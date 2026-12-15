import AppKit
import Carbon.HIToolbox
import ServiceManagement
import os

private let log = Logger(subsystem: "io.github.favict.Hushlock", category: "app")

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let audio = AudioMuteController()
    private let keyboard = KeyboardController()
    private var hotKey: HotKey!
    private var statusItem: NSStatusItem!
    private var observers: [NSObjectProtocol] = []
    private var termSource: DispatchSourceSignal?
    private var keyboardPresent = false
    private var connectedCount = 0

    /// A press that unmuted and may become a push-to-talk hold. Presses that mute are not
    /// tracked: they always stay muted, however long the key is held.
    private struct Press {
        let start: TimeInterval
        let holdEnabled: Bool          // settings captured at key-down
        let threshold: TimeInterval
        let opened: Set<String>        // devices the press unmuted
    }
    private var press: Press?

    private enum Keys {
        static let pushToTalk = "pushToTalkEnabled"
        static let holdThreshold = "holdThresholdSeconds"
    }
    /// A hold makes the change temporary: hold to talk while muted (or to mute while live).
    private var pushToTalkEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Keys.pushToTalk) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Keys.pushToTalk) }
    }
    /// Presses at least this long count as a hold. Taps are usually well under 0.2 s.
    private var holdThreshold: TimeInterval {
        let v = UserDefaults.standard.double(forKey: Keys.holdThreshold)
        return v > 0 ? v : 0.4
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        hotKey = HotKey(keyCode: UInt32(kVK_F18),
                        onPress: { [weak self] time in self?.keyDown(at: time) },
                        onRelease: { [weak self] time, uncertain in self?.keyUp(at: time, uncertain: uncertain) })
        audio.onChange = { [weak self] in self?.syncIndicators() }
        // Never signal a failure on the LED itself: red must only ever mean "verified muted".
        audio.onActionFailed = { NSSound.beep() }
        keyboard.onChange = { [weak self] in self?.keyboardChanged() }

        audio.start()
        keyboard.start()

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake()
        })
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.hotKey.cancelPress()   // a push-to-talk hold never lasts through sleep
        })
        observers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // Read audio first so the LED written below reflects the present, not a cached state.
            self?.audio.refresh()
            self?.keyboard.reassert()
        })

        // Quit cleanly (remove the remap, darken the LED) on SIGTERM too, e.g. from launchd.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        termSource = source

        syncIndicators()
    }

    func applicationWillTerminate(_ notification: Notification) {
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        keyboard.stop()          // removes the remap first, then darkens the LED (bounded wait)
        hotKey.unregister()
        audio.stop()
    }

    /// Every press toggles at once, so push-to-talk starts without delay. While live, any
    /// press mutes and stays muted. While muted, a tap unmutes and a hold is push-to-talk.
    private func keyDown(at time: TimeInterval) {
        guard audio.nextPressUnmutes else {
            press = nil
            audio.muteAll()
            return
        }
        let opened = audio.unmuteAll()
        press = Press(start: time, holdEnabled: pushToTalkEnabled, threshold: holdThreshold, opened: opened)
    }

    /// Ends a push-to-talk hold by muting again, including a mic that stopped being a target
    /// meanwhile. When it is unknown how the press ended (keyboard gone, sleep, lost key-up),
    /// the mic is muted again too: Hushlock never guesses toward live.
    private func keyUp(at time: TimeInterval, uncertain: Bool) {
        guard let p = press else { return }
        press = nil
        let held = time - p.start
        guard uncertain || (p.holdEnabled && held >= p.threshold) else { return }
        log.info("\(uncertain ? "press ended without a usable key-up" : "push-to-talk released", privacy: .public); muting again")
        audio.muteAll(alsoMute: p.opened)
    }

    /// The F18 hot key exists only while a selected keyboard is connected, and Caps Lock is only
    /// remapped while the hot key is registered, so the key never goes dead.
    private func keyboardChanged() {
        // Losing any keyboard interface may lose the key-up: end a hold in progress.
        if keyboard.interfaceCount < connectedCount { hotKey.cancelPress() }
        connectedCount = keyboard.interfaceCount
        let present = !keyboard.connected.isEmpty
        if present != keyboardPresent {
            keyboardPresent = present
            if present {
                keyboard.remapEnabled = hotKey.register()
            } else {
                keyboard.remapEnabled = false
                hotKey.unregister()
            }
        } else if present && !hotKey.isRegistered {
            // F18 was held by another app; try again whenever the keyboards change.
            keyboard.remapEnabled = hotKey.register()
        }
        syncIndicators()
    }

    private func handleWake() {
        log.info("wake")
        hotKey.cancelPress()
        audio.handleWake()      // fresh reads first, so the LED below is never a stale "muted"
        keyboard.reassert()
    }

    /// The LED and menu bar icon only ever show "muted" for a verified mute.
    private func syncIndicators() {
        keyboard.ledOn = audio.state.isMuted
        guard let button = statusItem?.button else { return }
        let symbol: String
        switch audio.state {
        case .muted: symbol = "mic.slash.fill"
        case .live: symbol = audio.problem == nil ? "mic.fill" : "exclamationmark.triangle.fill"
        case .mixed: symbol = "exclamationmark.triangle.fill"
        case .noInput: symbol = "mic.badge.xmark"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: headline())
        image?.isTemplate = true
        button.image = image
        button.toolTip = headline()
    }

    private func headline() -> String {
        switch audio.state {
        case .muted(let usesGain):
            return usesGain ? "Microphone muted (verified; some inputs by gain-to-zero fallback)" : "Microphone muted (verified)"
        case .live: return "Microphone live"
        case .mixed: return "Microphone partly muted or unreadable"
        case .noInput: return "No input device"
        }
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        keyboard.retryLEDAccessIfNeeded()

        menu.addItem(disabled(headline()))
        if let problem = audio.problem { menu.addItem(disabled("⚠︎ " + problem)) }
        let unmonitored = audio.unmonitoredDevices
        if !unmonitored.isEmpty {
            menu.addItem(disabled("⚠︎ Changes made elsewhere may be missed for: " + unmonitored.joined(separator: ", ")))
        }
        menu.addItem(item(audio.nextPressUnmutes ? "Unmute" : "Mute", #selector(toggleMute)))

        menu.addItem(.separator())
        menu.addItem(disabled("Input devices"))
        for d in audio.deviceStatuses {
            var text = "\(d.name) — \(d.method.label)"
            if d.method != .unsupported {
                switch d.reading {
                case .muted: text += ", muted"
                case .live: text += ", live"
                case .partial: text += ", partly muted"
                case .unknown: text += ", unreadable"
                }
            }
            if d.isDefault { text += "  (default)" }
            if !d.isTarget { text += "  (not included)" }
            let row = disabled("  " + text)
            if d.method == .unsupported && d.isTarget {
                row.toolTip = "This device exposes neither mute nor input gain, so apps that use it are not muted."
            }
            menu.addItem(row)
        }

        menu.addItem(.separator())
        for line in keyboardStatus() { menu.addItem(disabled(line)) }
        let chooser = NSMenuItem(title: "Keyboards", action: nil, keyEquivalent: "")
        chooser.submenu = keyboardMenu()
        menu.addItem(chooser)
        if !keyboard.selection.isEmpty && keyboard.access != .granted {
            menu.addItem(item("Allow Input Monitoring (for the LED)…", #selector(openInputMonitoring)))
        }

        menu.addItem(.separator())
        let all = item("Mute all input devices", #selector(toggleScope))
        all.state = audio.scope == .allInputs ? .on : .off
        all.toolTip = "Prevents apps from bypassing the mute by picking another microphone."
        menu.addItem(all)
        let ptt = item("Hold Caps Lock for push-to-talk", #selector(togglePushToTalk))
        ptt.state = pushToTalkEnabled ? .on : .off
        ptt.toolTip = "While muted, hold the key to talk and release to mute again. A tap still toggles."
        menu.addItem(ptt)
        let gain = item("Use gain-to-zero fallback where mute is unavailable", #selector(toggleGainFallback))
        gain.state = audio.gainFallbackEnabled ? .on : .off
        gain.toolTip = "Not a real mute: sets input gain to 0 and restores the saved gain afterwards."
        menu.addItem(gain)
        let login = item("Open at Login", #selector(toggleLoginItem))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(item("Quit Hushlock (microphone stays as it is)", #selector(quit)))
    }

    /// Lists attached keyboards, plus selected ones that are not attached so they can be removed.
    private func keyboardMenu() -> NSMenu {
        let menu = NSMenu()
        let selection = keyboard.selection
        let all = item("All keyboards", #selector(toggleAllKeyboards))
        all.state = selection.all ? .on : .off
        all.toolTip = "Caps Lock on every keyboard, including the built-in one, becomes the mute key."
        menu.addItem(all)
        menu.addItem(.separator())

        var rows = KeyboardController.attachedKeyboards().map { ($0.id, $0.transports.joined(separator: " + ")) }
        let attached = Set(rows.map(\.0))
        rows += selection.ids.subtracting(attached).sorted { $0.displayName < $1.displayName }.map { ($0, "not connected") }
        if rows.isEmpty { menu.addItem(disabled("No keyboards found")) }
        for (id, detail) in rows {
            let row = item("\(id.displayName) (\(detail))", #selector(toggleKeyboard(_:)))
            row.representedObject = id
            row.state = selection.all || selection.ids.contains(id) ? .on : .off
            if selection.all { row.action = nil }   // shown as included; edit after turning off "All"
            menu.addItem(row)
        }
        return menu
    }

    private func keyboardStatus() -> [String] {
        if keyboard.selection.isEmpty { return ["Choose a keyboard under Keyboards to use its Caps Lock"] }
        guard keyboardPresent else {
            let names = keyboard.selection.all ? "No keyboard" : keyboard.selection.ids.map(\.displayName).sorted().joined(separator: ", ")
            return ["\(names): not connected"]
        }
        var lines: [String] = []
        for k in keyboard.connected {
            let light: String
            switch keyboard.ledStatus(for: k.id) {
            case .ok: light = "LED ok"
            case .fault: light = "⚠︎ LED write failed, retrying"
            case .needsPermission: light = "LED needs Input Monitoring"
            case .noLight: light = "no Caps Lock LED found"
            case .unavailable: light = "LED unavailable (keyboard could not be opened)"
            }
            lines.append("\(k.id.displayName) via \(k.transports.joined(separator: " + ")): \(light)")
        }
        if !hotKey.isRegistered {
            lines.append("⚠︎ F18 is held by another app (error \(hotKey.failure)); Caps Lock left unchanged")
        } else {
            let s = keyboard.remapStatus
            if s.total == 0 { lines.append("Caps Lock → mute: waiting for the keyboard service") }
            else if s.applied < s.total { lines.append("⚠︎ Caps Lock → mute on \(s.applied) of \(s.total) interfaces") }
            else { lines.append("Caps Lock → mute") }
            if hotKey.unavailableModifierCombos > 0 {
                lines.append("⚠︎ \(hotKey.unavailableModifierCombos) modifier combinations with F18 are held by another app")
            }
        }
        return lines
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc private func toggleMute() {
        press = nil   // an explicit command replaces a hold in progress
        audio.toggle()
    }
    @objc private func toggleScope() { audio.scope = audio.scope == .allInputs ? .defaultInput : .allInputs }
    @objc private func toggleGainFallback() { audio.gainFallbackEnabled.toggle() }
    @objc private func togglePushToTalk() { pushToTalkEnabled.toggle() }
    /// A hold in progress ends (muted) before anything about the keyboards changes, so the mic
    /// is never live while the old keyboards are being released.
    @objc private func toggleAllKeyboards() {
        hotKey.cancelPress()
        keyboard.selection.all.toggle()
    }

    @objc private func toggleKeyboard(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? KeyboardID else { return }
        hotKey.cancelPress()
        if keyboard.selection.ids.contains(id) { keyboard.selection.ids.remove(id) }
        else { keyboard.selection.ids.insert(id) }
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            log.error("login item: \(error.localizedDescription, privacy: .public)")
        }
    }

    @objc private func openInputMonitoring() {
        keyboard.refreshAccess(request: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
