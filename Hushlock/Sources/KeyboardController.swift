import Foundation
import IOKit
import IOKit.hid
import os

private let log = Logger(subsystem: "io.github.favict.Hushlock", category: "keyboard")

/// One keyboard model. The product name is part of the identity because some vendors reuse a
/// VID/PID across models (a Keychron K3 in Mac mode reports Apple's 0x05AC:0x024F).
struct KeyboardID: Hashable, Codable {
    let vendorID: Int
    let productID: Int
    let name: String

    var displayName: String {
        name.isEmpty ? String(format: "Keyboard %04X:%04X", vendorID, productID) : name
    }
}

/// Which keyboards get Caps Lock → mute: the listed models, or every keyboard.
struct KeyboardSelection: Equatable {
    var all = false
    var ids: Set<KeyboardID> = []

    var isEmpty: Bool { !all && ids.isEmpty }

    func contains(vendorID: Int?, productID: Int?, name: String?) -> Bool {
        if all { return true }
        guard let vendorID, let productID else { return false }
        return ids.contains(KeyboardID(vendorID: vendorID, productID: productID, name: name ?? ""))
    }

    private enum Keys {
        static let ids = "keyboards"
        static let all = "allKeyboards"
    }

    static func load() -> KeyboardSelection {
        let d = UserDefaults.standard
        var s = KeyboardSelection()
        s.all = d.bool(forKey: Keys.all)
        if let data = d.data(forKey: Keys.ids), let ids = try? JSONDecoder().decode([KeyboardID].self, from: data) {
            s.ids = Set(ids)
        }
        return s
    }

    func save() {
        let d = UserDefaults.standard
        d.set(all, forKey: Keys.all)
        let sorted = ids.sorted { $0.displayName < $1.displayName }
        if let data = try? JSONEncoder().encode(sorted) { d.set(data, forKey: Keys.ids) }
    }
}

/// Tracks the selected keyboards (connect, disconnect, Bluetooth or USB), drives their Caps Lock
/// LEDs through the HID LED output element, and keeps the Caps Lock remap applied on them.
///
/// Only LED output elements are written. No input callbacks are registered, so no keystrokes
/// from any keyboard are read.
final class KeyboardController {
    enum Access { case granted, denied, unknown }

    enum LEDStatus {
        case ok, fault
        /// Opening a keyboard needs Input Monitoring.
        case needsPermission
        /// The keyboards opened, but none has a Caps Lock LED the computer controls.
        case noLight
        /// No keyboard could be opened for another reason.
        case unavailable
    }

    /// A connected keyboard model and how it is connected.
    struct Connected {
        let id: KeyboardID
        let transports: [String]
    }

    /// Persisted. Changing it removes the remap and darkens the LEDs on the old keyboards before
    /// the new ones are picked up.
    var selection: KeyboardSelection {
        didSet {
            guard selection != oldValue else { return }
            selection.save()
            reselect()
        }
    }

    /// Called on connection, LED, permission or remap status changes.
    var onChange: (() -> Void)?
    /// Called when any keyboard is attached or removed, selected or not (for the keyboard lists).
    var onAttachedChange: (() -> Void)?
    /// Every attached keyboard, refreshed from IOKit notifications (no polling).
    private(set) var attached: [Connected] = []

    /// Whether Caps Lock should be remapped. Set only while the F18 hot key is registered,
    /// so the key is never remapped to something nothing listens for.
    var remapEnabled = false {
        didSet {
            guard remapEnabled != oldValue else { return }
            if remapEnabled { applyRemapWithRetries() } else { remapper.remove(); setRemapStatus((0, 0)) }
        }
    }

    /// Desired LED state, set by the app delegate (on for a verified mute, or inverted: off).
    var ledOn = false {
        didSet { if ledOn != oldValue { requestLEDWrite() } }
    }

    /// Selected keyboards that are connected now, one entry per model.
    private(set) var connected: [Connected] = []
    /// Number of matching HID interfaces (a USB keyboard can have several).
    var interfaceCount: Int { devices.count }
    private(set) var access: Access = .unknown
    private(set) var remapStatus: (applied: Int, total: Int) = (0, 0)
    /// True while the last LED write failed on some keyboard (it is being retried).
    var hasLEDFault: Bool { !ledFaults.isEmpty }
    /// Keyboards whose last LED write failed.
    private var ledFaults: Set<KeyboardID> = []

