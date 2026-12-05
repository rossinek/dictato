import AppIntents
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Recording Entity

struct RecordingEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Recording"
    static var defaultQuery = RecordingEntityQuery()

    var id: UUID

    @Property(title: "Name")
    var name: String

    @Property(title: "Date")
    var date: Date

    @Property(title: "Duration (seconds)")
    var duration: Double

    @Property(title: "Status")
    var status: RecordingStatusAppEnum

    @Property(title: "Mode")
    var modeName: String?

    @Property(title: "Transcript")
    var transcript: String?

    /// The WAV file; empty while the recording is in progress.
    @Property(title: "Audio")
    var audio: IntentFile?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))"
        )
    }

    @MainActor
    init(_ recording: Recording) {
        let appState = AppState.shared
        id = recording.id
        name = recording.name
        date = recording.date
        duration = recording.duration
        status = RecordingStatusAppEnum(recording.status)
        modeName = recording.modeName
        if let t = appState.transcription(for: recording) {
            transcript = t.postProcessedText ?? t.text
        }
        if !recording.isActive {
            let url = appState.fileURL(for: recording)
            if FileManager.default.fileExists(atPath: url.path) {
                let safeName = recording.name.replacingOccurrences(of: "/", with: "-")
                audio = IntentFile(fileURL: url, filename: "\(safeName).wav", type: .wav)
            }
        }
    }
}

enum RecordingStatusAppEnum: String, AppEnum {
    case recording, paused, finished, interrupted

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Recording Status"
    static var caseDisplayRepresentations: [RecordingStatusAppEnum: DisplayRepresentation] = [
        .recording: "Recording",
        .paused: "Paused",
        .finished: "Finished",
        .interrupted: "Interrupted",
    ]

    init(_ status: Recording.Status) {
        self = RecordingStatusAppEnum(rawValue: status.rawValue) ?? .finished
    }
}

struct RecordingEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [RecordingEntity] {
        let state = AppState.shared
        return identifiers.compactMap { state.recording(id: $0) }.map { RecordingEntity($0) }
    }

    /// Matches the recording ID exactly, or the name (case-insensitive substring).
    @MainActor
    func entities(matching string: String) async throws -> [RecordingEntity] {
        let state = AppState.shared
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let recording = recordingWithID(in: query) {
            return [RecordingEntity(recording)]
        }
        return state.recordings
            .filter { $0.name.localizedCaseInsensitiveContains(query) }
            .map { RecordingEntity($0) }
    }

    @MainActor
    func suggestedEntities() async throws -> [RecordingEntity] {
        AppState.shared.recordings.prefix(20).map { RecordingEntity($0) }
    }
}

// MARK: - Start / Stop

enum AutoYesNo: String, AppEnum {
    case auto, yes, no

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Auto, Yes or No"
    static var caseDisplayRepresentations: [AutoYesNo: DisplayRepresentation] = [
        .auto: "Auto",
        .yes: "Yes",
        .no: "No",
    ]

    /// nil = as set in Settings.
    var value: Bool? {
        switch self {
        case .auto: return nil
        case .yes: return true
        case .no: return false
        }
    }
}

/// Stop Recording's Show Notification: nil value = as chosen at the start.
enum StopNotificationOption: String, AppEnum {
    case asStarted, yes, no

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "As Started, Yes or No"
    static var caseDisplayRepresentations: [StopNotificationOption: DisplayRepresentation] = [
        .asStarted: "As Started",
        .yes: "Yes",
        .no: "No",
    ]

    var value: Bool? {
        switch self {
        case .asStarted: return nil
        case .yes: return true
        case .no: return false
        }
    }
}

// LiveActivityIntent lets perform() start the Live Activity while the app is in the
// background; without it ActivityKit refuses, and then iOS refuses the microphone.
struct StartRecordingIntent: AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Start Recording"
    static var description = IntentDescription(
        "Starts recording in the background with the selected mode. Resumes a paused recording; does nothing if one is already running."
    )
    // Runs on a locked device without opening the app (opening it would ask for Face ID).
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(
        title: "Sound",
        description: "Tones when this recording starts and stops (also when stopped with AirPods). Auto follows Settings → After Recording.",
        default: .auto
    )
    var sound: AutoYesNo

    @Parameter(
        title: "Show Notification",
        description: "A notification when the transcript is ready. Auto follows Settings → After Recording → Transcript Notification.",
        default: .auto
    )
    var showNotification: AutoYesNo

    @Parameter(
        title: "Notification Title",
        description: "Title of that notification; an automation When a Notification Is Received can filter on it. Empty: Transcript ready.",
        default: "Transcript ready"
    )
    var notificationTitle: String?

    // Parameters listed in the block (not in the sentence) are under Show More;
    // ones left out of both are not shown at all.
    static var parameterSummary: some ParameterSummary {
        Summary("Start recording with sound \(\.$sound)") {
            \.$showNotification
            \.$notificationTitle
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = try await AppState.shared.startRecording(
            playsSounds: sound.value,
            postsNotification: showNotification.value,
            notificationTitle: notificationTitle
        )
        return .result()
    }
}

