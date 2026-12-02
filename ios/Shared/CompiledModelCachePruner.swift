import Foundation
import MachO
import os

private let log = Logger(subsystem: "com.dictascade.app", category: "ModelCache")

/// Core ML keeps compiled models in `Library/Caches/<bundle id>/com.apple.e5rt.e5bundlecache`
/// and compiles them again for every new build of the binary, but never
/// removes the old copies (~300 MB each for Parakeet): in the simulator they
/// reached 25 GB for the app and 29 GB for the keyboard. When this image's
/// LC_UUID changed since the last launch, the whole cache is stale, so it is
/// deleted before any model loads (that load would compile anyway). The same
/// binary relaunched keeps its cache.
enum CompiledModelCachePruner {
    private static let key = "compiledModelCacheBinaryUUID"

    /// Call once per process, before the first Core ML model loads.
    static func pruneIfBinaryChanged() {
        guard let uuid = imageUUID(), let bundleID = Bundle.main.bundleIdentifier else { return }
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: key) != uuid else { return }
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundleID)
            .appendingPathComponent("com.apple.e5rt.e5bundlecache")
        if FileManager.default.fileExists(atPath: directory.path) {
            let start = Date()
            do {
                try FileManager.default.removeItem(at: directory)
                log.notice("Removed stale compiled models (new binary) in \(String(format: "%.2f", Date().timeIntervalSince(start))) s")
            } catch {
                log.error("Removing stale compiled models failed: \(error.localizedDescription)")
                return
            }
        }
        defaults.set(uuid, forKey: key)
    }

    /// LC_UUID of the image this file is linked into (the app, the keyboard,
    /// or their `.debug.dylib` in debug builds): a new one for every link.
    private static func imageUUID() -> String? {
        let header = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let load = command.load(as: load_command.self)
            if load.cmd == LC_UUID {
                return UUID(uuid: command.load(as: uuid_command.self).uuid).uuidString
            }
            command = command.advanced(by: Int(load.cmdsize))
        }
        return nil
    }
}
