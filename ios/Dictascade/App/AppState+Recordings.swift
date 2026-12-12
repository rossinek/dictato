import ActivityKit
import AVFoundation
import Foundation
import os
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "Recordings")

/// Recording lifecycle: one engine for the record button, Siri/Shortcuts, the
/// Control Center control and the Live Activity. Audio goes to disk as it is
/// captured; transcription is a separate step (`transcribeRecording`).
extension AppState {
    enum StopTrigger {
        /// The record button, or the Live Activity's Stop while the app is open:
        /// transcribe right away with the result on screen if the model is loaded.
        case inApp
        /// Live Activity Stop, control, Siri, Shortcuts: transcribed automatically; in the background
        /// the Live Activity shows the progress and then the transcript.
        case background
        /// The AirPods mute gesture or Volume Down twice: like `background`; Settings →
        /// After Recording → Transcript Notification can be limited to it.
        case headset
    }

    enum RecordingError: LocalizedError {
        case microphoneDenied, notRecording, notFound, inProgress, alreadyTranscribed, anotherRecordingActive
        case startFailed(String)
        /// iOS doesn't let the app start the microphone from the background here.
        case backgroundStartDenied(String)

        var errorDescription: String? {
            switch self {
            case .microphoneDenied: return "Microphone access is denied. Allow it in Settings → Dictascade."
            case .notRecording: return "Nothing is being recorded"
            case .notFound: return "Recording not found"
            case .inProgress: return "The recording is still in progress. Stop it first."
            case .alreadyTranscribed: return "This recording is already transcribed and can't be extended"
            case .anotherRecordingActive: return "Another recording is in progress"
            case .startFailed(let reason): return "Could not start recording: \(reason)"
            case .backgroundStartDenied(let reason): return "Could not start recording in the background: \(reason)"
            }
        }
    }

    var activeRecording: Recording? {
        guard let activeRecordingID else { return nil }
        return recordings.first { $0.id == activeRecordingID }
    }

    func recording(id: UUID) -> Recording? {
        recordings.first { $0.id == id }
    }

    func fileURL(for recording: Recording) -> URL {
        recordingsDirectoryURL.appendingPathComponent(recording.fileName)
    }

    func transcription(for recording: Recording) -> Transcription? {
        guard let id = recording.transcriptionID else { return nil }
        return transcriptionHistory.first { $0.id == id }
    }

    func setupRecorderCallbacks() {
        recorder.onSamples = { [weak self] samples in
            self?.audioLevelMeter.append(samples)
        }
        recorder.onInterruption = { [weak self] duration in
            self?.handleInterruption(duration: duration)
        }
    }

    // MARK: - Start / pause / resume

    /// Starts a new recording, or returns the one in progress (resuming it if paused).
    /// `playsSounds`, `postsNotification` and `notificationTitle` are this
    /// recording's choices (nil = Settings / the default title); a recording
    /// already in progress keeps its own.
    @discardableResult
    func startRecording(
        modeID: UUID? = nil, name: String? = nil, playsSounds: Bool? = nil,
        postsNotification: Bool? = nil, notificationTitle: String? = nil
    ) async throws -> Recording {
        if let active = activeRecording {
            if active.status == .paused { try await resumeRecording(id: active.id) }
            return activeRecording ?? active
        }
        guard AVAudioApplication.shared.recordPermission != .denied else { throw RecordingError.microphoneDenied }
        // One audio session: the keyboard's open microphone gives way.
        KeyboardDictation.shared.close()

        let mode = modeID.flatMap { id in modes.first { $0.id == id } } ?? selectedMode
        let now = Date()
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let recording = Recording(
            name: trimmedName.isEmpty ? Recording.defaultName(for: now) : trimmedName,
            date: now, modeID: mode.id, modeName: mode.name, playsSounds: playsSounds,
            postsNotification: postsNotification,
            notificationTitle: notificationTitle.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        )
        // The record is saved before the file exists, so a crash at any point
        // leaves something the next launch can recover.
        recordings.insert(recording, at: 0)
        saveRecordings()

        // Set before the (possibly retried) session activation so a second start
        // meanwhile returns this recording instead of creating another.
        activeRecordingID = recording.id
        do {
            // Session first, then the Live Activity (an AudioRecordingIntent must show
            // one when recording begins, or the system stops it), then capture. See
            // BackgroundRecorder.activate() for why the order matters.
            try await recorder.activate()
            // Stopped while the session was still being activated (a second
            // press of the control, a quick Siri stop): don't start capturing.
            guard activeRecordingID == recording.id else {
                log.notice("Recording stopped before capture began: \(recording.id)")
                recorder.deactivateSession()
                return self.recording(id: recording.id) ?? recording
            }
            startLiveActivity(for: recording)
            try recorder.startCapture(fileURL: fileURL(for: recording))
        } catch {
            log.error("Start failed: \(String(describing: error), privacy: .public)")
            activeRecordingID = nil
            endLiveActivity()
            recordings.removeAll { $0.id == recording.id }
            try? FileManager.default.removeItem(at: fileURL(for: recording))
            saveRecordings()
            // Refused in the background (session or engine): the intent can still
            // continue in the foreground.
            if UIApplication.shared.applicationState != .active {
                throw RecordingError.backgroundStartDenied(BackgroundRecorder.describe(error as NSError))
            }
            throw RecordingError.startFailed(error.localizedDescription)
        }
        RecordingSounds.shared.playStart(enabled: recording.playsSounds)
        audioLevelMeter.reset()
        isRecording = true
        isPaused = false
        log.notice("Recording started: \(recording.id), mode \(mode.name)")
        activateHeadsetStop()
        return recording
    }

