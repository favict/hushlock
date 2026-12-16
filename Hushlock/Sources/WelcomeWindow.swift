import AppKit
import SwiftUI

/// Shown once on first launch, and from the menu while no keyboard is chosen.
final class WelcomeWindowController: NSWindowController, NSWindowDelegate {
    private let hub: Hub

    init(hub: Hub) {
        self.hub = hub
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "Welcome to Hushlock"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        let host = NSHostingController(rootView: WelcomeView(close: { [weak self] in self?.close() }).environmentObject(hub))
        host.sizingOptions = .preferredContentSize
        window.contentViewController = host
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show() {
        hub.keyPressed = false
        if window?.isVisible != true { window?.center() }
        present(window)
    }

    func windowDidBecomeKey(_ notification: Notification) { hub.refreshPermission() }

    func windowWillClose(_ notification: Notification) {
        UserDefaults.standard.set(true, forKey: Prefs.welcomeShownKey)
    }
}

private struct WelcomeView: View {
    @EnvironmentObject var hub: Hub
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Turn Caps Lock into a mute key").font(.title2.weight(.semibold))
                Text("Tap Caps Lock to mute or unmute your microphones. The Caps Lock light shows when you\u{2019}re muted.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Step(number: 1, done: hub.hasSelection, title: "Choose your keyboard") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(hub.keyboards) { row in
                        Toggle(isOn: Binding(get: { row.selected }, set: { hub.setKeyboard(row.id, selected: $0) })) {
                            Text(row.id.displayName)
                        }
                        .disabled(hub.allKeyboards)
                    }
                    if hub.keyboards.isEmpty { Text("Connect a keyboard to choose it.").foregroundStyle(.secondary) }
                    Text("Other keyboards keep their normal Caps Lock. You can change this later in Settings.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            Step(number: 2, done: hub.lightAllowed, title: "Allow Input Monitoring") {
                HStack(alignment: .top) {
                    Text("Lets Hushlock light Caps Lock while you\u{2019}re muted. The mute key usually works without it, but some existing keyboard mappings need it too.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if !hub.lightAllowed {
                        Button("Allow\u{2026}") { hub.allowInputMonitoring() }.disabled(!hub.hasSelection)
                    }
                }
            }

            Step(number: 3, done: hub.keyPressed, title: "Press Caps Lock to test") {
                if let waiting = hub.keyReadiness() {
                    Text(waiting).font(.callout).foregroundStyle(.secondary)
                } else {
                    Label(hub.keyPressed ? "Mute key pressed. Now: \(hub.headline)" : "Now: \(hub.headline)",
                          systemImage: hub.isMuted ? "mic.slash.fill" : "mic.fill")
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Text("Hushlock lives in the menu bar.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct Step<Content: View>: View {
    let number: Int
    let done: Bool
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(done ? Color.green.opacity(0.18) : Color.secondary.opacity(0.15))
                if done {
                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.green)
                } else {
                    Text("\(number)").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                content
            }
        }
    }
}
