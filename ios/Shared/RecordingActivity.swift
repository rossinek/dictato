import ActivityKit
import AppIntents
import Foundation

// Compiled into both the app and the widget extension. Intents here run in the
// app process; the widget extension only needs the types to build its buttons
// (`WIDGET_EXTENSION` is defined for the extension target in project.yml).

struct RecordingAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// Recording start shifted forward by the time spent paused, so
        /// `Text(timerInterval: timerStart...)` shows the recorded length.
        var timerStart: Date
        /// Set while paused; freezes the timer.
        var pausedAt: Date?
    }

    var recordingID: String
    var recordingName: String
    var modeName: String
}

/// Stop button in the Live Activity and the Dynamic Island.
///
/// On a locked device iOS 26 asks to unlock before running it. Tried without
/// success: adding AudioRecordingIntent, using the lock screen control's
/// RecordControlIntent, and a plain AppIntent run in the widget extension
/// (chronod requested the unlock before calling it there too). The lock screen
/// control stops a recording without unlocking.
struct StopRecordingActivityIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Stop Recording"
    static var isDiscoverable = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    init() {}

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await AppState.shared.stopRecording(trigger: .background)
        #endif
        return .result()
    }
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