    /// The AirPods mute gesture (HeadsetStopControl) and Volume Down pressed twice
    /// (VolumeButtonStopControl) stop the recording.
    private func activateHeadsetStop() {
        HeadsetStopControl.shared.activate {
            Task { await AppState.shared.stopRecording(trigger: .headset) }
        }
        VolumeButtonStopControl.shared.activate {
            Task { await AppState.shared.stopRecording(trigger: .headset) }
        }
    }

    func pauseRecording() {
        guard let id = activeRecordingID, let i = recordings.firstIndex(where: { $0.id == id }),
              recordings[i].status == .recording else { return }
        recordings[i].duration = recorder.stop()
        recordings[i].status = .paused
        isRecording = false
        isPaused = true
        updateLiveActivity(for: recordings[i], pausedAt: .now)
        saveRecordings()
        log.notice("Recording paused at \(String(format: "%.1f", self.recordings[i].duration)) s")
    }

    /// Resumes the paused recording, or continues an interrupted one from history
    /// (appending to its file).
    func resumeRecording(id: UUID) async throws {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { throw RecordingError.notFound }
        if let activeRecordingID, activeRecordingID != id { throw RecordingError.anotherRecordingActive }
        guard recordings[i].transcriptionID == nil else { throw RecordingError.alreadyTranscribed }
        guard recordings[i].status != .recording else { return }

        let startsActivity = recordingActivity == nil
        if startsActivity { startLiveActivity(for: recordings[i]) }
        do {
            try await recorder.start(fileURL: fileURL(for: recordings[i]))
        } catch {
            log.error("Resume failed: \(error.localizedDescription)")
            if startsActivity { endLiveActivity() }
            throw RecordingError.startFailed(error.localizedDescription)
        }
        RecordingSounds.shared.playStart(enabled: recordings[i].playsSounds)
        audioLevelMeter.reset()
        recordings[i].status = .recording
        activeRecordingID = id
        isRecording = true
        isPaused = false
        updateLiveActivity(for: recordings[i], pausedAt: nil)
        saveRecordings()
        log.notice("Recording resumed: \(id)")
        activateHeadsetStop()
    }

    func togglePause() {
        if isPaused {
            guard let activeRecordingID else { return }
            Task {
                do { try await resumeRecording(id: activeRecordingID) } catch { log.error("\(error.localizedDescription)") }
            }
        } else {
            pauseRecording()
        }
    }

    // MARK: - Stop

    /// Stop Recording's notification parameters: replace what the start chose
    /// for the recording in progress. nil / empty leaves it as it is.
    func overrideNotification(posts: Bool?, title: String?) {
        guard let id = activeRecordingID, let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard posts != nil || !(title ?? "").isEmpty else { return }
        if let posts { recordings[i].postsNotification = posts }
        if let title, !title.isEmpty { recordings[i].notificationTitle = title }
        saveRecordings()
    }

