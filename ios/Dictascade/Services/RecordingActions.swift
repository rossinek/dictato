import Foundation
import os
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "RecordingActions")

/// An action offered after a recording ends: as a button on the notification
/// (when it ended in the background) or in the app (when it ended in the foreground).
struct RecordingAction: Identifiable, Codable, Equatable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        /// Opens the recording in the app.
        case openRecording
        /// Copies the transcript (once the recording is transcribed).
        case copyTranscript
        /// Deletes the recording with its audio and transcript.
        case deleteRecording
        /// Opens History.
        case openHistory
        /// Opens `shortcuts://run-shortcut` with the recording ID as text input; the
        /// shortcut fetches the audio with "Get Recording".
        case runShortcut

        var id: Self { self }

        var defaultTitle: String {
            switch self {
            case .openRecording: return "Open Recording"
            case .copyTranscript: return "Copy Transcript"
            case .deleteRecording: return "Delete Recording"
            case .openHistory: return "Open Recordings"
            case .runShortcut: return "Run Shortcut"
            }
        }

        var systemImage: String {
            switch self {
            case .openRecording: return "arrow.up.right"
            case .copyTranscript: return "doc.on.doc"
            case .deleteRecording: return "trash"
            case .openHistory: return "clock"
            case .runShortcut: return "square.2.layers.3d"
            }
        }

        /// Copy and delete run without opening the app (after unlocking).
        var opensApp: Bool {
            switch self {
            case .copyTranscript, .deleteRecording: return false
            case .openRecording, .openHistory, .runShortcut: return true
            }
        }
    }

    var id = UUID()
    var title: String
    var kind: Kind
    var shortcutName = ""

    static let openRecording = RecordingAction(title: "Open Recording", kind: .openRecording)

    init(title: String? = nil, kind: Kind, shortcutName: String = "") {
        self.title = title ?? kind.defaultTitle
        self.kind = kind
        self.shortcutName = shortcutName
    }

    /// A shortcut action without a shortcut name does nothing; it isn't offered.
    var isUsable: Bool {
        kind != .runShortcut || !shortcutName.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

@MainActor
final class RecordingActionsStore: ObservableObject {
    static let shared = RecordingActionsStore()
    static let maxButtons = 4

    /// Notification buttons, in order (iOS shows up to about four).
    @Published var buttons: [RecordingAction] { didSet { save() } }
    /// What tapping the notification body does.
    @Published var tapAction: RecordingAction { didSet { save() } }
    @Published var notifyWhenFinished: Bool { didSet { save() } }

    private struct Stored: Codable {
        var buttons: [RecordingAction]
        var tapAction: RecordingAction
        var notifyWhenFinished: Bool
    }

    private static let defaultsKey = "recordingActions"

    private init() {
        let stored = UserDefaults.standard.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        buttons = stored?.buttons ?? []
        tapAction = stored?.tapAction ?? .openRecording
        notifyWhenFinished = stored?.notifyWhenFinished ?? true
    }

    private func save() {
        let stored = Stored(buttons: buttons, tapAction: tapAction, notifyWhenFinished: notifyWhenFinished)
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        RecordingNotifications.shared.registerCategories()
    }

    func action(id: String) -> RecordingAction? {
        buttons.first { $0.id.uuidString == id }
    }

    /// Runs `action` for a recording. Copy and delete also work in the background
    /// (notification buttons that don't open the app); the others need the app
    /// in the foreground.
    func perform(_ action: RecordingAction, recordingID: UUID) {
        log.notice("Performing \(action.kind.rawValue) for \(recordingID) (app state \(UIApplication.shared.applicationState.rawValue))")
        let state = AppState.shared
        switch action.kind {
        case .runShortcut:
            guard let url = Self.shortcutURL(name: action.shortcutName, recordingID: recordingID) else { return }
            UIApplication.shared.open(url)
        case .openRecording:
            state.presentedRecordingID = recordingID
        case .copyTranscript:
            if let recording = state.recording(id: recordingID), let t = state.transcription(for: recording) {
                state.copyToPasteboard(t)
            } else if UIApplication.shared.applicationState == .active {
                // Not transcribed (yet): the sheet shows the progress or the button.
                state.presentedRecordingID = recordingID
            } else {
                log.notice("Nothing to copy: the recording isn't transcribed")
            }
        case .deleteRecording:
            state.deleteRecordingAndTranscription(id: recordingID)
        case .openHistory:
            state.presentedRecordingID = nil
            state.selectedTab = 1
        }
    }

    /// `shortcuts://run-shortcut?name=<X>&input=text&text=<recording ID>`
    static func shortcutURL(name: String, recordingID: UUID) -> URL? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: trimmed),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: recordingID.uuidString),
        ]
        return components.url
    }
}
