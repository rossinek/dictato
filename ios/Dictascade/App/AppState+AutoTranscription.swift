import ActivityKit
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
    /// Settings → After Recording → Copy Transcript: copy when the recording is
    /// stopped from the Live Activity (or in the app) and when its transcript is
    /// tapped on the lock screen. Both open the app, which is the only place iOS
    /// lets it write the pasteboard.
    static let copyTranscriptKey = "copyTranscript"
    /// Settings → After Recording → Show Transcript on Lock Screen: after a
    /// recording stopped in the background, the ended Live Activity keeps the
    /// transcript on the lock screen; otherwise it goes away once transcribed.
    static let keepTranscriptKey = "keepTranscriptOnLockScreen"

    static var copyTranscriptEnabled: Bool {
        UserDefaults.standard.object(forKey: copyTranscriptKey) as? Bool ?? true
    }

    static var keepTranscriptEnabled: Bool {
        UserDefaults.standard.object(forKey: keepTranscriptKey) as? Bool ?? true
    }

    /// Starts the automatic transcription of a recording that just ended. The task
    /// is in `autoTranscriptions` until it finishes (which also keeps the app from
    /// exiting in the background); its value is nil when it didn't transcribe.
    /// `stoppedWithHeadset` (AirPods mute gesture) decides the transcript
    /// notification when it is limited to that.
    @discardableResult
    func startAutoTranscription(of recording: Recording, stoppedWithHeadset: Bool = false) -> Task<Transcription?, Never>? {
        guard recording.status == .finished,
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
            await self.showTranscriptInLiveActivity(recordingID: id, transcription: transcription)
            if let transcription {
                await RecordingNotifications.shared.postTranscriptReady(
                    for: self.recording(id: id) ?? recording,
                    text: transcription.postProcessedText ?? transcription.text,
                    stoppedWithHeadset: stoppedWithHeadset)
            }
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
            // Only in the foreground: iOS refuses the pasteboard in the background
            // (PBErrorDomain 11); there the lock screen transcript copies on tap.
            if Self.copyTranscriptEnabled, UIApplication.shared.applicationState == .active {
                copyToPasteboard(transcription)
            }
            return transcription
        } catch {
            log.error("Auto-transcription of \(id) failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// iOS refuses this in the background (PBErrorDomain 11, logged only by the
    /// system), also to a Live Activity button and the widget extension.
    /// Returns whether the clipboard changed (`changeCount` doesn't move when
    /// iOS refuses the write).
    @discardableResult
    func copyToPasteboard(_ transcription: Transcription) -> Bool {
        let before = UIPasteboard.general.changeCount
        UIPasteboard.general.string = transcription.postProcessedText ?? transcription.text
        let copied = UIPasteboard.general.changeCount != before
        log.notice("Transcript copied: \(copied) (app state \(UIApplication.shared.applicationState.rawValue))")
        return copied
    }

    // MARK: - Live Activity after the recording

    private func liveActivities(for recordingID: UUID) -> [Activity<RecordingAttributes>] {
        Activity<RecordingAttributes>.activities.filter { $0.attributes.recordingID == recordingID.uuidString }
    }

    /// The recording's Live Activity switches to "Transcribing…" instead of ending.
    func showTranscribingInLiveActivity(_ recording: Recording) async {
        guard let activity = recordingActivity else { return }
        recordingActivity = nil
        var state = activity.content.state
        state.pausedAt = .now
        state.phase = .transcribing
        state.duration = recording.duration
        state.transcriptionStart = .now
        state.transcriptionEstimatedEnd = .now.addingTimeInterval(estimatedTranscriptionTime(for: recording))
        await activity.update(.init(state: state, staleDate: nil))
    }

    /// How long the transcription should take, for the Live Activity's ring.
    /// Parakeet takes ~0.15 s for 10 s of audio on an iPhone 15 Pro; loading the
    /// model and LLM post-processing cost more, so the ring rather fills a bit
    /// late than waits full.
    private func estimatedTranscriptionTime(for recording: Recording) -> TimeInterval {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "mockTranscript") != nil {
            let delay = UserDefaults.standard.double(forKey: "mockTranscriptDelay")
            return delay > 0 ? delay : 1
        }
        #endif
        var seconds = 1.5 + recording.duration * 0.03
        if !isModelLoaded { seconds += 4 }
        return seconds
    }

    /// Shows the beginning of the transcript (or only "Transcript ready" when
    /// Notification Body is Private) and ends the activity, so it stays
    /// on the lock screen only (an hour, or until tapped) — or ends it right away
    /// when Show Transcript on Lock Screen is off or there is no transcript.
    func showTranscriptInLiveActivity(recordingID: UUID, transcription: Transcription?) async {
        for activity in liveActivities(for: recordingID) {
            guard let transcription, Self.keepTranscriptEnabled else {
                await activity.end(nil, dismissalPolicy: .immediate)
                continue
            }
            var state = activity.content.state
            state.phase = .transcribed
            // Not even sent to ActivityKit when Notification Body is Private.
            state.transcriptPreview = RecordingNotifications.transcriptLeavesApp
                ? String((transcription.postProcessedText ?? transcription.text).prefix(240)) : nil
            state.copiesOnTap = Self.copyTranscriptEnabled
            // Not longer than Delete History After keeps the transcript.
            let keep = min(3600, HistoryRetention.current.interval ?? 3600)
            await activity.end(.init(state: state, staleDate: nil), dismissalPolicy: .after(.now.addingTimeInterval(keep)))
        }
    }

    /// The transcript on the lock screen was tapped (`dictascade://copy?id=`):
    /// copies it, or shows the recording when Copy Transcript is off.
    func openTranscriptFromLiveActivity(recordingID: UUID) async {
        await waitUntilActive()
        if recording(id: recordingID) == nil {
            // Deleted meanwhile (Delete History After, or by hand).
            selectedTab = 1
        } else if Self.copyTranscriptEnabled,
           let recording = recording(id: recordingID), let transcription = transcription(for: recording) {
            copyToPasteboard(transcription)
        } else {
            presentedRecordingID = recordingID
        }
        for activity in liveActivities(for: recordingID) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// A URL from the Live Activity arrives while the app is still becoming
    /// active; the pasteboard and the foreground flow need it active.
    func waitUntilActive() async {
        for _ in 0..<30 where UIApplication.shared.applicationState != .active {
            try? await Task.sleep(for: .milliseconds(100))
        }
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
