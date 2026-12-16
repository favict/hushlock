# Hushlock

A small macOS menu bar app that turns **Caps Lock** into a system-wide microphone
mute key, and uses the keyboard's **Caps Lock light** as a "muted" indicator.

* Tap Caps Lock to mute or unmute every microphone that Hushlock can control.
* While muted, hold Caps Lock to talk, and let go to mute again (push-to-talk).
* The Caps Lock light is on only while the mute is verified. For keyboards with a
  green light, you can invert it: on while you're not muted.
* You choose which keyboards this applies to. Other keyboards keep normal Caps Lock.

Swift and Apple frameworks only (CoreAudio, IOKit, Carbon hot keys, AppKit). No
dependencies, no root, no background polling, no AppleScript, no Karabiner, and no changes to
keyboard firmware.

## Requirements

* macOS 14 or later, on Apple Silicon or Intel. Tested on macOS 27.2 (Apple Silicon).
* A keyboard. For the light, the keyboard must have a Caps Lock LED that the computer
  controls. See [Keyboard compatibility](#keyboard-compatibility).

## Install

1. Download `Hushlock-<version>.zip` from the
   [latest release](https://github.com/favict/hushlock/releases/latest).
2. Unzip it and move `Hushlock.app` to Applications.
3. Open it. The app is signed and notarized by Apple, so it opens without a warning.

On first launch, a welcome window walks you through setup:

1. Choose your keyboard. Other keyboards keep their normal Caps Lock.
2. Allow **Input Monitoring**. Hushlock uses it only to open the keyboard and write
   its Caps Lock light. The mute key works without it, but the light does not. (If
   the keyboard already has other custom key mappings, macOS can also require it for
   the remap. The menu shows when Caps Lock isn't set up.)
3. Press Caps Lock to test.

Hushlock lives in the menu bar. To run setup again later, use **Keyboards** in the
menu or **Settings**.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/favict/hushlock.git
cd hushlock
Hushlock/build.sh install
open ~/Applications/Hushlock.app
```

Then set it up as described in [Install](#install).

`build.sh` builds for Apple Silicon. On an Intel Mac, run it with `ARCHS=x86_64`. It signs with your first *Apple Development* identity if you have one (set
`CODESIGN_IDENTITY` to choose another). Without one it signs ad hoc. macOS then
treats each rebuild as a new app, so you must allow Input Monitoring again after
each rebuild.

## Using it

### Tap and hold

* **While live,** any press mutes, and you stay muted however long you hold the key.
  A slow press never leaves you live. Each press reads the microphones fresh: if any
  included microphone is live, even one unmuted in another app a moment ago, the
  press mutes.
* **While muted,** a tap unmutes and you stay live. A hold (0.4 s or longer) is
  push-to-talk: you are live while you hold the key, and muted again when you let go.
* Unmute happens on key-down, so push-to-talk starts without delay.
* Hold length comes from the key events' own timestamps, so a busy app can't turn a
  hold into a tap.
* **If Hushlock can't tell how an unmuting press ended, it mutes you again.** This
  applies when a keyboard interface disconnects, the Mac sleeps, or the hot key is
  unregistered. A lost key-up is caught too, when macOS reports the key as down at
  key-down: while you hold the key, Hushlock checks once a second that it is still
  down. This check runs only during a hold.
* Turn holds off, or change the hold time, in **Settings → General**.

### The menu

The menu shows whether you're muted, a **Mute** or **Unmute** command, and a line
for anything that needs your attention, with what to do about it. **Microphones**
lists each microphone and whether it's muted. **Keyboards** lets you choose the
keyboards and shows whether each one's light is available.

### Settings

* **General**
  * **Open at login** uses `SMAppService`.
  * **Hold Caps Lock to talk** (on by default), and the **hold time** (0.4 s by
    default). A shorter press is a tap.
* **Keyboards**
  * Choose the keyboards whose Caps Lock becomes the mute key. The list shows the
    keyboards attached now, and selected keyboards that are disconnected. A keyboard
    is identified by vendor ID, product ID and product name. **All keyboards**
    includes every keyboard, also the built-in one and keyboards you connect later.
  * **Light is on when**: **You're muted** (default, for red lights) or **You're not
    muted** (for green lights, such as a MacBook's). Either way, the light shows
    "muted" only when the mute is verified (see [How it works](#how-it-works)):
    inverted, it goes off only then, and stays on if a microphone is partly muted or
    can't be read. If a light can't be written, the menu bar icon shows a warning and
    Hushlock keeps retrying. A light that ignores writes can't be detected, so with the
    inverted light, an off light is only as reliable as the keyboard.
  * **Input Monitoring** status, and **Test light**, which blinks the Caps Lock light
    to its "not muted" state and back on the selected keyboards. It is available only
    while you're muted, so the light never shows "muted" while a microphone is on.
* **Microphones**
  * **Mute every microphone** (on by default). macOS mutes per device, so an app that
    uses another microphone would bypass a mute of only the default microphone. With
    this option on, every microphone that can be muted is muted, also microphones
    connected while muted. A microphone that can't be muted stays on, and the menu
    warns about it.
  * **Turn the volume to zero when a microphone can't mute** (off by default). For
    devices without a mute control, it sets the input volume (gain) to exactly 0.
    Before it changes a volume, it saves the previous values to
    `~/Library/Application Support/Hushlock/saved-input-gains.json`, and restores
    them on unmute. This is not a real mute, and the Microphones list shows these
    microphones as "Muted (volume 0)".

When you quit, Hushlock removes the remap and turns the light off, because it can no
longer keep the light accurate. The microphones stay as they are. If the remap
replaced a Caps Lock mapping that you had set, that mapping is put back. With the
inverted light, an off light then no longer means "muted": it is the keyboard's normal
Caps Lock light again.

## Keyboard compatibility

The mute key works on any keyboard that macOS sees as a HID keyboard. The light
needs more:

| Keyboard | Mute key | Light |
|---|---|---|
| Caps Lock LED controlled by the computer (most standard keyboards, QMK and VIA boards) | ✓ | ✓ |
| No Caps Lock LED, or the firmware shows Caps Lock with its own lighting effects | ✓ | ✗ (the menu bar icon shows the state) |
| Apple built-in and Magic Keyboards | ✓ | not tested |

**Keyboards** in the menu and in Settings shows the light status of each selected,
connected keyboard:

* "Light available" means the keyboard has a Caps Lock light that Hushlock can write.
  Some keyboard firmware can still ignore it.
* "No Caps Lock light" means the keyboard has no light that Hushlock can control.
* "Light needs permission" means you must allow Input Monitoring first.

Tested with a Keychron K3 (Mac mode) over USB and Bluetooth. If you test another
keyboard, please open an issue or pull request with the result.

## How it works

| Part | Mechanism | Permission |
|---|---|---|
| Key | `UserKeyMapping` Caps Lock → F18 on the selected keyboards' HID event services only, through the public `IOHIDEventSystemClient` API. Existing mappings are kept, and Hushlock removes only its own entry. | none (see the Input Monitoring note above) |
| Key press | Carbon `RegisterEventHotKey` for F18, registered exclusively, and only while a selected keyboard is connected. Caps Lock is remapped only while the hot key is registered, so the key never goes dead. The app receives only that key. The key does not reach other apps (with modifier keys held this is best effort, and the menu warns if a combination is taken). Holding the key does not repeat. | none |
| Light | `IOHIDDeviceSetValue` on the keyboard's LED output element (page 0x08, usage 0x02). This writes only the light. The logical Caps Lock state does not change. Writes run off the main thread, and failed writes are retried and shown in the menu. | Input Monitoring |
| Mute | `kAudioDevicePropertyMute` on input devices, with an optional volume-to-zero fallback. Each write is read back. "Muted" is shown only after it is verified. | none |
| Sync | CoreAudio property listeners, IOHIDManager connect and disconnect callbacks, IOKit notifications for keyboard services, and sleep and wake notifications. | none |

The light is on only when the mute is **verified**: every included input that Hushlock
can control reads back as muted, and Hushlock is subscribed to changes on each of them.
A partly muted, unreadable or unwatched state shows as a warning in the menu bar, never
as muted. If an action cannot be verified, the Mac beeps and the menu shows why.

> **The light does not cover inputs that Hushlock cannot control.** An input with
> neither a mute control nor an input gain (for example some Continuity microphones)
> stays live. The menu lists it as unsupported. If it is the default input, the mute
> is reported as failed. If it is not, an app that uses it can still record.

Unmute gives back what Hushlock took, per channel: if you muted one channel of a
microphone yourself, it stays muted. A microphone that was already fully muted before
Hushlock touched it is unmuted completely, because that is what the key asks for.
Changes made in other apps are followed: if you unmute an input elsewhere, the next
key press mutes again.

### Privacy

* Hushlock never records or reads audio. It reads and writes only the mute and gain
  controls of input devices.
* It registers no keyboard input callbacks. It receives only its own F18 hot key.
* It has no network code and stores no data, except the settings and the saved gains
  described above.

### Known limits

* macOS can't tell which keyboard sent F18. While a selected keyboard is connected, a
  physical F18 key on any keyboard also toggles mute. Apple's Magic Keyboard with
  Numeric Keypad has one.
* **All keyboards** also includes virtual keyboards and devices that type like a
  keyboard, such as security keys.
* Inputs without a mute control or gain cannot be muted (see above).

## Troubleshooting

Quitting Hushlock removes its remap. The remap also resets on reboot and when the
keyboard reconnects. To see a keyboard's key mappings, find its vendor and product IDs
with `hidutil list`, and put them in this command (the values shown are an example):

```bash
hidutil property --matching '{"VendorID":0x5ac,"ProductID":0x24f}' --get UserKeyMapping
```

Hushlock's entry maps `30064771129` (Caps Lock) to `30064771181` (F18).

To read the app's logs (they contain no audio and no keystrokes):

```bash
log stream --predicate 'subsystem == "io.github.favict.Hushlock"' --level info
```

## Development

* `Hushlock/build.sh` builds with `swiftc`. There is no Xcode project.
* `Hushlock/Resources/make-icon.swift` draws the app icon.
* Logs use the subsystem `io.github.favict.Hushlock` (see Troubleshooting).

### Releasing

`Hushlock/release.sh` builds a universal app (arm64 and x86_64), signs it with a
Developer ID, has Apple notarize it, and creates a draft GitHub release with the zip.
Publish the draft on GitHub after checking it. The version comes from
`CFBundleShortVersionString` in `Hushlock/Resources/Info.plist`.

One-time setup (needs an Apple Developer Program membership):

1. Create a **Developer ID Application** certificate. In Xcode, open Settings →
   Accounts, select your team, click **Manage Certificates**, then **+** →
   **Developer ID Application**. Only the account holder can create it.
2. Create an app-specific password at [account.apple.com](https://account.apple.com)
   (Sign-In and Security → App-Specific Passwords).
3. Save the notary credentials in your keychain. The command asks for the
   app-specific password:

   ```bash
   xcrun notarytool store-credentials hushlock-notary --apple-id YOUR_APPLE_ID --team-id YOUR_TEAM_ID
   ```

To release, commit and push, then run `Hushlock/release.sh`.

## License

MIT. See [LICENSE](LICENSE).
