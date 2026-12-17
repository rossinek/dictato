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

    /// Reads Core ML's compiled copies of a model's weights into the page cache, in the
    /// background. Core ML maps them and reads them by page faults during the first
    /// prediction: when macOS has evicted them (memory pressure), Whisper's first encode
    /// after a load took 3.5–3.9 s instead of ~1.2 s, while one sequential read takes
    /// 0.2–0.5 s. The pages stay reclaimable; nothing is held by the app.
    /// `includes` picks files by path (e.g. CPU program vs GPU graph), in that order.
    func prefetch(compiledWeightsOf weights: URL, matching includes: [String]) {
        guard let cache,
              let size = (try? weights.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return }
        let files = cache.compiledWeightFiles(sizedLike: Int64(size))
        let ordered = includes.flatMap { part in files.filter { $0.path.contains(part) } }
        guard !ordered.isEmpty else {
            log.notice("Prefetch: no compiled weights found for \(weights.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, privacy: .public)")
            return
        }
        Task.detached(priority: .userInitiated) {
            for file in ordered { Self.prefetch(file) }
        }
    }

    private nonisolated static func prefetch(_ file: URL) {
        let start = CFAbsoluteTimeGetCurrent()
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return }
        let size = Int(info.st_size)
        let resident = residentFraction(fd: fd, size: size)
        let chunk = 8 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16_384)
        defer { buffer.deallocate() }
        var total = 0
        while true {
            let count = read(fd, buffer, chunk)
            if count <= 0 { break }
            total += count
        }
        log.notice("""
            Prefetch: read \(total >> 20, privacy: .public) MB of \
            \(file.deletingLastPathComponent().lastPathComponent, privacy: .public)/\(file.lastPathComponent, privacy: .public) \
            (\(resident.map { String(format: "%.0f%%", $0 * 100) } ?? "?", privacy: .public) was in memory) in \
            \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - start), privacy: .public) s
            """)
    }

    /// Share of the file's pages in the page cache (mincore), for the log.
    private nonisolated static func residentFraction(fd: Int32, size: Int) -> Double? {
        guard let map = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else { return nil }
        defer { munmap(map, size) }
        let page = Int(getpagesize())
        var pages = [CChar](repeating: 0, count: (size + page - 1) / page)
        guard mincore(map, size, &pages) == 0 else { return nil }
        return Double(pages.lazy.filter { $0 & 1 != 0 }.count) / Double(pages.count)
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