    /// Stops the recording in progress and closes its file. Returns the finished recording.
    @discardableResult
    func stopRecording(trigger: StopTrigger) async -> Recording? {
        guard let id = activeRecordingID, let i = recordings.firstIndex(where: { $0.id == id }) else { return nil }

        // Finishing must survive the app being suspended right after a stop from
        // the lock screen. Everything below is fast; whatever doesn't finish is
        // recovered on the next launch (`recoverInterruptedRecordings`).
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "Finish recording") {
            log.warning("Background time expired while finishing a recording")
        }
        defer { UIApplication.shared.endBackgroundTask(taskID) }

        let wasCapturing = recorder.isRunning
        if wasCapturing {
            recordings[i].duration = recorder.stop(deactivatesSession: false)
        }
        recordings[i].status = .finished
        let recording = recordings[i]
        activeRecordingID = nil
        isRecording = false
        isPaused = false
        audioLevelMeter.reset()
        saveRecordings()
        // Stopped in the background: the Live Activity stays, shows the transcription
        // progress and then the transcript (see AppState+AutoTranscription.swift).
        if UIApplication.shared.applicationState != .active {
            await showTranscribingInLiveActivity(recording)
        } else {
            endLiveActivity()
        }
        log.notice("Recording finished: \(recording.id), \(String(format: "%.1f", recording.duration)) s")
        if wasCapturing {
            await RecordingSounds.shared.playStop(enabled: recording.playsSounds)
            recorder.deactivateSession()
        }

