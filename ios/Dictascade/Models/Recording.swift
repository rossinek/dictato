import Foundation

/// One audio recording made by the background recorder. The audio is a 16 kHz mono
/// 16-bit WAV in `<AppSupport>/Dictascade/Recordings/<fileName>`, written as it is
/// captured (see `CrashSafeWAVWriter`). A recording is transcribed later; the
/// resulting `Transcription` keeps `recordingID` and this record keeps `transcriptionID`.
struct Recording: Identifiable, Codable, Equatable {
    enum Status: String, Codable {
        /// Audio is being captured now.
        case recording
        /// Paused by the user in the app; can be resumed (appends to the same file).
        case paused
        /// Stopped normally.
        case finished
        /// Stopped by the system (phone call, another app's audio, app killed).
        /// Everything captured so far is kept; it can be resumed from the app.
        case interrupted
    }

    let id: UUID
    var name: String
    let date: Date
    /// Seconds of audio in the file.
    var duration: TimeInterval
    let fileName: String
    var status: Status {
        didSet {
            if !isActive, oldValue == .recording || oldValue == .paused { stoppedAt = .now }
        }
    }
    /// When the recording last stopped (finished, interrupted, or repaired after a
    /// crash); Delete History After counts from here while it has no transcription.
    /// nil in recordings made before this was added: `date + duration` is used.
    var stoppedAt: Date?
    /// Mode used for transcription; can be changed until the recording is transcribed.
    var modeID: UUID?
    var modeName: String?
    var transcriptionID: UUID?
    /// Start/stop tones for this recording, chosen when it starts (the Start
    /// Recording action's Sound parameter). nil = Settings → After Recording.
    var playsSounds: Bool?
    /// "Transcript ready" notification for this recording (Start Recording's Show
    /// Notification parameter). nil = Settings → After Recording → Transcript Notification.
    var postsNotification: Bool?
    /// That notification's title (Start Recording's Notification Title); nil = default.
    var notificationTitle: String?

    var isActive: Bool { status == .recording || status == .paused }

    /// Start of the Delete History After clock for an untranscribed recording.
    var retentionStart: Date { stoppedAt ?? date.addingTimeInterval(duration) }

    init(id: UUID = UUID(), name: String, date: Date = .now, modeID: UUID?, modeName: String?, playsSounds: Bool? = nil,
         postsNotification: Bool? = nil, notificationTitle: String? = nil) {
        self.id = id
        self.name = name
        self.date = date
        self.duration = 0
        self.fileName = "\(id.uuidString).wav"
        self.status = .recording
        self.modeID = modeID
        self.modeName = modeName
        self.playsSounds = playsSounds
        self.postsNotification = postsNotification
        self.notificationTitle = notificationTitle
    }

    static func defaultName(for date: Date) -> String {
        "Recording " + date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}
