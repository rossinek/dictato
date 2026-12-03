import Foundation
import notify

/// The channel between the dictation keyboard and the app, which records and
/// transcribes for it (the keyboard extension's memory limit is too small on
/// older iPhones). Small files in the App Group plus Darwin notifications.
enum KeyboardLink {
    // Keyboard → app (the app has to be running: Darwin notifications don't launch it).
    static let startNotification = "com.dictascade.app.keyboard.start"
    static let stopNotification = "com.dictascade.app.keyboard.stop"
    /// The keyboard went away: the recording ends and is kept in History.
    static let cancelNotification = "com.dictascade.app.keyboard.cancel"
    /// ✕: the recording is deleted.
    static let discardNotification = "com.dictascade.app.keyboard.discard"
    // App → keyboard: the status file changed.
    static let statusNotification = "com.dictascade.app.keyboard.status"

    /// Who records for the keyboard (`RecordingMode.rawValue`). No fallback
    /// from one to the other: what can't work shows its reason.
    static let recordingModeKey = "keyboardRecordingMode"

    enum RecordingMode: String, CaseIterable {
        /// Dictascade records and transcribes (opened for a moment when its
        /// microphone isn't open yet).
        case app
        /// The keyboard records through a hidden web view and transcribes by
        /// itself (too much memory for older iPhones).
        case webView

        static var current: RecordingMode {
            AppGroup.defaults?.string(forKey: KeyboardLink.recordingModeKey).flatMap(RecordingMode.init) ?? .app
        }
    }

    /// In the Keyboard mode: load Parakeet only for the transcription and the
    /// CTC vocabulary model only for rescoring, one after the other, releasing
    /// each right after (lower peak memory, slower transcription). Off by default.
    static let sequentialModelsKey = "keyboardSequentialModels"

    static var sequentialModels: Bool {
        AppGroup.defaults?.bool(forKey: sequentialModelsKey) ?? false
    }

    /// Seconds the app keeps the microphone open after a dictation, so the next
    /// one starts without opening the app (0: closes right away).
    static let micReadyKey = "keyboardMicReadySeconds"
    static let defaultMicReadySeconds = 5

    /// A status is trusted only this long after the app's last heartbeat.
    static let heartbeatInterval: TimeInterval = 1
    static let staleAfter: TimeInterval = 2.5

    /// Hosts that aren't apps the system can bring back to the front by their
    /// bundle identifier (opening Spotlight that way shows a black screen):
    /// there the keyboard records by itself.
    static let unreturnableHosts: Set<String> = ["com.apple.Spotlight", "com.apple.springboard"]

    enum Phase: String, Codable {
        /// Microphone open, nothing recorded (between dictations).
        case ready
        case recording
        case transcribing
        /// `text` holds the transcript of `request`.
        case done
        /// `error` says why `request` failed.
        case failed
        /// Microphone closed; the app has to be opened for the next dictation.
        case off
    }

    struct Status: Codable, Equatable {
        var phase: Phase
        /// The keyboard's request this status answers.
        var request: String?
        var heartbeat: Date
        var since: Date?
        var text: String?
        var error: String?

        var isFresh: Bool { Date().timeIntervalSince(heartbeat) < KeyboardLink.staleAfter }
    }

    private static func url(_ name: String) -> URL? {
        AppGroup.containerURL?.appendingPathComponent("KeyboardLink", isDirectory: true).appendingPathComponent(name)
    }

    private static func write(_ data: Data, to name: String) {
        guard let url = url(name) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Status (app writes)

    static func writeStatus(_ status: Status) {
        guard let data = try? JSONEncoder().encode(status) else { return }
        write(data, to: "status.json")
    }

    static func readStatus() -> Status? {
        guard let url = url("status.json"), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    // MARK: Request (keyboard writes)

    static func writeRequest(_ id: String) { write(Data(id.utf8), to: "request") }

    static func readRequest() -> String? {
        guard let url = url("request"), let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Keyboard heartbeat (keyboard writes while it shows the recording)

    static func touchKeyboardAlive() {
        var now = Date().timeIntervalSince1970
        write(Data(bytes: &now, count: MemoryLayout<Double>.size), to: "keyboard-alive")
    }

    static var keyboardAliveAge: TimeInterval {
        guard let url = url("keyboard-alive"), let data = try? Data(contentsOf: url),
              data.count == MemoryLayout<Double>.size else { return .infinity }
        let then = data.withUnsafeBytes { $0.loadUnaligned(as: Double.self) }
        return Date().timeIntervalSince1970 - then
    }

    // MARK: Level (app writes ~30 Hz, keyboard reads per frame)

    /// One Float32 in a file both sides keep open.
    final class LevelFile {
        private let descriptor: Int32

        init?(writing: Bool) {
            guard let url = KeyboardLink.url("level") else { return nil }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            descriptor = open(url.path, writing ? (O_RDWR | O_CREAT) : O_RDONLY, 0o644)
            guard descriptor >= 0 else { return nil }
        }

        deinit { close(descriptor) }

        func write(_ level: Float) {
            var value = level
            _ = pwrite(descriptor, &value, MemoryLayout<Float>.size, 0)
        }

        func read() -> Float {
            var value: Float = 0
            guard pread(descriptor, &value, MemoryLayout<Float>.size, 0) == MemoryLayout<Float>.size else { return 0 }
            return value.isFinite ? value : 0
        }
    }

    // MARK: Darwin notifications

    static func post(_ name: String) { notify_post(name) }

    /// Observes for the life of the process.
    static func observe(_ name: String, _ handler: @escaping () -> Void) {
        var token: Int32 = 0
        notify_register_dispatch(name, &token, DispatchQueue.main) { _ in handler() }
    }

    /// `dictascade://keyboard?request=<id>&host=<bundle id>`: starts recording in
    /// the foreground (iOS refuses a new microphone session in the background),
    /// then goes back to the host app.
    static func launchURL(request: String, host: String?) -> URL? {
        var components = URLComponents()
        components.scheme = "dictascade"
        components.host = "keyboard"
        components.queryItems = [URLQueryItem(name: "request", value: request)]
        if let host { components.queryItems?.append(URLQueryItem(name: "host", value: host)) }
        return components.url
    }
}
