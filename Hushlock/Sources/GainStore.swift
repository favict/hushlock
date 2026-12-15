import Foundation
import os

private let log = Logger(subsystem: "io.github.favict.Hushlock", category: "gain")

/// Input gains saved before the gain-to-zero fallback changed them.
///
/// Every update is written atomically to disk *before* the caller touches a gain, so a
/// crash or power loss while muted never loses the original value. Entries are kept per
/// element until that element has been restored and read back, or the user has changed
/// it themselves.
final class GainStore {
    /// device UID -> element (as string) -> volume scalar
    private(set) var entries: [String: [String: Float32]] = [:]
    private let url: URL
    /// False when an unreadable journal could not be moved aside: never overwrite it.
    private var writable = true

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        url = base.appendingPathComponent("Hushlock", isDirectory: true).appendingPathComponent("saved-input-gains.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: [String: Float32]].self, from: data) {
            entries = decoded
        } else {
            // Never overwrite saved gains we could not read: keep the file aside for recovery.
            let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            do {
                try FileManager.default.moveItem(at: url, to: aside)
                log.error("saved input gains were unreadable; kept at \(aside.path, privacy: .public)")
            } catch {
                writable = false
                log.error("saved input gains unreadable and could not be moved aside; gain fallback disabled")
            }
        }
    }

    subscript(uid: String) -> [String: Float32]? { entries[uid] }

    /// Replaces the saved gains for one device (nil or empty removes it).
    /// Returns false, and changes nothing, if the file could not be written.
    @discardableResult
    func update(_ uid: String, _ gains: [String: Float32]?) -> Bool {
        var next = entries
        next[uid] = (gains?.isEmpty ?? true) ? nil : gains
        guard next != entries else { return true }
        guard writable else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            entries = next
            return true
        } catch {
            log.error("could not save input gains: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