    /// Light status of one connected keyboard model.
    func ledStatus(for id: KeyboardID) -> LEDStatus {
        if leds.contains(where: { Self.id(of: $0.device) == id }) { return ledFaults.contains(id) ? .fault : .ok }
        if opened.contains(where: { Self.id(of: $0) == id }) { return .noLight }
        return access == .granted ? .unavailable : .needsPermission
    }

    private static func id(of device: IOHIDDevice) -> KeyboardID {
        KeyboardID(vendorID: (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue ?? 0,
                   productID: (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0,
                   name: IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "")
    }

    private(set) lazy var remapper = CapsLockRemapper { [unowned self] service in
        let vid = (IOHIDServiceClientCopyProperty(service, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue
        let pid = (IOHIDServiceClientCopyProperty(service, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue
        let product = IOHIDServiceClientCopyProperty(service, kIOHIDProductKey as CFString) as? String
        return self.selection.contains(vendorID: vid, productID: pid, name: product)
    }

    private var manager: IOHIDManager
    private var managerOpen = false
    private var devices: [IOHIDDevice] = []
    /// Interfaces opened successfully (with or without an LED).
    private var opened: [IOHIDDevice] = []
    private var leds: [(device: IOHIDDevice, element: IOHIDElement)] = []
    private var openDeniedByPermission = false
    /// Permission state when the open was refused; a rebuild only happens on a real change.
    private var accessWhenDenied: Access = .unknown

    // LED writes run on their own queue (Bluetooth reports can be slow). Only the newest
    // request is written; older queued ones are skipped.
    private let ledQueue = DispatchQueue(label: "Hushlock.led")
    private let ledLock = NSLock()
    private var ledNewest = 0          // guarded by ledLock, read on ledQueue
    private var ledRequest = 0         // main thread

    private var notifyPort: IONotificationPortRef?
    private var serviceIterator: io_iterator_t = 0
    private var attachedIterators: [io_iterator_t] = []

    init() {
        selection = KeyboardSelection.load()
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func start() {
        if !selection.isEmpty { refreshAccess(request: true) }
        configureManager()
        watchEventServices()
        attached = Self.attachedKeyboards()   // after the notifications are armed, so none is missed
    }

    func stop() {
        // Remove the remap first so Caps Lock is back to normal even if the LED write stalls.
        remapEnabled = false
        // We cannot keep the indicator verified once we exit, so leave it dark.
        darkenLEDs()
        closeManager()
        if serviceIterator != 0 { IOObjectRelease(serviceIterator); serviceIterator = 0 }
        attachedIterators.forEach { IOObjectRelease($0) }
        attachedIterators = []
        if let notifyPort { IONotificationPortDestroy(notifyPort); self.notifyPort = nil }
    }

    /// Re-applies the remap and rewrites the LED, e.g. after wake: the OS may rewrite the LED
    /// from the keyboard's own Caps Lock state when it reconnects.
    func reassert() {
        retryLEDAccessIfNeeded()
        applyRemapWithRetries()
        requestLEDWrite()
        for delay in [0.5, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.requestLEDWrite() }
        }
    }

    func refreshAccess(request: Bool = false) {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: access = .granted
        case kIOHIDAccessTypeDenied: access = .denied
        default:
            access = .unknown
            // Writing the LED needs the keyboard opened, which macOS gates behind Input Monitoring.
            if request && IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) { access = .granted }
        }
    }

    /// If Input Monitoring was granted after a denied open, re-acquire fresh device handles:
    /// the permission decision is cached on the old ones.
    func retryLEDAccessIfNeeded() {
        guard openDeniedByPermission else { return }
        refreshAccess()
        // Only when the grant is new; otherwise a persistent refusal would loop.
        guard access == .granted, accessWhenDenied != .granted else { return }
        log.info("Input Monitoring granted; re-acquiring the keyboards")
        rebuildManager()
    }

    /// Every keyboard currently attached, one entry per model, whether selected or not. Read
    /// from the IOKit registry: listing needs no permission and opens nothing.
    static func attachedKeyboards() -> [Connected] {
        let matching = IOServiceMatching(kIOHIDDeviceKey) as NSMutableDictionary
        matching[kIOHIDDeviceUsagePageKey] = kHIDPage_GenericDesktop
        matching[kIOHIDDeviceUsageKey] = kHIDUsage_GD_Keyboard
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var transports: [KeyboardID: Set<String>] = [:]
        var service = IOIteratorNext(iterator)
        while service != 0 {
            func prop(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            if let vid = (prop(kIOHIDVendorIDKey) as? NSNumber)?.intValue,
               let pid = (prop(kIOHIDProductIDKey) as? NSNumber)?.intValue {
                let id = KeyboardID(vendorID: vid, productID: pid, name: prop(kIOHIDProductKey) as? String ?? "")
                transports[id, default: []].insert(prop(kIOHIDTransportKey) as? String ?? "?")
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return transports.map { Connected(id: $0.key, transports: $0.value.sorted()) }
            .sorted { $0.id.displayName.localizedCaseInsensitiveCompare($1.id.displayName) == .orderedAscending }
    }

    // MARK: HID device tracking

    private func configureManager() {
        guard !selection.isEmpty else { return }   // an empty matching list would match everything
        if selection.all {
            IOHIDManagerSetDeviceMatching(manager, [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
                                                    kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard] as CFDictionary)
        } else {
            // Every interface of the model, not only the keyboard one: the LED can sit on any.
            let criteria: [[String: Any]] = selection.ids.map { id in
                var c: [String: Any] = [kIOHIDVendorIDKey: id.vendorID, kIOHIDProductIDKey: id.productID]
                if !id.name.isEmpty { c[kIOHIDProductKey] = id.name }
                return c
            }
            IOHIDManagerSetDeviceMatchingMultiple(manager, criteria as CFArray)
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            guard let ctx else { return }
            Unmanaged<KeyboardController>.fromOpaque(ctx).takeUnretainedValue().deviceAdded(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            guard let ctx else { return }
            Unmanaged<KeyboardController>.fromOpaque(ctx).takeUnretainedValue().deviceRemoved(device)
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        managerOpen = true
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess {
            log.notice("IOHIDManagerOpen: 0x\(String(UInt32(bitPattern: result), radix: 16), privacy: .public)")
        }
    }

    private func closeManager() {
        guard managerOpen else { return }
        managerOpen = false
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    }

    /// Drops every device handle and matches again with a fresh manager. The old manager stops
    /// delivering callbacks at once, but its handles stay open until the LEDs of deselected
    /// keyboards are turned off on the LED queue, so a keyboard deselected while lit does not
    /// stay lit. Keyboards that stay selected keep their light until the new manager rewrites it.
    private func rebuildManager() {
        openDeniedByPermission = false
        let retiring = managerOpen ? manager : nil
        // Keep a light only if the new manager will match that same interface: explicit
        // selections match every interface of a model, "All keyboards" only keyboard ones.
        let lit = leds.filter { t in
            if selection.all {
                return !IOHIDDeviceConformsTo(t.device, UInt32(kHIDPage_GenericDesktop), UInt32(kHIDUsage_GD_Keyboard))
            }
            let id = Self.id(of: t.device)
            return !selection.contains(vendorID: id.vendorID, productID: id.productID, name: id.name)
        }
        managerOpen = false
        if let retiring {
            IOHIDManagerRegisterDeviceMatchingCallback(retiring, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(retiring, nil, nil)
            IOHIDManagerUnscheduleFromRunLoop(retiring, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
        devices.removeAll()
        leds.removeAll()
        opened.removeAll()
        bumpLEDGeneration()   // requests still queued for the old handles are skipped
        setLEDFaults([])
        updateConnected()     // publish the empty state; the new manager re-adds what is present
        if let retiring {
            ledQueue.async {
                for t in lit where !Self.write(t.device, t.element, false) {
                    log.error("could not turn off the LED of a released keyboard")
                }
                DispatchQueue.main.async { IOHIDManagerClose(retiring, IOOptionBits(kIOHIDOptionsTypeNone)) }
            }
        }
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        configureManager()
    }

    private func reselect() {
        log.info("keyboard selection changed")
        // Ownership, not the selection, decides what is removed, so keyboards just deselected
        // get their Caps Lock back. The hot key path re-applies the remap to the new set.
        remapper.remove()
        setRemapStatus((0, 0))
        if !selection.isEmpty { refreshAccess(request: true) }
        rebuildManager()
    }

    private func matchesSelection(_ device: IOHIDDevice) -> Bool {
        let vid = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue
        let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue
        let product = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String
        return selection.contains(vendorID: vid, productID: pid, name: product)
    }

    private func deviceAdded(_ device: IOHIDDevice) {
        guard matchesSelection(device), !devices.contains(where: { CFEqual($0, device) }) else { return }
        let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? "?"
        devices.append(device)
        attachLED(device)
        log.info("keyboard interface connected via \(transport, privacy: .public); LED interfaces: \(self.leds.count)")
        updateConnected()
        reassert()
    }

    private func deviceRemoved(_ device: IOHIDDevice) {
        guard devices.contains(where: { CFEqual($0, device) }) else { return }
        devices.removeAll { CFEqual($0, device) }
        leds.removeAll { CFEqual($0.device, device) }
        opened.removeAll { CFEqual($0, device) }
        log.info("keyboard interface removed")
        // Invalidate in-flight writes to the removed interface and rewrite the survivors.
        if leds.isEmpty { bumpLEDGeneration(); setLEDFaults([]) } else { requestLEDWrite() }
        // Publish first: the app ends a push-to-talk hold on this before any slower HID work.
        updateConnected()
        if devices.isEmpty { setRemapStatus((0, 0)) } else { applyRemap() }   // recount the survivors
    }

    /// Opens the interface (non-exclusive) and remembers its Caps Lock LED output element, if any.
    private func attachLED(_ device: IOHIDDevice) {
        let open = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard open == kIOReturnSuccess else {
            log.error("cannot open keyboard interface: 0x\(String(UInt32(bitPattern: open), radix: 16), privacy: .public)")
            refreshAccess()
            if open == kIOReturnNotPermitted { openDeniedByPermission = true; accessWhenDenied = access }
            return
        }
        opened.append(device)
        let query = [kIOHIDElementUsagePageKey: kHIDPage_LEDs, kIOHIDElementUsageKey: kHIDUsage_LED_CapsLock] as CFDictionary
        if let element = (IOHIDDeviceCopyMatchingElements(device, query, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement])?
            .first(where: { IOHIDElementGetType($0) == kIOHIDElementTypeOutput }) {
            leds.append((device, element))
        }
    }

    private func updateConnected() {
        var transports: [KeyboardID: Set<String>] = [:]
        for d in devices {
            transports[Self.id(of: d), default: []].insert(IOHIDDeviceGetProperty(d, kIOHIDTransportKey as CFString) as? String ?? "?")
        }
        connected = transports.map { Connected(id: $0.key, transports: $0.value.sorted()) }
            .sorted { $0.id.displayName < $1.id.displayName }
        onChange?()
    }

    // MARK: remap

    /// A keyboard's event service is published separately from (and sometimes after) the HID
    /// device. Watching for new event services means the remap is applied as soon as one
    /// exists. `apply()` only touches selected keyboards, so other services cost one cheap pass.
    private func watchEventServices() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
        let matching = IOServiceMatching("IOHIDEventService")
        let callback: IOServiceMatchingCallback = { ctx, iterator in
            KeyboardController.drain(iterator)
            guard let ctx else { return }
            Unmanaged<KeyboardController>.fromOpaque(ctx).takeUnretainedValue().applyRemapWithRetries()
        }
        let status = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, matching, callback,
                                                      Unmanaged.passUnretained(self).toOpaque(), &serviceIterator)
        if status == KERN_SUCCESS { Self.drain(serviceIterator) }   // arms the notification
        else { log.error("cannot watch HID event services: \(status)") }
        watchAttachedKeyboards(port)
    }

    /// Keeps `attached` current for the keyboard lists, whatever is selected.
    private func watchAttachedKeyboards(_ port: IONotificationPortRef) {
        let callback: IOServiceMatchingCallback = { ctx, iterator in
            KeyboardController.drain(iterator)
            guard let ctx else { return }
            Unmanaged<KeyboardController>.fromOpaque(ctx).takeUnretainedValue().attachedChanged()
        }
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            let matching = IOServiceMatching(kIOHIDDeviceKey) as NSMutableDictionary
            matching[kIOHIDDeviceUsagePageKey] = kHIDPage_GenericDesktop
            matching[kIOHIDDeviceUsageKey] = kHIDUsage_GD_Keyboard
            var iterator: io_iterator_t = 0
            let status = IOServiceAddMatchingNotification(port, type, matching, callback,
                                                          Unmanaged.passUnretained(self).toOpaque(), &iterator)
            if status == KERN_SUCCESS { Self.drain(iterator); attachedIterators.append(iterator) }   // arms it
            else { log.error("cannot watch keyboard arrivals: \(status)") }
        }
    }

    private func attachedChanged() {
        attached = Self.attachedKeyboards()
        onAttachedChange?()
    }

    private static func drain(_ iterator: io_iterator_t) {
        var service = IOIteratorNext(iterator)
        while service != 0 {
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
    }

    /// The event system can lag slightly behind service publication: a few bounded retries.
    private func applyRemapWithRetries() {
        applyRemap()
        for delay in [0.3, 1.5, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.applyRemap() }
        }
    }

    private func applyRemap() {
        remapper.removeDeselected()   // retries a cleanup that failed when the selection changed
        guard remapEnabled, !devices.isEmpty else { return }
        setRemapStatus(remapper.apply())
    }

    private func setRemapStatus(_ status: (applied: Int, total: Int)) {
        guard status != remapStatus else { return }
        remapStatus = status
        onChange?()
    }

    // MARK: LED

    private func bumpLEDGeneration() {
        ledRequest += 1
        ledLock.lock(); ledNewest = ledRequest; ledLock.unlock()
    }

    /// Turns every known LED off, waiting at most 0.5 s (Bluetooth can be slow). Always waits
    /// for the queue, so off-writes still pending for released keyboards finish too.
    private func darkenLEDs() {
        let targets = leds
        bumpLEDGeneration()
        let done = DispatchSemaphore(value: 0)
        ledQueue.async {
            for t in targets { _ = Self.write(t.device, t.element, false) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.5)
    }

    private func requestLEDWrite(attempt: Int = 0) {
        let targets = leds
        guard !targets.isEmpty else { return }
        bumpLEDGeneration()
        let generation = ledRequest
        let on = ledOn
        ledQueue.async { [weak self] in
            guard let self else { return }
            var failed = Set<KeyboardID>()
            for t in targets {
                // Checked before every write: a newer state must not be overwritten by the rest
                // of an older batch (a slow Bluetooth write can block for a while).
                self.ledLock.lock(); let stale = self.ledNewest != generation; self.ledLock.unlock()
                guard !stale else { return }
                if !Self.write(t.device, t.element, on) { failed.insert(Self.id(of: t.device)) }
            }
            DispatchQueue.main.async { self.ledWriteFinished(generation: generation, failed: failed, attempt: attempt) }
        }
    }

    /// A failed write is retried and reported, so a stale LED never goes unnoticed. Quick
    /// retries first, then every 15 s for as long as the fault lasts (no timer otherwise).
    private func ledWriteFinished(generation: Int, failed: Set<KeyboardID>, attempt: Int) {
        guard generation == ledRequest else { return }   // superseded by a newer request
        setLEDFaults(failed)
        guard !failed.isEmpty else { return }
        let delays = [0.5, 2.0, 5.0]
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt < delays.count ? delays[attempt] : 15)) { [weak self] in
            guard let self, self.ledRequest == generation else { return }
            self.requestLEDWrite(attempt: attempt + 1)
        }
    }

    private func setLEDFaults(_ faults: Set<KeyboardID>) {
        guard faults != ledFaults else { return }
        ledFaults = faults
        onChange?()
    }

    private static func write(_ device: IOHIDDevice, _ element: IOHIDElement, _ on: Bool) -> Bool {
        let value = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, element, mach_absolute_time(), on ? 1 : 0)
        let result = IOHIDDeviceSetValue(device, element, value)
        if result != kIOReturnSuccess {
            log.error("LED write failed: 0x\(String(UInt32(bitPattern: result), radix: 16), privacy: .public)")
        }
        return result == kIOReturnSuccess
    }
}
