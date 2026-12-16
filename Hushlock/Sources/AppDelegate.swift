import AppKit
import Carbon.HIToolbox
import os

private let log = Logger(subsystem: "io.github.favict.Hushlock", category: "app")

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let audio = AudioMuteController()
    private let keyboard = KeyboardController()
    private lazy var hub = Hub(audio: audio, keyboard: keyboard)
    private lazy var settings = SettingsWindowController(hub: hub)
    private lazy var welcome = WelcomeWindowController(hub: hub)
    private var hotKey: HotKey!
    private var statusItem: NSStatusItem!
    private var observers: [NSObjectProtocol] = []
    private var termSource: DispatchSourceSignal?
    private var keyboardPresent = false
    private var connectedCount = 0
    /// True while "Test light" blinks the LED (only ever while verified muted).
    private var flashing = false
    private var flashGeneration = 0
    private var menuIsOpen = false
    private var menuRebuildPending = false
    private var updatingMenu = false

    /// A press that unmuted and may become a push-to-talk hold. Presses that mute are not
    /// tracked: they always stay muted, however long the key is held.
    private struct Press {
        let start: TimeInterval
        let holdEnabled: Bool          // settings captured at key-down
        let threshold: TimeInterval
        let opened: Set<String>        // devices the press unmuted
    }
    private var press: Press?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        // Not shown (no Dock icon), but gives the Settings and Welcome windows ⌘W, ⌘, and ⌘Q.
        NSApp.mainMenu = mainMenu()

        hotKey = HotKey(keyCode: UInt32(kVK_F18),
                        onPress: { [weak self] time in self?.keyDown(at: time) },
                        onRelease: { [weak self] time, uncertain in self?.keyUp(at: time, uncertain: uncertain) })
        audio.onChange = { [weak self] in self?.syncIndicators() }
        // Never signal a failure on the LED itself: its "muted" signal only ever means verified muted.
        audio.onActionFailed = { NSSound.beep() }
        keyboard.onChange = { [weak self] in self?.keyboardChanged() }
        keyboard.onAttachedChange = { [weak self] in self?.syncIndicators() }
        hub.beforeKeyboardChange = { [weak self] in
            self?.endFlash()
            self?.hotKey.cancelPress()
        }
        hub.beforeMuteSettingChange = { [weak self] in self?.hotKey.cancelPress() }
        hub.holdInProgress = { [weak self] in self?.press != nil }
        hub.flashLight = { [weak self] in self?.flashLight() }
        hub.lightModeChanged = { [weak self] in
            self?.endFlash(sync: false)
            self?.syncIndicators()
        }
        hub.keyReadiness = { [weak self] in self?.keyReadiness() }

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

        // First launch: nothing happens until a keyboard is chosen, so say how to start.
        if !keyboard.selection.isEmpty {
            UserDefaults.standard.set(true, forKey: Prefs.welcomeShownKey)
        } else if !UserDefaults.standard.bool(forKey: Prefs.welcomeShownKey) {
            welcome.show()
        }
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
        hub.keyPressed = true
        guard audio.nextPressUnmutes else {
            press = nil
            audio.muteAll()
            return
        }
        let opened = audio.unmuteAll()
        press = Press(start: time, holdEnabled: Prefs.pushToTalk, threshold: Prefs.holdThreshold, opened: opened)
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
        if flashing && !audio.state.isMuted { endFlash(sync: false) }
        if !flashing { keyboard.ledOn = Self.light(showingMuted: audio.state.isMuted) }
        hub.changed()
        scheduleMenuRebuild()
        guard let button = statusItem?.button else { return }
        let symbol: String
        switch audio.state {
        // A light that could not be written may show a stale state: say so in the menu bar.
        case .muted: symbol = keyboard.hasLEDFault ? "exclamationmark.triangle.fill" : "mic.slash.fill"
        case .live: symbol = audio.problem == nil && !keyboard.hasLEDFault ? "mic.fill" : "exclamationmark.triangle.fill"
        case .mixed: symbol = "exclamationmark.triangle.fill"
        case .noInput: symbol = "mic.badge.xmark"
        }
        let headline = Copy.headline(audio.state)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Hushlock: \(headline)")
        image?.isTemplate = true
        button.image = image
        button.toolTip = "Hushlock: \(headline)"
    }

    /// The LED value for a state. Normally the light is on only for a verified mute; inverted
    /// (for green lights) it is on unless every microphone is verified muted. Either way only a
    /// verified mute ever shows as muted.
    private static func light(showingMuted muted: Bool) -> Bool {
        Prefs.lightOnWhenNotMuted ? !muted : muted
    }

    /// "Test light": only while verified muted, blinks the LED to its "not muted" value and back
    /// twice. Every step back to "muted" checks the mute again, and any change that is not a
    /// verified mute ends the test.
    private func flashLight() {
        guard !flashing, hub.canFlashLight else { return }
        flashing = true
        flashGeneration += 1
        let generation = flashGeneration
        for (i, showMuted) in [false, true, false, true].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35 * Double(i)) { [weak self] in
                guard let self, self.flashing, self.flashGeneration == generation else { return }
                self.keyboard.ledOn = Self.light(showingMuted: showMuted && self.audio.state.isMuted)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self, self.flashGeneration == generation else { return }
            self.endFlash()
        }
    }

    /// Cancels a light test and shows the real state on the LED again.
    private func endFlash(sync: Bool = true) {
        guard flashing else { return }
        flashing = false
        flashGeneration += 1
        if sync { syncIndicators() }
    }

    /// nil when pressing Caps Lock toggles the mute, otherwise why it does not yet.
    private func keyReadiness() -> String? {
        if keyboard.selection.isEmpty { return "Choose a keyboard first." }
        if !keyboardPresent { return "Connect your keyboard to test it." }
        if !hotKey.isRegistered { return "Another app is using Hushlock\u{2019}s key, so Caps Lock can\u{2019}t mute yet." }
        if keyboard.remapStatus.applied == 0 { return "Getting Caps Lock ready\u{2026}" }
        return nil
    }

    // MARK: menu

    /// Something that needs the user's attention, shown under the headline.
    private struct Notice {
        let title: String
        var detail: String?
        var action: Selector?
        var warning = true
        var tooltip: String?
    }

    func menuWillOpen(_ menu: NSMenu) { menuIsOpen = true }
    func menuDidClose(_ menu: NSMenu) { menuIsOpen = false }

    /// While the menu is open, state changes rebuild it on the next run loop turn (never
    /// inside a menu delegate callback), so its labels never act on a stale state.
    private func scheduleMenuRebuild() {
        guard menuIsOpen, !menuRebuildPending, !updatingMenu else { return }
        menuRebuildPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.menuRebuildPending = false
            if self.menuIsOpen, let menu = self.statusItem?.menu { self.menuNeedsUpdate(menu) }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updatingMenu = true
        defer { updatingMenu = false }
        keyboard.retryLEDAccessIfNeeded()   // before building, so the menu shows the result
        menu.removeAllItems()

        let head = disabled(Copy.headline(audio.state))
        head.attributedTitle = NSAttributedString(string: head.title, attributes: [.font: NSFont.menuFont(ofSize: 0).bold])
        if case .muted(usesGainFallback: true) = audio.state {
            head.toolTip = "Some microphones are muted by turning their volume to zero."
        }
        menu.addItem(head)
        let unmutes = audio.nextPressUnmutes
        let toggle = item(unmutes ? "Unmute" : "Mute", unmutes ? #selector(unmuteNow) : #selector(muteNow))
        if hotKey.isRegistered { setHints([(toggle, "\u{21EA} Caps Lock")]) }
        menu.addItem(toggle)

        let notices = notices()
        if !notices.isEmpty { menu.addItem(.separator()) }
        for n in notices {
            let row = n.action.map { item(n.title, $0) } ?? disabled(n.title)
            if n.warning { row.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Warning") }
            row.toolTip = n.tooltip
            menu.addItem(row)
            if let detail = n.detail {
                let d = disabled(detail)
                d.attributedTitle = NSAttributedString(string: detail, attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)])
                d.indentationLevel = 1
                menu.addItem(d)
            }
        }

        menu.addItem(.separator())
        let mics = NSMenuItem(title: "Microphones", action: nil, keyEquivalent: "")
        mics.submenu = microphoneMenu()
        menu.addItem(mics)
        let keys = NSMenuItem(title: "Keyboards", action: nil, keyEquivalent: "")
        keys.submenu = keyboardMenu()
        menu.addItem(keys)

        menu.addItem(.separator())
        menu.addItem(item("Settings\u{2026}", #selector(showSettings), key: ","))
        menu.addItem(item("About Hushlock", #selector(showAbout)))
        menu.addItem(item("Quit Hushlock", #selector(quit), key: "q"))
    }

    private func notices() -> [Notice] {
        var list = audio.problems.map { Notice(title: $0) }
        // An unmutable default already reported by the last action is not listed twice.
        let uncontrolled = hub.uncontrolledMicrophones
            .filter { !($0.isDefault && audio.problems.contains(AudioMuteController.cantMuteDefault($0.name))) }
        if !uncontrolled.isEmpty {
            list.append(Notice(title: uncontrolled.count == 1 ? "\u{201C}\(uncontrolled[0].name)\u{201D} can\u{2019}t be muted"
                                                              : "\(uncontrolled.count) microphones can\u{2019}t be muted",
                               detail: "Apps that use \(uncontrolled.count == 1 ? "it" : "them") can still hear you",
                               action: #selector(showMicrophoneSettings)))
        }
        for i in list.indices where hub.uncontrolledMicrophones.contains(where: {
            $0.isDefault && list[i].title == AudioMuteController.cantMuteDefault($0.name)
        }) {
            list[i].action = #selector(showMicrophoneSettings)
        }
        let unmonitored = audio.unmonitoredDevices
        if !unmonitored.isEmpty {
            list.append(Notice(title: "Changes made in other apps may go unnoticed",
                               detail: "For " + Self.join(unmonitored)))
        }
        if keyboard.selection.isEmpty {
            list.append(Notice(title: "Set Up Hushlock\u{2026}", detail: "Choose the keyboard whose Caps Lock mutes",
                               action: #selector(showWelcome), warning: false))
            return list
        }
        guard keyboardPresent else {
            let names = keyboard.selection.ids.map(\.displayName).sorted()
            let title = keyboard.selection.all || names.isEmpty ? "No keyboard connected"
                : Self.join(names) + (names.count == 1 ? " isn\u{2019}t connected" : " aren\u{2019}t connected")
            list.append(Notice(title: title, detail: "Caps Lock mutes once it\u{2019}s connected", warning: false))
            return list
        }
        if keyboard.access != .granted {
            list.append(Notice(title: "Allow Input Monitoring\u{2026}", detail: "Needed to light Caps Lock while you\u{2019}re muted",
                               action: #selector(openInputMonitoring)))
        }
        for k in keyboard.connected {
            switch keyboard.ledStatus(for: k.id) {
            case .fault: list.append(Notice(title: "Caps Lock light on \(k.id.displayName) isn\u{2019}t responding",
                                            detail: "It may show the wrong state. Retrying."))
            case .unavailable: list.append(Notice(title: "Couldn\u{2019}t open \(k.id.displayName) to control its light"))
            default: break
            }
        }
        if !hotKey.isRegistered {
            list.append(Notice(title: "Another app is using Hushlock\u{2019}s key",
                               detail: "Caps Lock works as usual until that app lets go of it",
                               tooltip: "The F18 hot key is registered by another app (error \(hotKey.failure))."))
        } else {
            let s = keyboard.remapStatus
            if s.total == 0 {
                list.append(Notice(title: "Getting Caps Lock ready\u{2026}", warning: false))
            } else if s.applied < s.total {
                list.append(Notice(title: "Caps Lock isn\u{2019}t set up on every keyboard connection",
                                   detail: "Set up on \(s.applied) of \(s.total). Reconnecting the keyboard may help."))
            }
            if hotKey.unavailableModifierCombos > 0 {
                list.append(Notice(title: "Caps Lock with some modifier keys may not mute",
                                   detail: "Another app uses those shortcuts"))
            }
        }
        return list
    }

    private func microphoneMenu() -> NSMenu {
        let menu = NSMenu()
        let rows = audio.deviceStatuses
        if rows.isEmpty { menu.addItem(disabled("No microphones found")) }
        var hints: [(NSMenuItem, String)] = []
        defer { setHints(hints) }
        for d in rows {
            let row = disabled(d.name)
            hints.append((row, Copy.microphone(d)))
            if d.isTarget && d.method == .unsupported {
                row.toolTip = d.hasVolume
                    ? "This microphone has no mute control. Turn on the volume fallback in Settings to silence it."
                    : "This microphone has no mute or volume control, so apps that use it can still hear you."
            }
            menu.addItem(row)
        }
        if let def = rows.first(where: \.isDefault) {
            menu.addItem(.separator())
            menu.addItem(disabled("Default: \(def.name)"))
        }
        menu.addItem(.separator())
        menu.addItem(item("Microphone Settings\u{2026}", #selector(showMicrophoneSettings)))
        return menu
    }

    /// Attached keyboards, plus selected ones that are not attached so they can be removed.
    private func keyboardMenu() -> NSMenu {
        let menu = NSMenu()
        let rows = hub.keyboards
        if rows.isEmpty { menu.addItem(disabled("No keyboards found")) }
        let all = keyboard.selection.all
        var hints: [(NSMenuItem, String)] = []
        defer { setHints(hints) }
        for r in rows {
            let row = item(r.id.displayName, #selector(toggleKeyboard(_:)))
            row.representedObject = r.id
            row.state = r.selected ? .on : .off
            if all { row.action = nil }   // shown as included; edit after turning off "All keyboards"
            hints.append((row, r.detail))
            menu.addItem(row)
        }
        menu.addItem(.separator())
        let allRow = item("All Keyboards", #selector(toggleAllKeyboards))
        allRow.state = all ? .on : .off
        allRow.toolTip = "Caps Lock on every keyboard, including the built-in one, becomes the mute key."
        menu.addItem(allRow)
        menu.addItem(.separator())
        menu.addItem(item("Keyboard Settings\u{2026}", #selector(showKeyboardSettings)))
        return menu
    }

    /// Adds right-aligned secondary text to menu items, like shortcut hints. All items of one
    /// menu share one tab stop, so the hints line up in a column.
    private func setHints(_ rows: [(NSMenuItem, String)]) {
        let rows = rows.filter { !$0.1.isEmpty }
        for (item, _) in rows {   // a tab or line break in a device name would break the column
            item.title = item.title.components(separatedBy: .controlCharacters).joined(separator: " ")
        }
        guard !rows.isEmpty else { return }
        let font = NSFont.menuFont(ofSize: 0)
        func width(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: font]).width }
        let titles = rows.map { width($0.0.title) }.max() ?? 0
        let hints = rows.map { width($0.1) }.max() ?? 0
        let style = NSMutableParagraphStyle()
        style.baseWritingDirection = .leftToRight   // right-to-left device names keep the column
        style.tabStops = [NSTextTab(textAlignment: .right, location: ceil(titles + 40 + hints))]
        for (item, hint) in rows {
            let text = NSMutableAttributedString(string: item.title + "\t", attributes: [.font: font, .paragraphStyle: style])
            text.append(NSAttributedString(string: hint, attributes: [.font: font, .paragraphStyle: style,
                                                                       .foregroundColor: NSColor.secondaryLabelColor]))
            item.attributedTitle = text
        }
    }

    private static func join(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + ", and " + names.last!
        }
    }

    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(item("About Hushlock", #selector(showAbout)))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Settings\u{2026}", #selector(showSettings), key: ","))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Quit Hushlock", #selector(quit), key: "q"))
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        let windowItem = NSMenuItem()
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        return main
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    // MARK: actions

    // An explicit command replaces a hold in progress. Each does what its label says.
    @objc private func muteNow() {
        press = nil
        audio.muteAll()
    }

    @objc private func unmuteNow() {
        press = nil
        audio.unmuteAll()
    }

    /// A hold in progress ends (muted) before anything about the keyboards changes, so the mic
    /// is never live while the old keyboards are being released.
    @objc private func toggleAllKeyboards() { hub.allKeyboards.toggle() }

    @objc private func toggleKeyboard(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? KeyboardID else { return }
        hub.setKeyboard(id, selected: !keyboard.selection.ids.contains(id))
    }

    @objc private func openInputMonitoring() { hub.allowInputMonitoring() }
    @objc private func showWelcome() { welcome.show() }
    @objc private func showSettings() { settings.show() }
    @objc private func showKeyboardSettings() { settings.show(.keyboards) }
    @objc private func showMicrophoneSettings() { settings.show(.microphones) }

    @objc private func showAbout() {
        let repo = "https://github.com/favict/hushlock"
        let body = NSMutableAttributedString()
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        let base: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                                                    .foregroundColor: NSColor.labelColor, .paragraphStyle: center]
        body.append(NSAttributedString(string: "Caps Lock mutes your microphone.\nThe Caps Lock light shows when you\u{2019}re muted.\n\n", attributes: base))
        let links = [("GitHub", repo), ("Report an issue", repo + "/issues"), ("Check for updates", repo + "/releases/latest")]
        for (i, (title, url)) in links.enumerated() {
            if i > 0 { body.append(NSAttributedString(string: "  \u{00B7}  ", attributes: base)) }
            var attributes = base
            attributes[.link] = URL(string: url)
            body.append(NSAttributedString(string: title, attributes: attributes))
        }
        NSApp.activate()
        // An empty build version hides the "(2)" macOS would show after the version.
        NSApp.orderFrontStandardAboutPanel(options: [.credits: body, .version: ""])
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

private extension NSFont {
    var bold: NSFont { NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask) }
}