        await recordingDidEnd(recording, trigger: trigger)
        return recording
    }

    /// Stops and deletes the recording in progress.
    func discardRecording() {
        guard let id = activeRecordingID else { return }
        recorder.stop()
        activeRecordingID = nil
        isRecording = false
        isPaused = false
        audioLevelMeter.reset()
        endLiveActivity()
        deleteRecording(id: id)
        log.notice("Recording discarded")
    }

    private func handleInterruption(duration: TimeInterval) {
        guard let id = activeRecordingID, let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[i].duration = duration
        recordings[i].status = .interrupted
        let recording = recordings[i]
        activeRecordingID = nil
        isRecording = false
        isPaused = false
        audioLevelMeter.reset()
        saveRecordings()
        endLiveActivity()
        log.notice("Recording interrupted: \(id), \(String(format: "%.1f", duration)) s kept")
        Task { await recordingDidEnd(recording, trigger: .background) }
    }

    /// In the foreground: transcribe (record button, Stop in the Live Activity) or
    /// show the recording. A finished recording is transcribed automatically (not
    /// awaited here, so an intent that stopped it returns right away).
    private func recordingDidEnd(_ recording: Recording, trigger: StopTrigger) async {
        if UIApplication.shared.applicationState == .active {
            if trigger == .inApp, recording.status == .finished, isModelLoaded {
                transcribeInApp(recordingID: recording.id)
            } else {
                // The sheet shows the progress and then the transcript.
                presentedRecordingID = recording.id
                startAutoTranscription(of: recording, stoppedWithHeadset: trigger == .headset)
            }
        } else {
            // Registered before the exit check so the app doesn't exit in between.
            startAutoTranscription(of: recording, stoppedWithHeadset: trigger == .headset)
            exitWhenIdleInBackground()
        }
    }

    /// Record button flow: transcribe with progress on the home screen, then show the result.
    func transcribeInApp(recordingID: UUID) {
        isTranscribing = true
        transcriptionTask = Task {
            defer {
                isTranscribing = false
                isPostProcessing = false
                // Switched to another app while transcribing: the exit check
                // gave up meanwhile.
                if UIApplication.shared.applicationState == .background { exitWhenIdleInBackground() }
            }
            do {
                let transcription = try await transcribeRecording(id: recordingID, showsProgress: true)
                if Self.copyTranscriptEnabled { copyToPasteboard(transcription) }
                if let recording = recording(id: recordingID) {
                    await RecordingNotifications.shared.postTranscriptReady(
                        for: recording, text: transcription.postProcessedText ?? transcription.text,
                        stoppedWithHeadset: false)
                }
                // Stopped from the recording sheet: it shows the transcript itself.
                if presentedRecordingID == nil {
                    lastTranscriptionResult = transcription
                }
            } catch is CancellationError {
                log.info("Transcription cancelled")
            } catch {
                log.error("Transcription failed: \(error.localizedDescription)")
                failedRecordingID = recordingID
                isError = true
            }
        }
    }

    func cancelTranscription() {
        guard isTranscribing || isPostProcessing else { return }
        transcriptionTask?.cancel()
        transcriptionTask = nil
        isTranscribing = false
        isPostProcessing = false
        log.info("Transcription cancelled")
    }

    func dismissError() {
        isError = false
        failedRecordingID = nil
        failedRecordingURL = nil
    }

    /// Shares the audio of the recording whose transcription failed.
    func saveFailedRecording() {
        guard let id = failedRecordingID, let recording = recording(id: id) else { return }
        failedRecordingURL = fileURL(for: recording)
    }

    // MARK: - Transcription

    /// Transcribes a finished recording with its mode (or `mode`), stores the
    /// transcription in history and links it to the recording. Transcribing again
    /// replaces the previous text.
    @discardableResult
    func transcribeRecording(id: UUID, mode: TranscriptionMode? = nil, showsProgress: Bool = false) async throws -> Transcription {
        guard let recording = recording(id: id) else { throw RecordingError.notFound }
        guard !recording.isActive else { throw RecordingError.inProgress }
        guard let asrManager, isModelLoaded else { throw TranscriptionError.modelNotLoaded }
        let mode = mode ?? recording.modeID.flatMap { modeID in modes.first { $0.id == modeID } } ?? selectedMode
        guard let samples = loadAudioSamples(fileName: recording.fileName), !samples.isEmpty else {
            throw TranscriptionError.fileLoadFailed
        }

        transcribingRecordingID = id
        defer { transcribingRecordingID = nil }
        log.info("Transcribing recording \(id): \(samples.count) samples, mode \(mode.name)")

        let rawText: String
        #if DEBUG
        // Simulator testing: launch with `-mockTranscript "Some text"` to skip the
        // model (the simulator records silence); `mockTranscriptDelay` (seconds,
        // default 1) keeps "Transcribing…" on screen longer.
        if let mock = UserDefaults.standard.string(forKey: "mockTranscript") {
            let delay = UserDefaults.standard.double(forKey: "mockTranscriptDelay")
            try await Task.sleep(for: .seconds(delay > 0 ? delay : 1))
            rawText = mock
        } else {
            rawText = try await transcribeSamples(samples, with: asrManager)
        }
        #else
        rawText = try await transcribeSamples(samples, with: asrManager)
        #endif
        try Task.checkCancellation()
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TranscriptionError.emptyResult }

        var processedText: String?
        let trimmedPrompt = mode.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode.provider != .none, mode.provider == .appleIntelligence || mode.model != nil, !trimmedPrompt.isEmpty {
            if showsProgress {
                isTranscribing = false
                isPostProcessing = true
            }
            do {
                processedText = try await LLMService.postProcess(
                    provider: mode.provider, model: mode.model,
                    systemPrompt: trimmedPrompt, userMessage: text
                )
            } catch {
                log.error("Post-processing failed: \(error.localizedDescription)")
            }
            try Task.checkCancellation()
        }

        // The recording may have been deleted meanwhile.
        guard let r = recordings.firstIndex(where: { $0.id == id }) else { throw RecordingError.notFound }
        let transcription: Transcription
        if let existingID = recordings[r].transcriptionID,
           let t = transcriptionHistory.firstIndex(where: { $0.id == existingID }) {
            transcriptionHistory[t].text = text
            transcriptionHistory[t].postProcessedText = processedText
            transcriptionHistory[t].modeName = mode.name
            transcription = transcriptionHistory[t]
        } else {
            transcription = Transcription(
                text: text, postProcessedText: processedText, modeName: mode.name,
                audioFileName: recording.fileName, recordingID: id, date: recording.date, addedAt: .now
            )
            let insertAt = transcriptionHistory.firstIndex { $0.date < recording.date } ?? transcriptionHistory.count
            transcriptionHistory.insert(transcription, at: insertAt)
        }
        recordings[r].transcriptionID = transcription.id
        recordings[r].modeID = mode.id
        recordings[r].modeName = mode.name
        saveHistory()
        saveRecordings()
        cleanupOldRecordings()
        return transcription
    }

    /// Stores a transcript made outside `transcribeRecording` (the keyboard's
    /// dictations: no mode, no post-processing) and links it to its recording.
    func storeTranscript(_ text: String, forRecording id: UUID, modeName: String) {
        guard let r = recordings.firstIndex(where: { $0.id == id }) else { return }
        let recording = recordings[r]
        let transcription = Transcription(
            text: text, postProcessedText: nil, modeName: modeName,
            audioFileName: recording.fileName, recordingID: id, date: recording.date, addedAt: .now
        )
        let insertAt = transcriptionHistory.firstIndex { $0.date < recording.date } ?? transcriptionHistory.count
        transcriptionHistory.insert(transcription, at: insertAt)
        recordings[r].transcriptionID = transcription.id
        recordings[r].modeName = modeName
        saveHistory()
        saveRecordings()
        cleanupOldRecordings()
    }

    // MARK: - Editing

    func setMode(_ mode: TranscriptionMode, forRecording id: UUID) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[i].modeID = mode.id
        recordings[i].modeName = mode.name
        saveRecordings()
    }

    func renameRecording(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[i].name = trimmed
        saveRecordings()
    }

    /// Deletes an untranscribed recording (a transcribed one goes with its transcription).
    func deleteRecording(id: UUID) {
        guard id != activeRecordingID, let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        let recording = recordings.remove(at: i)
        if let t = transcriptionHistory.firstIndex(where: { $0.recordingID == id }) {
            transcriptionHistory[t].audioFileName = nil
            transcriptionHistory[t].recordingID = nil
            saveHistory()
        }
        try? FileManager.default.removeItem(at: fileURL(for: recording))
        saveRecordings()
    }

    // MARK: - Persistence & recovery

    private var recordingsFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Dictascade", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("recordings.json")
    }

    /// Writes the recordings and re-applies Delete History After (see AppState+HistoryRetention.swift).
    func saveRecordings() {
        writeRecordings()
        applyHistoryRetention()
    }

    func writeRecordings() {
        do {
            let data = try JSONEncoder().encode(recordings)
            try data.write(to: recordingsFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            log.error("Failed to save recordings: \(error.localizedDescription)")
        }
    }

    func loadRecordings() {
        guard let data = try? Data(contentsOf: recordingsFileURL) else { return }
        do {
            recordings = try JSONDecoder().decode([Recording].self, from: data)
        } catch {
            log.error("Failed to decode recordings: \(error.localizedDescription)")
        }
    }

    /// A recording still marked as recording/paused at launch belongs to a process
    /// that was killed: fix its WAV header, keep the audio and mark it interrupted.
    func recoverInterruptedRecordings() {
        var changed = false
        for i in recordings.indices where recordings[i].isActive {
            let url = fileURL(for: recordings[i])
            do {
                recordings[i].duration = try CrashSafeWAVWriter.repair(url: url)
                log.notice("Recovered recording \(self.recordings[i].id): \(String(format: "%.1f", self.recordings[i].duration)) s")
            } catch {
                log.error("Could not repair \(url.lastPathComponent): \(error.localizedDescription)")
            }
            recordings[i].status = .interrupted
            changed = true
        }
        if changed { saveRecordings() }

        // Live Activities left over from a killed process (an ended one with a
        // transcript isn't listed here and stays on the lock screen).
        for activity in Activity<RecordingAttributes>.activities where activity.content.state.phase != .transcribed {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    // MARK: - Live Activity

    func startLiveActivity(for recording: Recording) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            log.warning("Live Activities are disabled; the system may stop a recording started from an intent")
            return
        }
        let attributes = RecordingAttributes(
            recordingID: recording.id.uuidString,
            recordingName: recording.name,
            modeName: recording.modeName ?? ""
        )
        let state = RecordingAttributes.ContentState(timerStart: Date.now.addingTimeInterval(-recording.duration), pausedAt: nil)
        // Only one at a time: a previous recording's transcript goes away.
        for activity in Activity<RecordingAttributes>.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        do {
            recordingActivity = try Activity.request(attributes: attributes, content: .init(state: state, staleDate: nil), pushType: nil)
            log.notice("Live Activity started (app state \(UIApplication.shared.applicationState.rawValue))")
        } catch {
            log.error("Failed to start Live Activity: \(String(describing: error), privacy: .public)")
        }
    }

    func updateLiveActivity(for recording: Recording, pausedAt: Date?) {
        guard let recordingActivity else { return }
        let reference = pausedAt ?? .now
        let state = RecordingAttributes.ContentState(timerStart: reference.addingTimeInterval(-recording.duration), pausedAt: pausedAt)
        Task { await recordingActivity.update(.init(state: state, staleDate: nil)) }
    }

    func endLiveActivity() {
        guard let recordingActivity else { return }
        self.recordingActivity = nil
        Task { await recordingActivity.end(nil, dismissalPolicy: .immediate) }
    }
}
