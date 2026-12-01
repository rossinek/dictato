import Foundation
import os
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "RecordingActions")

/// An action offered after a recording ends: as a button on the notification
/// (when it ended in the background) or in the app (when it ended in the foreground).
struct RecordingAction: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        /// Opens `shortcuts://run-shortcut` with the recording ID as text input; the
        /// shortcut fetches the audio with "Get Recording".
        case runShortcut
        /// Opens the recording in the app.
        case openRecording
        /// Copies the transcript. Reserved for automatic transcription; not offered yet.
        case copyTranscript
    }

    var id = UUID()
    var title: String
    var kind: Kind
    var shortcutName = ""

    static let openRecording = RecordingAction(title: "Open Recording", kind: .openRecording)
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

    /// Runs `action` for a recording. Must be called while the app is in the foreground.
    func perform(_ action: RecordingAction, recordingID: UUID) {
        log.notice("Performing \(action.kind.rawValue) for \(recordingID)")
        switch action.kind {
        case .runShortcut:
            guard let url = Self.shortcutURL(name: action.shortcutName, recordingID: recordingID) else { return }
            UIApplication.shared.open(url)
        case .openRecording:
            AppState.shared.presentedRecordingID = recordingID
        case .copyTranscript:
            let state = AppState.shared
            if let recording = state.recording(id: recordingID), let t = state.transcription(for: recording) {
                UIPasteboard.general.string = t.postProcessedText ?? t.text
            } else {
                state.presentedRecordingID = recordingID
            }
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