/// The Siri phrase ("Start recording in Dictascade"): with parameters or a
/// returned value Siri asks to unlock first, so it has neither. An App Shortcut's
/// intent can't be hidden, so it is also a Shortcuts action, named apart from
/// Start Recording.
struct RecordByVoiceIntent: AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Record"
    static var description = IntentDescription(
        "Starts recording in the background with the selected mode, with sounds as set in Settings. Start Recording does the same and can choose the sound."
    )
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = try await AppState.shared.startRecording()
        return .result()
    }
}

/// Stops the recording and returns its transcript. Shortcuts copies it to the
/// clipboard (Copy to Clipboard action): iOS refuses the pasteboard to the app
/// in the background, but not to Shortcuts run from the Action Button, Back Tap
/// or a Control Center Shortcut control.
struct StopRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "Stop Recording"
    static var description = IntentDescription(
        "Stops the recording in progress, transcribes it and returns the transcript. The recording is kept in History."
    )
    static var openAppWhenRun = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    // Override what Start Recording chose, only when this action stops the
    // recording (AirPods, the Live Activity or the app keep Start's choice).
    @Parameter(
        title: "Show Notification",
        description: "A notification when the transcript is ready. As Started keeps the choice made by Start Recording.",
        default: .asStarted
    )
    var showNotification: StopNotificationOption

    @Parameter(
        title: "Notification Title",
        description: "Title of that notification. Empty keeps the title set by Start Recording."
    )
    var notificationTitle: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Stop recording") {
            \.$showNotification
            \.$notificationTitle
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let state = AppState.shared
        state.intentsInProgress += 1
        defer { state.intentsInProgress -= 1 }
        state.overrideNotification(posts: showNotification.value, title: notificationTitle)
        guard let recording = await state.stopRecording(trigger: .background) else {
            throw AppState.RecordingError.notRecording
        }
        // Usually already running as the automatic transcription.
        if let task = state.autoTranscriptions[recording.id], let t = await task.value {
            return .result(value: t.postProcessedText ?? t.text)
        }
        if let stopped = state.recording(id: recording.id), let t = state.transcription(for: stopped) {
            return .result(value: t.postProcessedText ?? t.text)
        }
        try await ensureModelLoaded()
        let t = try await state.transcribeRecording(id: recording.id)
        return .result(value: t.postProcessedText ?? t.text)
    }
}

struct IsRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "Is Recording"
    static var description = IntentDescription("Returns whether a recording is in progress (also when paused).")
    static var openAppWhenRun = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: AppState.shared.activeRecording != nil)
    }
}

// MARK: - Get

struct GetRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Recording"
    static var description = IntentDescription(
        "Returns a recording with its transcript and audio file: the one with this ID or name, or the latest one when empty. Waits for its transcription to finish (or transcribes it). Fails if it is still in progress."
    )
    static var openAppWhenRun = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(
        title: "ID or Name",
        description: "Leave empty for the latest recording. A \"Transcript ready\" notification (or text containing a recording ID) gets the recording that posted it."
    )
    var query: String?

    @Parameter(
        title: "Hide Notification",
        description: "Removes this recording's \"Transcript ready\" notification from Notification Center.",
        default: true
    )
    var hideNotification: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Get recording \(\.$query)") {
            \.$hideNotification
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<RecordingEntity> {
        let state = AppState.shared
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let match: Recording?
        if trimmed.isEmpty {
            match = state.recordings.max(by: { $0.date < $1.date })
        } else if let byID = recordingWithID(in: trimmed) {
            match = byID
        } else if UUID(uuidString: trimmed) != nil {
            match = nil
        } else {
            let byName = state.recordings.filter { $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }
            if let byName = byName.first ?? state.recordings.first(where: { $0.name.localizedCaseInsensitiveContains(trimmed) }) {
                match = byName
            } else {
                match = await RecordingNotifications.shared.recordingID(forNotificationText: trimmed)
                    .flatMap { state.recording(id: $0) }
            }
        }
        guard let match else { throw AppState.RecordingError.notFound }
        guard !match.isActive else { throw AppState.RecordingError.inProgress }
        if hideNotification {
            RecordingNotifications.shared.removeTranscriptNotification(for: match.id)
        }
        state.intentsInProgress += 1
        defer { state.intentsInProgress -= 1 }
        // A recording stopped a moment ago (AirPods, Live Activity) is usually
        // still being transcribed automatically: wait for it, so a shortcut that
        // polls Is Recording and then gets the recording receives the transcript.
        if let task = state.autoTranscriptions[match.id] {
            _ = await task.value
        } else if match.status == .finished, state.transcription(for: match) == nil {
            // The process was ended before the automatic transcription finished.
            try await ensureModelLoaded()
            _ = try await state.transcribeRecording(id: match.id)
        }
        return .result(value: RecordingEntity(state.recording(id: match.id) ?? match))
    }
}

