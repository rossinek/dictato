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
        if let id = UUID(uuidString: query), let recording = state.recording(id: id) {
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

// LiveActivityIntent lets perform() start the Live Activity while the app is in the
// background; without it ActivityKit refuses, and then iOS refuses the microphone.
struct StartRecordingIntent: AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Start Recording"
    static var description = IntentDescription(
        "Starts recording in the background and returns the recording right away (it is still running). If a recording is already in progress, returns that one."
    )
    // Runs on a locked device without opening the app (opening it would ask for Face ID).
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    // Background only: an intent that may continue in the foreground
    // (`supportedModes` with `.foreground`) makes Siri ask to unlock first.

    @Parameter(title: "Mode", description: "Mode used when the recording is transcribed. Defaults to the selected mode.")
    var mode: ModeEntity?

    @Parameter(title: "Name")
    var name: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Start recording") {
            \.$mode
            \.$name
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<RecordingEntity> {
        let modeID = mode.flatMap { UUID(uuidString: $0.id) }
        let recording = try await AppState.shared.startRecording(modeID: modeID, name: name)
        return .result(value: RecordingEntity(recording))
    }
}

/// Siri phrase ("Start recording in Dictascade"): no parameters and no returned
/// entity, like the lock screen control, so Siri can run it on a locked device.
/// Shortcuts use StartRecordingIntent, which returns the recording.
struct RecordWithSiriIntent: AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Record"
    static var description = IntentDescription("Starts a Dictascade recording in the background.")
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = try await AppState.shared.startRecording()
        return .result()
    }
}

struct StopRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "Stop Recording"
    static var description = IntentDescription(
        "Stops the recording in progress and returns it, including the audio file. Optionally transcribes it first (the model must have been loaded by opening Dictascade)."
    )
    static var openAppWhenRun = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Transcribe", default: false)
    var transcribe: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<RecordingEntity> {
        AppState.shared.intentsInProgress += 1
        defer { AppState.shared.intentsInProgress -= 1 }
        let state = AppState.shared
        guard let recording = await state.stopRecording(trigger: .background) else {
            throw AppState.RecordingError.notRecording
        }
        if transcribe {
            // Usually already running as the automatic transcription.
            if await state.autoTranscriptions[recording.id]?.value == nil {
                try await TranscribeRecordingIntent.ensureModelLoaded()
                try await state.transcribeRecording(id: recording.id)
            }
        }
        return .result(value: RecordingEntity(state.recording(id: recording.id) ?? recording))
    }
}

// MARK: - Get

struct GetLatestRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Latest Recording"
    static var description = IntentDescription("Returns the most recent recording with its audio file. Fails if it is still in progress.")
    static var openAppWhenRun = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<RecordingEntity> {
        guard let recording = AppState.shared.recordings.max(by: { $0.date < $1.date }) else {
            throw AppState.RecordingError.notFound
        }
        guard !recording.isActive else { throw AppState.RecordingError.inProgress }
        return .result(value: RecordingEntity(recording))
    }
}

struct GetRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Recording"
    static var description = IntentDescription(
        "Finds a recording by its ID (as passed by a notification action) or by name, and returns it with its audio file. Fails if it is still in progress."
    )
    static var openAppWhenRun = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "ID or Name")
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("Get recording \(\.$query)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<RecordingEntity> {
        let state = AppState.shared
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let match: Recording?
        if let id = UUID(uuidString: trimmed) {
            match = state.recording(id: id)
        } else {
            let byName = state.recordings.filter { $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }
            match = byName.first ?? state.recordings.first { $0.name.localizedCaseInsensitiveContains(trimmed) }
        }
        guard let match else { throw AppState.RecordingError.notFound }
        guard !match.isActive else { throw AppState.RecordingError.inProgress }
        return .result(value: RecordingEntity(match))
    }
}

// MARK: - Transcribe

struct TranscribeRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "Transcribe Recording"
    static var description = IntentDescription(
        "Transcribes a recording, saves the text in History and returns it. The model must have been loaded by opening Dictascade."
    )
    static var openAppWhenRun = false

    @Parameter(title: "Recording")
    var recording: RecordingEntity

    @Parameter(title: "Mode", description: "Defaults to the recording's mode.")
    var mode: ModeEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Transcribe \(\.$recording)") {
            \.$mode
        }
    }

    @MainActor
    static func ensureModelLoaded() async throws {
        let state = AppState.shared
        await state.ensureASRInitialized()
        guard state.isModelLoaded else { throw AppState.TranscriptionError.modelNotLoaded }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        AppState.shared.intentsInProgress += 1
        defer { AppState.shared.intentsInProgress -= 1 }
        let state = AppState.shared
        try await Self.ensureModelLoaded()
        let transcriptionMode = mode.flatMap { m in state.modes.first { $0.id.uuidString == m.id } }
        let t = try await state.transcribeRecording(id: recording.id, mode: transcriptionMode)
        return .result(value: t.postProcessedText ?? t.text)
    }
}

// MARK: - Transcribe File Intent

struct TranscribeFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Transcribe Audio"
    static var description: IntentDescription = "Transcribes an audio file and returns the text. The model must be loaded first by opening Dictascade."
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

        // In background mode we can't afford the time to download/compile the model.
        // The user must have opened the app at least once so the model is cached.
        if !appState.isModelLoaded {
            await appState.initializeASR()
        }
        guard appState.isModelLoaded else {
            throw AppState.TranscriptionError.modelNotLoaded
        }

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
            intent: RecordWithSiriIntent(),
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
            intent: GetLatestRecordingIntent(),
            phrases: [
                "Get the latest recording from \(.applicationName)",
            ],
            shortTitle: "Latest Recording",
            systemImageName: "waveform"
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
