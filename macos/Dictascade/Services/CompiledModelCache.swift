import Darwin
import Foundation

/// Keeps a copy of Core ML's compiled-model cache where the system does not purge it.
///
/// Core ML stores compiled models in `~/Library/Caches/<bundle id>/com.apple.e5rt.e5bundlecache`
/// as `<OS build>/<model hash>/<hash>.bundle/…` and marks the files purgeable: when the
/// disk runs low, macOS deletes the files (the folders stay) and the next model load
/// compiles again — 15–30 s for Whisper instead of under a second. Restoring the files
/// from a copy makes Core ML use them as before.
struct CompiledModelCache {
    static let defaultsKey = "protectCompiledModelCache"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    struct Report: Equatable {
        /// Bundles copied back into the cache.
        var restored = 0
        /// Bundles copied into the backup.
        var backedUp = 0
        /// Backup bundles whose files are gone: the backup itself was purged.
        var purgedBackups = 0
    }

    let cache: URL
    let backup: URL
    /// Compiled models are tied to the OS build; other builds' backups are removed.
    let osBuild: String
    /// Copy the data instead of making an APFS clone (which costs no disk space while
    /// the original exists, but might share the original's purgeable mark).
    var copiesData = false
    /// Bundles with a file modified this recently may still be compiling; they are
    /// backed up on a later pass.
    var settleInterval: TimeInterval = 10

    private var fileManager: FileManager { .default }

    /// Copies back every backed-up bundle whose files are missing from the cache.
    /// Bundles that still have files are left alone.
    func restore() -> Report {
        var report = Report()
        let backupBuild = backup.appendingPathComponent(osBuild, isDirectory: true)
        for model in children(of: backupBuild) where isDirectory(model) {
            let cacheModel = cache.appendingPathComponent(osBuild, isDirectory: true)
                .appendingPathComponent(model.lastPathComponent, isDirectory: true)
            for item in children(of: model) {
                let target = cacheModel.appendingPathComponent(item.lastPathComponent)
                if isDirectory(item) {
                    let files = regularFiles(in: item)
                    if files.isEmpty {
                        report.purgedBackups += 1
                    } else if regularFiles(in: target).isEmpty,
                              copyTree(from: item, to: target, files: files, clone: true) {
                        report.restored += 1
                    }
                } else if !fileManager.fileExists(atPath: target.path) {
                    try? fileManager.createDirectory(at: cacheModel, withIntermediateDirectories: true)
                    try? copyFile(item, to: target, clone: true)
                }
            }
        }
        return report
    }

    /// Copies new or changed bundles from the cache into the backup and drops backups
    /// of other OS builds and of models the cache no longer lists.
    func backUp(now: Date = Date()) -> Report {
        var report = Report()
        for build in children(of: backup) where build.lastPathComponent != osBuild {
            try? fileManager.removeItem(at: build)
        }
        let cacheBuild = cache.appendingPathComponent(osBuild, isDirectory: true)
        let backupBuild = backup.appendingPathComponent(osBuild, isDirectory: true)
        guard isDirectory(cacheBuild) else { return report }

        for model in children(of: backupBuild)
        where !isDirectory(cacheBuild.appendingPathComponent(model.lastPathComponent)) {
            try? fileManager.removeItem(at: model)
        }

        for model in children(of: cacheBuild) where isDirectory(model) {
            let backupModel = backupBuild.appendingPathComponent(model.lastPathComponent, isDirectory: true)
            for item in children(of: model) {
                let target = backupModel.appendingPathComponent(item.lastPathComponent)
                if isDirectory(item) {
                    let files = regularFiles(in: item)
                    // Purged in the cache: the backup is what restores it.
                    guard !files.isEmpty else { continue }
                    guard files.values.allSatisfy({ now.timeIntervalSince($0.modified) >= settleInterval }) else {
                        continue
                    }
                    let existing = regularFiles(in: target)
                    if existing.isEmpty, isDirectory(target) { report.purgedBackups += 1 }
                    guard existing.mapValues(\.size) != files.mapValues(\.size) else { continue }
                    try? fileManager.removeItem(at: target)
                    if copyTree(from: item, to: target, files: files, clone: !copiesData) {
                        report.backedUp += 1
                    }
                } else if !fileManager.fileExists(atPath: target.path) {
                    try? fileManager.createDirectory(at: backupModel, withIntermediateDirectories: true)
                    try? copyFile(item, to: target, clone: !copiesData)
                }
            }
        }
        return report
    }

    /// Core ML's compiled copies of a model's weights for the current OS build: files
    /// within `tolerance` of the source `weight.bin` size (either way), e.g. the CPU program
    /// (`main_bnns/bnns_program.bnnsir`) and the GPU graph's `resources.bin`. Bundles
    /// still being written (`.tmp.` in the path) are skipped. Largest first.
    func compiledWeightFiles(sizedLike weightBytes: Int64, tolerance: Double = 0.02) -> [URL] {
        let build = cache.appendingPathComponent(osBuild, isDirectory: true)
        let range = Int64(Double(weightBytes) * (1 - tolerance))...Int64(Double(weightBytes) * (1 + tolerance))
        return regularFiles(in: build)
            .filter { range.contains($0.value.size) && !$0.key.contains(".tmp.") }
            .sorted { $0.value.size != $1.value.size ? $0.value.size > $1.value.size : $0.key < $1.key }
            .map { build.appendingPathComponent($0.key) }
    }

    func removeBackup() {
        try? fileManager.removeItem(at: backup)
    }

    /// Bytes of compiled models held in the backup.
    func backupSize() -> Int64 {
        regularFiles(in: backup).values.reduce(0) { $0 + $1.size }
    }

    // MARK: - Files

    private struct FileInfo {
        let size: Int64
        let modified: Date
    }

    private func children(of directory: URL) -> [URL] {
        (try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: []
        )) ?? []
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Regular files below `directory`, keyed by their path relative to it.
    private func regularFiles(in directory: URL) -> [String: FileInfo] {
        // The enumerator may report another spelling of the same folder (/private/var
        // for /var), so the relative path comes from the depth, not from a prefix.
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: keys) else {
            return [:]
        }
        var files: [String: FileInfo] = [:]
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else {
                continue
            }
            let relative = url.pathComponents.suffix(enumerator.level).joined(separator: "/")
            files[relative] = FileInfo(
                size: Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate ?? .distantPast
            )
        }
        return files
    }

    /// Copies a whole bundle; a partial copy is removed, since Core ML could take an
    /// incomplete bundle for a valid one.
    private func copyTree(from source: URL, to target: URL, files: [String: FileInfo], clone: Bool) -> Bool {
        do {
            for path in files.keys {
                let destination = target.appendingPathComponent(path)
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try copyFile(source.appendingPathComponent(path), to: destination, clone: clone)
            }
            return true
        } catch {
            for path in files.keys {
                try? fileManager.removeItem(at: target.appendingPathComponent(path))
            }
            return false
        }
    }

    private func copyFile(_ source: URL, to destination: URL, clone: Bool) throws {
        if clone, clonefile(source.path, destination.path, 0) == 0 { return }
        try? fileManager.removeItem(at: destination)
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