/// The recording whose ID appears anywhere in `text` (e.g. a notification's
/// Subtitle with Settings → Recording ID in Notifications).
@MainActor
private func recordingWithID(in text: String) -> Recording? {
    let pattern = /[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/
    for found in text.matches(of: pattern) {
        if let id = UUID(uuidString: String(found.output)), let recording = AppState.shared.recording(id: id) {
            return recording
        }
    }
    return nil
}

/// Loads the model if needed (the process may have been launched by the intent).
@MainActor
private func ensureModelLoaded() async throws {
    let state = AppState.shared
    await state.ensureASRInitialized()
    guard state.isModelLoaded else { throw AppState.TranscriptionError.modelNotLoaded }
}

// MARK: - Transcribe File Intent

struct TranscribeFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Transcribe Audio"
    static var description: IntentDescription = "Transcribes an audio file and returns the text."
    static var openAppWhenRun = false

    @Parameter(title: "Audio File", supportedContentTypes: [.audio])
    var file: IntentFile

    @Parameter(title: "Mode")
    var mode: ModeEntity?

    @MainActor
    func perform() async throws -> some ReturnsValue<String> {
        AppState.shared.intentsInProgress += 1
        defer { AppState.shared.intentsInProgress -= 1 }
        let appState = AppState.shared

        // Needs the model downloaded (in Settings); loading it takes a few seconds.
        try await ensureModelLoaded()

        // Resolve the transcription mode
        let transcriptionMode: TranscriptionMode
        if let mode,
           let match = appState.modes.first(where: { $0.id.uuidString == mode.id }) {
            transcriptionMode = match
        } else {
            transcriptionMode = appState.selectedMode
        }

        // Write file data to a temp URL so AVAudioFile can read it
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(file.filename ?? "audio.wav")
        try file.data.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let text = try await appState.transcribeFileAsync(url: tempURL, mode: transcriptionMode)
        return .result(value: text)
    }
}

// MARK: - Mode Entity

struct ModeEntity: AppEntity {
    var id: String
    var name: String

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Mode"
    static var defaultQuery = ModeEntityQuery()

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

struct ModeEntityQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [ModeEntity] {
        AppState.shared.modes
            .filter { identifiers.contains($0.id.uuidString) }
            .map { ModeEntity(id: $0.id.uuidString, name: $0.name) }
    }

    @MainActor
    func suggestedEntities() async throws -> [ModeEntity] {
        AppState.shared.modes.map { ModeEntity(id: $0.id.uuidString, name: $0.name) }
    }
}

// MARK: - Shortcuts Provider

struct DictascadeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RecordByVoiceIntent(),
            phrases: [
                "Start recording in \(.applicationName)",
                "Start recording with \(.applicationName)",
                "Record with \(.applicationName)",
            ],
            shortTitle: "Start Recording",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: StopRecordingIntent(),
            phrases: [
                "Stop recording in \(.applicationName)",
                "Stop recording with \(.applicationName)",
                "Stop \(.applicationName)",
            ],
            shortTitle: "Stop Recording",
            systemImageName: "stop.fill"
        )
        AppShortcut(
            intent: TranscribeFileIntent(),
            phrases: [
                "Transcribe a file with \(.applicationName)",
                "Transcribe audio with \(.applicationName)",
            ],
            shortTitle: "Transcribe Audio",
            systemImageName: "doc.text"
        )
    }
}
