import ActivityKit
import AppIntents
import Foundation
#if !WIDGET_EXTENSION
import UIKit
#endif

// Compiled into both the app and the widget extension. Intents here run in the
// app process; the widget extension only needs the types to build its controls
// (`WIDGET_EXTENSION` is defined for the extension target in project.yml).

struct RecordingAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// Recording start shifted forward by the time spent paused, so
        /// `Text(timerInterval: timerStart...)` shows the recorded length.
        var timerStart: Date
        /// Set while paused; freezes the timer.
        var pausedAt: Date?
        /// nil while recording (and in activities from older versions).
        var phase: Phase?
        /// The beginning of the transcript, once transcribed; nil when Show
        /// Transcript in Notifications is off (the text never leaves the app).
        var transcriptPreview: String?
        /// Recording length, once stopped.
        var duration: TimeInterval?
        /// Tapping the transcript copies it (Copy Transcript is on).
        var copiesOnTap: Bool?
        /// While transcribing: when it started and when it should be done (an
        /// estimate), for the ring that fills in the meantime.
        var transcriptionStart: Date?
        var transcriptionEstimatedEnd: Date?

        enum Phase: String, Codable, Hashable {
            case transcribing, transcribed
        }
    }

    var recordingID: String
    var recordingName: String
    var modeName: String
}

/// Control Center / lock screen / Action Button control: starts a recording,
/// or stops the one in progress.
struct RecordControlIntent: AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Record"
    static var description = IntentDescription("Starts a Dictascade recording, or stops the one in progress.")
    static var isDiscoverable = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    init() {}

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        let appState = await AppState.shared
        if await appState.activeRecording != nil {
            await appState.stopRecording(trigger: .background)
        } else {
            do {
                _ = try await appState.startRecording()
            } catch AppState.RecordingError.backgroundStartDenied {
                await RecordingNotifications.shared.postStartFailed()
                await appState.exitWhenIdleInBackground()
            }
        }
        #endif
        return .result()
    }
}

/// The Live Activity's Stop button. Runs in the app without opening it: stopped in
/// the background, the activity shows the transcription and then the transcript
/// on the lock screen (tap to copy), like a stop from the control. Only stops, so
/// a late tap never starts a new recording. On a locked device iOS asks to unlock
/// first even with `.alwaysAllowed`.
struct StopRecordingActivityIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Stop Recording"
    static var isDiscoverable = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    init() {}

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        let appState = await AppState.shared
        let isActive = await UIApplication.shared.applicationState == .active
        await appState.stopRecording(trigger: isActive ? .inApp : .background)
        #endif
        return .result()
    }
}
