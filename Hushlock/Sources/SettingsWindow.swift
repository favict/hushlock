import AppKit
import SwiftUI

/// The Settings window: General, Keyboards and Microphones tabs in a standard toolbar.
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    enum Tab: Int { case general, keyboards, microphones }

    private let hub: Hub
    private let tabs = NSTabViewController()

    init(hub: Hub) {
        self.hub = hub
        tabs.tabStyle = .toolbar
        func tab<V: View>(_ label: String, _ symbol: String, _ view: V) -> NSTabViewItem {
            let host = NSHostingController(rootView: view.environmentObject(hub))
            host.sizingOptions = .preferredContentSize
            host.title = label   // the window title follows the selected tab
            let item = NSTabViewItem(viewController: host)
            item.label = label
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            return item
        }
        tabs.addTabViewItem(tab("General", "gearshape", GeneralSettings()))
        tabs.addTabViewItem(tab("Keyboards", "keyboard", KeyboardSettings()))
        tabs.addTabViewItem(tab("Microphones", "mic", MicrophoneSettings()))
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ tab: Tab? = nil) {
        if let tab { tabs.selectedTabViewItemIndex = tab.rawValue }
        if window?.isVisible != true { window?.center() }
        present(window)
    }

    func windowDidBecomeKey(_ notification: Notification) { hub.refreshPermission() }
}

/// Brings a window of this menu bar app to the front.
func present(_ window: NSWindow?) {
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
    window?.orderFrontRegardless()
}

private struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject var hub: Hub

    var body: some View {
        Form {
            Section {
                Toggle("Open at login", isOn: Binding(get: { hub.openAtLogin }, set: { hub.openAtLogin = $0 }))
                if hub.loginNeedsApproval {
                    HStack {
                        Hint("Allow Hushlock in Login Items to open it at login.")
                        Spacer()
                        Button("Open Login Items") { hub.openLoginItemsSettings() }
                    }
                }
                if let error = hub.loginError { Hint(error) }
            }
            Section {
                Toggle(isOn: Binding(get: { hub.pushToTalk }, set: { hub.pushToTalk = $0 })) {
                    Text("Hold Caps Lock to talk")
                    Text("While muted, hold the key to talk and let go to mute again. A tap still unmutes.")
                }
                LabeledContent("Hold time") {
                    HStack {
                        Slider(value: Binding(get: { hub.holdThreshold }, set: { hub.holdThreshold = ($0 * 20).rounded() / 20 }),
                               in: Prefs.holdRange)
                            .frame(width: 180)
                        Text(String(format: "%.2f s", hub.holdThreshold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }
                .disabled(!hub.pushToTalk)
            } footer: {
                Hint("A press shorter than the hold time is a tap.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct KeyboardSettings: View {
    @EnvironmentObject var hub: Hub

    var body: some View {
        Form {
            Section {
                ForEach(hub.keyboards) { row in
                    Toggle(isOn: Binding(get: { row.selected }, set: { hub.setKeyboard(row.id, selected: $0) })) {
                        Text(row.id.displayName)
                        Text(row.detail)
                    }
                    .disabled(hub.allKeyboards)
                }
                if hub.keyboards.isEmpty { Hint("No keyboards found.") }
                Toggle(isOn: Binding(get: { hub.allKeyboards }, set: { hub.allKeyboards = $0 })) {
                    Text("All keyboards")
                    Text("Includes the built-in keyboard, keyboards you connect later, and devices that type like a keyboard, such as security keys.")
                }
            } header: {
                Text("Caps Lock mutes on")
            } footer: {
                Hint("Other keyboards keep their normal Caps Lock.")
            }
            Section {
                Picker(selection: Binding(get: { hub.lightOnWhenNotMuted }, set: { hub.lightOnWhenNotMuted = $0 })) {
                    Text("You\u{2019}re muted").tag(false)
                    Text("You\u{2019}re not muted").tag(true)
                } label: {
                    Text("Light is on when")
                    Text(hub.lightOnWhenNotMuted
                         ? "For green lights. The light goes off only when the mute is verified."
                         : "For red lights. The light comes on only when the mute is verified.")
                }
                if hub.lightAllowed {
                    LabeledContent("Input Monitoring") { Text("Allowed").foregroundStyle(.secondary) }
                } else {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Input Monitoring")
                            Hint("Lets Hushlock light Caps Lock while you\u{2019}re muted. The mute key usually works without it, but some existing keyboard mappings need it too.")
                        }
                        Spacer()
                        Button("Allow\u{2026}") { hub.allowInputMonitoring() }
                    }
                }
                HStack {
                    Hint(hub.isMuted ? "Blinks the Caps Lock light on the selected keyboards." : "Available while you\u{2019}re muted.")
                    Spacer()
                    Button("Test light") { hub.flashLight() }.disabled(!hub.canFlashLight)
                }
            } header: {
                Text("Caps Lock light")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MicrophoneSettings: View {
    @EnvironmentObject var hub: Hub

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { hub.muteEveryMicrophone }, set: { hub.muteEveryMicrophone = $0 })) {
                    Text("Mute every microphone")
                    Text("Also mutes microphones that aren\u{2019}t the default, so an app that picks another one stays muted. A microphone that can\u{2019}t be muted stays on, and the menu warns about it. When off, only the default microphone is muted.")
                }
                .disabled(hub.holdInProgress())
                Toggle(isOn: Binding(get: { hub.volumeFallback }, set: { hub.volumeFallback = $0 })) {
                    Text("Turn the volume to zero when a microphone can\u{2019}t mute")
                    Text("Not a true mute. Hushlock saves the volume and puts it back when you unmute. Turning this off while muted puts the volume back at once, so those microphones can hear you.")
                }
                .disabled(hub.holdInProgress())
            }
            Section {
                ForEach(hub.microphones) { mic in
                    LabeledContent {
                        HStack(spacing: 4) {
                            if mic.warning { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                            Text(mic.status)
                        }
                        .foregroundStyle(.secondary)
                    } label: {
                        Text(mic.name)
                        if mic.isDefault { Text("Default") }
                    }
                }
                if hub.microphones.isEmpty { Hint("No microphones found.") }
            } header: {
                Text("Microphones")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
