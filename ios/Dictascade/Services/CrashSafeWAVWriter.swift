import Foundation

/// Writes 16-bit mono PCM to a WAV file so that the file is usable at any moment:
/// every buffer goes straight to the file with `write(2)` (no user-space buffering),
/// and the RIFF/data sizes in the header are refreshed about once a second. If the
/// process dies, at most the last tap buffer (~20–60 ms) is lost, and `repair(url:)`
/// fixes the header sizes from the file length on the next launch.
///
/// Thread-safe: `append` runs on the audio tap thread, `close` on the main thread.
final class CrashSafeWAVWriter {
    static let sampleRate = 16_000
    static let headerSize: UInt64 = 44
    private static let bytesPerFrame: UInt64 = 2

    let url: URL
    private let handle: FileHandle
    private let lock = NSLock()
    private var dataBytes: UInt64
    private var lastHeaderUpdate = Date.distantPast
    private var isClosed = false

    /// Opens `url` for appending, creating it with a header if it doesn't exist.
    /// An existing file is repaired first, so appending after a crash continues
    /// right after the last complete frame.
    init(url: URL) throws {
        self.url = url
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        if fm.fileExists(atPath: url.path) {
            try Self.repair(url: url)
        } else {
            guard fm.createFile(atPath: url.path, contents: Self.header(dataBytes: 0), attributes: attributes) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        handle = try FileHandle(forUpdating: url)
        let end = try handle.seekToEnd()
        dataBytes = end - Self.headerSize
    }

    deinit { close() }

    var durationSeconds: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Double(dataBytes / Self.bytesPerFrame) / Double(Self.sampleRate)
    }

    func append(_ samples: UnsafeBufferPointer<Int16>) {
        guard samples.count > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard !isClosed else { return }
        do {
            try handle.write(contentsOf: Data(buffer: samples))
            dataBytes += UInt64(samples.count) * Self.bytesPerFrame
            if Date().timeIntervalSince(lastHeaderUpdate) >= 1 {
                try writeSizes()
                lastHeaderUpdate = Date()
            }
        } catch {
            // Disk full or file gone; nothing sensible to do on the audio thread.
        }
    }

    /// Writes the final header sizes and closes the file. Safe to call twice.
    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        try? writeSizes()
        try? handle.synchronize()
        try? handle.close()
    }

    private func writeSizes() throws {
        let end = try handle.offset()
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: Self.le32(UInt32(clamping: Self.headerSize - 8 + dataBytes)))
        try handle.seek(toOffset: 40)
        try handle.write(contentsOf: Self.le32(UInt32(clamping: dataBytes)))
        try handle.seek(toOffset: end)
    }

    // MARK: - Header

    static func header(dataBytes: UInt64) -> Data {
        var d = Data()
        d.append(contentsOf: Array("RIFF".utf8))
        d.append(le32(UInt32(clamping: headerSize - 8 + dataBytes)))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        d.append(le32(16))                       // fmt chunk size
        d.append(le16(1))                        // PCM
        d.append(le16(1))                        // mono
        d.append(le32(UInt32(sampleRate)))
        d.append(le32(UInt32(sampleRate) * 2))   // byte rate
        d.append(le16(2))                        // block align
        d.append(le16(16))                       // bits per sample
        d.append(contentsOf: Array("data".utf8))
        d.append(le32(UInt32(clamping: dataBytes)))
        return d
    }

    /// Fixes the header of a file left open by a killed process: drops a trailing
    /// half frame and sets the sizes from the file length. Returns the duration.
    @discardableResult
    static func repair(url: URL) throws -> TimeInterval {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        var length = try handle.seekToEnd()
        if length < headerSize {
            // Killed before the header hit the disk: start over with an empty file.
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: header(dataBytes: 0))
            return 0
        }
        var data = length - headerSize
        if data % bytesPerFrame != 0 {
            data -= data % bytesPerFrame
            length = headerSize + data
            try handle.truncate(atOffset: length)
        }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header(dataBytes: data))
        return Double(data / bytesPerFrame) / Double(sampleRate)
    }

    private static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private static func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
}
