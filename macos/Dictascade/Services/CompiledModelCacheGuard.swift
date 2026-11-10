import Foundation
import os

private let log = Logger(subsystem: "com.dictascade.app", category: "ModelCache")

/// Runs `CompiledModelCache` for the app's own Core ML cache, one operation at a time
/// (Settings → Transcription Models → Keep compiled models on disk).
actor CompiledModelCacheGuard {
    static let shared = CompiledModelCacheGuard()

    /// Set once a cloned backup turned out to be purged with its original; backups are
    /// then made as real copies.
    private static let copiesDataKey = "compiledModelCacheCopiesData"

    /// Compilation can still be writing files when a load returns.
    private static let backUpDelay: Duration = .seconds(15)

    private var pendingBackUp: Task<Void, Never>?

    private var cache: CompiledModelCache? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let bundleID = Bundle.main.bundleIdentifier, let osBuild = Self.osBuild else { return nil }
        return CompiledModelCache(
            cache: caches.appendingPathComponent(bundleID, isDirectory: true)
                .appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true),
            backup: support.appendingPathComponent("Dictascade/CompiledModels", isDirectory: true),
            osBuild: osBuild,
            copiesData: UserDefaults.standard.bool(forKey: Self.copiesDataKey)
        )
    }

    /// Core ML names its cache folder after the OS build ("26B123").
    private static let osBuild: String? = {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }()

    /// Call before loading a Core ML model: puts back compiled models the system purged.
    func restore() {
        guard CompiledModelCache.isEnabled, let cache else { return }
        let start = CFAbsoluteTimeGetCurrent()
        let report = cache.restore()
        notePurgedBackups(report)
        if report.restored > 0 {
            log.notice("""
                Restored \(report.restored) purged compiled model(s) in \
                \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - start), privacy: .public) s
                """)
        }
    }

    /// Call after a model was loaded: copies what was compiled since the last backup.
    func scheduleBackUp() {
        guard CompiledModelCache.isEnabled else { return }
        pendingBackUp?.cancel()
        pendingBackUp = Task {
            do { try await Task.sleep(for: Self.backUpDelay) } catch { return }
            backUp()
        }
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: CompiledModelCache.defaultsKey)
        pendingBackUp?.cancel()
        if enabled {
            backUp()
        } else {
            cache?.removeBackup()
            log.notice("Compiled model backup removed")
        }
    }

    func backupSize() -> Int64 {
        cache?.backupSize() ?? 0
    }

    private func backUp() {
        guard CompiledModelCache.isEnabled, let cache else { return }
        let start = CFAbsoluteTimeGetCurrent()
        let report = cache.backUp()
        notePurgedBackups(report)
        if report.backedUp > 0 {
            log.notice("""
                Backed up \(report.backedUp) compiled model(s) in \
                \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - start), privacy: .public) s \
                (\(cache.copiesData ? "copy" : "clone", privacy: .public))
                """)
        }
    }

    private func notePurgedBackups(_ report: CompiledModelCache.Report) {
        guard report.purgedBackups > 0 else { return }
        log.error("\(report.purgedBackups) backed-up compiled model(s) were purged; backups are now full copies")
        UserDefaults.standard.set(true, forKey: Self.copiesDataKey)
    }
}
