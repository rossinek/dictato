import os
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "AppState")

/// Ends the process once the app is idle in the background.
///
/// iOS grants an `AudioRecordingIntent` (lock screen control, Action Button, Siri,
/// Shortcuts) the right to open the microphone from the background only when the
/// intent launches the process. A process that is already alive in the background
/// (suspended after the app was used or after a recording) is refused every audio
/// session (`!int`, then `!pla` for a mixable one), so recording can't start
/// without unlocking. Tested on iOS 26: a recording started from the lock screen
/// control works after the app was closed in the app switcher and fails 30 s later
/// when the process is still alive.
///
/// So when the app has nothing left to do in the background, it exits, and the next
/// intent starts it fresh. Opening the app afterwards reloads the model (~1–2 s,
/// compiled models are cached).
extension AppState {
    /// Consecutive idle checks (every 0.5 s) before exiting. Short, because locking
    /// the phone and pressing the lock screen control right away must already find
    /// the process gone.
    private static let idleChecksBeforeExit = 2

    func observeBackgroundExit() {
        // Launched straight into the background (by an intent, or by Siri waiting
        // for the device to be unlocked): no didEnterBackground will come. The
        // first check waits for the intent to start: Siri launches the app ~5 s
        // before it calls perform().
        if UIApplication.shared.applicationState == .background {
            exitWhenIdleInBackground(initialDelay: .seconds(15))
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { AppState.shared.exitWhenIdleInBackground() }
        }
    }

    /// Exits once the app has been idle in the background for a few seconds. Called
    /// when the app enters the background and when a recording ends there. Keeps the
    /// process alive (with a background task) while checking, gives up after ~25 s.
    func exitWhenIdleInBackground(initialDelay: Duration = .zero) {
        guard backgroundExitTask == nil else { return }
        log.notice("In the background, will exit when idle")
        var taskID = UIBackgroundTaskIdentifier.invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "Exit when idle") {
            UIApplication.shared.endBackgroundTask(taskID)
        }
        backgroundExitTask = Task { @MainActor in
            defer {
                backgroundExitTask = nil
                UIApplication.shared.endBackgroundTask(taskID)
            }
            try? await Task.sleep(for: initialDelay)
            var idleChecks = 0
            for _ in 0..<24 {
                try? await Task.sleep(for: .milliseconds(500))
                guard UIApplication.shared.applicationState == .background, !Task.isCancelled else { return }
                idleChecks = isIdleForBackgroundExit ? idleChecks + 1 : 0
                if idleChecks >= Self.idleChecksBeforeExit {
                    log.notice("Idle in the background, exiting so the next recording intent launches the app fresh")
                    exit(0)
                }
            }
            log.notice("Still busy in the background, not exiting")
        }
    }

    /// `intentsInProgress` is raised by intents doing slow work (transcription).
    /// A model still loading doesn't count: every launch from an intent starts
    /// loading it, and waiting for that would let the process be suspended alive.
    private var isIdleForBackgroundExit: Bool {
        activeRecordingID == nil && transcribingRecordingID == nil && reTranscribingID == nil
            && !isTranscribing && !isPostProcessing && !isFileTranscribing
            && intentsInProgress == 0 && autoTranscriptions.isEmpty
            // The keyboard's microphone is open (recording or ready for the next dictation).
            && !KeyboardDictation.shared.isActive
    }
}
