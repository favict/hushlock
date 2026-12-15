import Foundation
import IOKit.hid
import os

private let log = Logger(subsystem: "io.github.favict.Hushlock", category: "remap")

/// Remaps Caps Lock to F18 on the selected keyboards' HID event services only.
///
/// Uses the public IOHIDEventSystemClient API (what `hidutil property --matching … --set
/// UserKeyMapping` uses). Other keyboards are never touched. Per service, it records whether
/// it installed the entry and which Caps Lock entry, if any, it displaced, so `remove()` puts
/// back exactly what was there before.
final class CapsLockRemapper {
    static let capsLockUsage: UInt64 = 0x7_0000_0039
    static let f18Usage: UInt64 = 0x7_0000_006D
    private static let srcKey = "HIDKeyboardModifierMappingSrc"
    private static let dstKey = "HIDKeyboardModifierMappingDst"
    private static let mapKey = "UserKeyMapping" as CFString

    private struct Ownership {
        /// false when an identical entry was already present: it is not ours to remove.
        let installed: Bool
        /// A different Caps Lock mapping that was replaced, restored on removal.
        let displaced: [String: Any]?
    }

    /// Lives as long as the remapper: service objects do not retain their client, and using one
    /// after its client is freed aborts inside IOKit (seen on hardware).
    private let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    private let matches: (IOHIDServiceClient) -> Bool
    private var owned: [UInt64: Ownership] = [:]

    init(matches: @escaping (IOHIDServiceClient) -> Bool) {
        self.matches = matches
    }

    /// An unscheduled client keeps listing services that have since been terminated (seen on
    /// hardware after switching a keyboard between Bluetooth and USB), so dead ones are filtered out.
    private func keyboardServices() -> [IOHIDServiceClient] {
        guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] else { return [] }
        return services.filter {
            IOHIDServiceClientConformsTo($0, UInt32(kHIDPage_GenericDesktop), UInt32(kHIDUsage_GD_Keyboard)) != 0
                && Self.isAlive($0)
        }
    }

    private func targetServices() -> [IOHIDServiceClient] {
        keyboardServices().filter(matches)
    }

    /// True when the service's IOKit registry entry still exists.
    private static func isAlive(_ service: IOHIDServiceClient) -> Bool {
        exists(registryID(service))
    }

    private static func exists(_ id: UInt64) -> Bool {
        guard id != 0 else { return false }
        guard let matching = IORegistryEntryIDMatching(id) else { return true }   // unknown: keep
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard entry != 0 else { return false }
        IOObjectRelease(entry)
        return true
    }

    private static func registryID(_ service: IOHIDServiceClient) -> UInt64 {
        (IOHIDServiceClientGetRegistryID(service) as? NSNumber)?.uint64Value ?? 0
    }

    private static func mapping(of service: IOHIDServiceClient) -> [[String: Any]] {
        readMapping(of: service) ?? []
    }

    /// nil when the property could not be read (as opposed to an empty mapping).
    private static func readMapping(of service: IOHIDServiceClient) -> [[String: Any]]? {
        guard let value = IOHIDServiceClientCopyProperty(service, mapKey) else { return nil }
        return value as? [[String: Any]]
    }

    private static func usage(_ entry: [String: Any], _ key: String) -> UInt64? {
        (entry[key] as? NSNumber)?.uint64Value
    }

    private static func isOurs(_ entry: [String: Any]) -> Bool {
        usage(entry, srcKey) == capsLockUsage && usage(entry, dstKey) == f18Usage
    }

    /// Idempotent. Returns how many of the matching services carry the remap afterwards.
    @discardableResult
    func apply() -> (applied: Int, total: Int) {
        let services = targetServices()
        // Forget only services whose registry entry is confirmed gone: a failed enumeration
        // must not make our own entry look pre-existing later (it would survive quit).
        owned = owned.filter { Self.exists($0.key) }

        var applied = 0
        for service in services {
            let id = Self.registryID(service)
            var entries = Self.mapping(of: service)
            if entries.contains(where: Self.isOurs) {
                if owned[id] == nil { owned[id] = Ownership(installed: false, displaced: nil) }
                applied += 1
                continue
            }
            let displaced = entries.first { Self.usage($0, Self.srcKey) == Self.capsLockUsage }
            if let displaced { log.notice("replacing existing Caps Lock mapping \(String(describing: displaced), privacy: .public)") }
            entries.removeAll { Self.usage($0, Self.srcKey) == Self.capsLockUsage }
            entries.append([Self.srcKey: Self.capsLockUsage, Self.dstKey: Self.f18Usage])
            if IOHIDServiceClientSetProperty(service, Self.mapKey, entries as CFArray) {
                // Record ownership as soon as the write is accepted, so a slow readback can never
                // make our own entry look pre-existing (and survive quit).
                owned[id] = Ownership(installed: true, displaced: displaced)
                if Self.mapping(of: service).contains(where: Self.isOurs) { applied += 1 }
                else { log.notice("UserKeyMapping on service \(id) not visible yet") }
            } else {
                log.error("could not set UserKeyMapping on service \(id)")
            }
        }
        return (applied, services.count)
    }

    /// Removes only entries Hushlock installed and restores anything they displaced.
    /// Ownership is kept for a service whose removal could not be confirmed, and the removal
    /// is retried a few times (this runs at quit, the last chance before F18 is unregistered).
    func remove() {
        for attempt in 0..<3 {
            removeOnce()
            if owned.isEmpty { return }
            if attempt < 2 { usleep(50_000) }
        }
        log.error("could not confirm removal of the Caps Lock mapping on \(self.owned.count) service(s)")
    }

    /// Goes by ownership, not by the current selection, so a keyboard that was just deselected
    /// gets its Caps Lock back too.
    /// Removes our entry from keyboards that are no longer selected, if an earlier removal
    /// could not finish. Quiet when there is nothing to do.
    func removeDeselected() {
        guard !owned.isEmpty else { return }
        removeOnce(where: { !self.matches($0) })
    }

    private func removeOnce(where include: (IOHIDServiceClient) -> Bool = { _ in true }) {
        for service in keyboardServices() where include(service) {
            let id = Self.registryID(service)
            guard let ownership = owned[id] else { continue }
            guard ownership.installed else { owned[id] = nil; continue }
            guard var entries = Self.readMapping(of: service) else { continue }   // unreadable: keep and retry
            guard entries.contains(where: Self.isOurs) else { owned[id] = nil; continue }   // confirmed gone
            entries.removeAll(where: Self.isOurs)
            if let displaced = ownership.displaced { entries.append(displaced) }
            // Confirmed only by a readable mapping without our entry.
            if IOHIDServiceClientSetProperty(service, Self.mapKey, entries as CFArray),
               let after = Self.readMapping(of: service), !after.contains(where: Self.isOurs) {
                owned[id] = nil
            } else {
                log.error("could not remove UserKeyMapping from service \(id)")
            }
        }
        // Services that are gone took their mapping with them.
        owned = owned.filter { Self.exists($0.key) }
    }
}
