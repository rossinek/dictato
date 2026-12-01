import BackgroundTasks
import os
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "AutoTranscription")

/// Transcribes a recording as soon as it ends, also when it was stopped from the
/// lock screen, the Action Button, Siri or the Live Activity.
///
/// The audio is already on disk before this starts, so nothing depends on it
/// finishing: if iOS suspends or ends the app meanwhile, the recording stays
/// untranscribed with a Transcribe button in History, as before. To finish in
/// the background, `TranscriptionKeepAlive` asks for background time right away.
extension AppState {
    static let autoTranscribeKey = "autoTranscribe"
    static let copyTranscriptKey = "copyTranscriptAutomatically"

    static var autoTranscribeEnabled: Bool {
        UserDefaults.standard.object(forKey: autoTranscribeKey) as? Bool ?? true
    }

    static var copyTranscriptEnabled: Bool {
        UserDefaults.standard.bool(forKey: copyTranscriptKey)
    }

    /// Starts the automatic transcription of a recording that just ended. The task
    /// is in `autoTranscriptions` until it finishes (which also keeps the app from
    /// exiting in the background); its value is nil when it didn't transcribe.
    @discardableResult
    func startAutoTranscription(of recording: Recording) -> Task<Transcription?, Never>? {
        guard Self.autoTranscribeEnabled, recording.status == .finished,
              recording.transcriptionID == nil, autoTranscriptions[recording.id] == nil else { return nil }
        let id = recording.id
        let keepAlive = TranscriptionKeepAlive(recordingName: recording.name)
        let task = Task { @MainActor [weak self] () -> Transcription? in
            guard let self else { return nil }
            defer {
                self.autoTranscriptions[id] = nil
                if UIApplication.shared.applicationState == .background {
                    self.exitWhenIdleInBackground()
                }
            }
            let transcription = await self.autoTranscribe(recordingID: id)
            keepAlive.end(success: transcription != nil)
            return transcription
        }
        autoTranscriptions[id] = task
        return task
    }

    private func autoTranscribe(recordingID id: UUID) async -> Transcription? {
        let start = Date.now
        log.notice("Auto-transcription of \(id) started (app state \(UIApplication.shared.applicationState.rawValue))")
        await ensureASRInitialized()
        guard isModelLoaded else {
            log.error("Auto-transcription skipped: the model didn't load")
            return nil
        }
        // One transcription at a time on the shared AsrManager.
        while transcribingRecordingID != nil || isTranscribing || reTranscribingID != nil || isFileTranscribing {
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard let recording = recording(id: id), recording.transcriptionID == nil else { return nil }
        do {
            let transcription = try await transcribeRecording(id: id)
            log.notice("Auto-transcription of \(id) done in \(String(format: "%.1f", Date.now.timeIntervalSince(start))) s")
            if Self.copyTranscriptEnabled { copyToPasteboard(transcription) }
            if UIApplication.shared.applicationState != .active {
                await RecordingNotifications.shared.postTranscribed(recording, transcription: transcription)
            }
            return transcription
        } catch {
            log.error("Auto-transcription of \(id) failed: \(error.localizedDescription)")
            return nil
        }
    }

    func copyToPasteboard(_ transcription: Transcription) {
        UIPasteboard.general.string = transcription.postProcessedText ?? transcription.text
        log.notice("Transcript copied to the clipboard (app state \(UIApplication.shared.applicationState.rawValue))")
    }

    /// Loads the model once; later callers wait for the same load.
    func ensureASRInitialized() async {
        if isModelLoaded { return }
        if asrInitialization == nil {
            asrInitialization = Task { await initializeASR() }
        }
        await asrInitialization?.value
        // Failed: allow a later attempt.
        if !isModelLoaded { asrInitialization = nil }
    }
}

/// Keeps the app running while a recording is transcribed in the background.
///
/// Asks for both kinds of background time at once: a background task (about
/// 30 s, always granted) and a continued processing task (iOS 26, as long as
/// needed with a progress indicator from the system). iOS may refuse the latter
/// because the app isn't in the foreground; that is only logged.
@MainActor
final class TranscriptionKeepAlive {
    private static let identifierPrefix = "com.dictascade.app.transcription"

    private var backgroundTaskID = UIBackgroundTaskIdentifier.invalid
    private var continuedTask: BGContinuedProcessingTask?
    private var result: Bool?
    /// Keeps this object alive until the submitted task has run and completed.
    private var pendingSelf: TranscriptionKeepAlive?

    init(recordingName: String) {
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "Transcribe recording") { [weak self] in
            log.warning("Background time expired during auto-transcription; the recording stays untranscribed if it doesn't finish")
            MainActor.assumeIsolated { self?.endBackgroundTask() }
        }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        log.notice("Background task started (\(remaining > 1e6 ? "unlimited, in the foreground" : String(format: "%.0f s", remaining), privacy: .public))")
        submitContinuedProcessing(title: recordingName)
    }

    /// Continued processing tasks are registered per identifier right before they
    /// are submitted (a wildcard registration at launch isn't matched: iOS ended the
    /// app with "No launch handler registered for task with identifier").
    private func submitContinuedProcessing(title: String) {
        let identifier = "\(Self.identifierPrefix).\(UUID().uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask, let self else {
                    task.setTaskCompleted(success: true)
                    return
                }
                self.attach(task)
            }
        }
        guard registered else {
            log.error("Could not register the continued processing task")
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Transcribing", subtitle: title)
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            pendingSelf = self
            log.notice("Continued processing task submitted")
        } catch {
            log.notice("Continued processing task refused: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func attach(_ task: BGContinuedProcessingTask) {
        if let result {
            task.setTaskCompleted(success: result)
            pendingSelf = nil
            return
        }
        log.notice("Continued processing task running")
        continuedTask = task
        task.progress.totalUnitCount = 1
        task.expirationHandler = { [weak self] in
            log.warning("Continued processing task expired")
            MainActor.assumeIsolated {
                self?.continuedTask = nil
                self?.pendingSelf = nil
            }
        }
    }

    func end(success: Bool) {
        result = success
        if let continuedTask {
            continuedTask.progress.completedUnitCount = 1
            continuedTask.setTaskCompleted(success: success)
            self.continuedTask = nil
            pendingSelf = nil
        }
        // A continued processing task that hasn't run yet completes as soon as
        // it does (see attach).
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }
}
