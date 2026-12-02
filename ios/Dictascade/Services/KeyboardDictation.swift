import AVFoundation
import os
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "KeyboardDictation")

/// Records and transcribes for the dictation keyboard.
///
/// The keyboard extension can't hold Parakeet on older iPhones (jetsam), so the
/// app owns the microphone and the model, and the keyboard is only a remote:
/// - Cold start: the keyboard opens `dictascade://keyboard?request=…&host=…`,
///   the app opens the microphone in the foreground (iOS refuses a new session
///   in the background) and goes straight back to the host app.
/// - After a dictation the microphone stays open for a while ("ready"), so the
///   next one starts from a Darwin notification without leaving the host app.
/// - Every dictation is a `Recording` written to disk as it is captured, with
///   its transcript in History, so a keyboard or app crash loses nothing.
///
/// State goes to the keyboard through `KeyboardLink` (status file + notification).
@MainActor
final class KeyboardDictation: ObservableObject {
    static let shared = KeyboardDictation()

    @Published private(set) var phase: KeyboardLink.Phase = .off
    /// Going back to the host app didn't work: the user has to swipe back.
    @Published private(set) var showsReturnHint = false

    /// The microphone is open or a transcription is running: keeps the process
    /// from exiting in the background.
    var isActive: Bool { phase != .off || abandonedTranscriptions > 0 }
    /// Recordings the keyboard left behind, still being transcribed.
    private var abandonedTranscriptions = 0

    private var request: String?
    /// The dictation in progress, saved like any other recording (audio written
    /// as it is captured), so a keyboard or app crash loses nothing.
    private var recordingID: UUID?
    private static let modeName = "Keyboard"
    private var since: Date?
    private var text: String?
    private var failure: String?
    private var engine: AVAudioEngine?
    private let capture = CaptureBuffer()
    private var heartbeat: Timer?
    private var closeWhenIdle: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    /// A recording nobody controls is ended (and kept): the keyboard writes a
    /// heartbeat while it shows the recording.
    private static let keyboardGrace: TimeInterval = 8
    private static let keyboardGone: TimeInterval = 5

    #if DEBUG
    /// Simulator testing (`mockTranscript`, see CLAUDE.md): no real microphone.
    private var isMocked: Bool { UserDefaults.standard.string(forKey: "mockTranscript") != nil }
    #else
    private let isMocked = false
    #endif

    /// From the keyboard's URL (or the launch for it) until the app asked to
    /// go back to the host app.
    private var isReturning = false
    private var returnWaiters: [CheckedContinuation<Void, Never>] = []
    private var openedAt = Date()

    private init() {}

    /// Called once at launch.
    func observeKeyboard() {
        KeyboardLink.observe(KeyboardLink.startNotification) { [weak self] in
            MainActor.assumeIsolated { self?.startFromKeyboard() }
        }
        KeyboardLink.observe(KeyboardLink.stopNotification) { [weak self] in
            MainActor.assumeIsolated { self?.stop() }
        }
        KeyboardLink.observe(KeyboardLink.cancelNotification) { [weak self] in
            MainActor.assumeIsolated { self?.keyboardLeft() }
        }
        KeyboardLink.observe(KeyboardLink.discardNotification) { [weak self] in
            MainActor.assumeIsolated { self?.discard() }
        }
        // A status left by a process that was killed.
        publish()
    }

    // MARK: - Start

    /// `dictascade://keyboard?request=…&host=…` (the app is in the foreground).
    func handle(url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let request = items.first(where: { $0.name == "request" })?.value else { return }
        let host = items.first(where: { $0.name == "host" })?.value
        openedAt = Date()
        isReturning = true
        log.notice("Opened by the keyboard (host \(host ?? "-", privacy: .public))")
        begin(request: request, loadsModel: false)
        returnToHost(host)
    }

    /// The microphone is already open: no app switch.
    private func startFromKeyboard() {
        guard let request = KeyboardLink.readRequest(), request != self.request || phase != .recording else { return }
        guard engine != nil || isMocked && phase != .off else {
            // Not ready after all (the keyboard opens the app when nothing starts).
            log.notice("Start from the keyboard without an open microphone")
            return
        }
        begin(request: request, loadsModel: true)
    }

    private func begin(request: String, loadsModel: Bool) {
        closeWhenIdle?.cancel()
        self.request = request
        text = nil
        failure = nil
        guard AppState.shared.activeRecordingID == nil else {
            fail("Dictascade is already recording")
            return
        }
        do {
            try openMicrophone()
        } catch {
            log.error("Microphone didn't open: \(error.localizedDescription, privacy: .public)")
            closeMicrophone()
            fail(AVAudioApplication.shared.recordPermission == .denied
                ? "Microphone access is off for Dictascade" : "Microphone didn't start")
            return
        }
        // A dictation still recording (the keyboard asked again): kept.
        if phase == .recording { saveAbandonedRecording() }
        let now = Date()
        let state = AppState.shared
        let recording = Recording(
            name: "Keyboard " + now.formatted(.dateTime.day().month(.abbreviated).hour().minute()),
            date: now, modeID: nil, modeName: Self.modeName)
        // Saved before the file exists, like a regular recording: a recording
        // still marked as recording at launch is repaired and kept.
        state.recordings.insert(recording, at: 0)
        state.saveRecordings()
        recordingID = recording.id
        let writer = try? CrashSafeWAVWriter(url: state.fileURL(for: recording))
        if writer == nil { log.error("Keyboard recording file could not be created") }
        capture.start(writer: writer)
        since = now
        phase = .recording
        publish()
        log.notice("Recording for the keyboard")
        // Loaded meanwhile; the transcription waits for it. Opened by the
        // keyboard, only once the app is on its way back (`afterReturn`): the
        // load would slow the app switch down.
        if loadsModel { Task { await AppState.shared.ensureASRInitialized() } }
    }

    // MARK: - Stop / cancel

    private func stop() {
        guard phase == .recording else { return }
        let (id, samples) = finishRecording(status: .finished)
        phase = .transcribing
        publish()
        let request = request
        Task {
            let text = await transcribeAndStore(samples, recordingID: id)
            // A new dictation started meanwhile: this one was abandoned.
            guard request == self.request, phase == .transcribing else { return }
            if let text {
                self.text = text
                phase = .done
                publish()
                stayReady()
            } else {
                fail("Transcription failed")
            }
        }
    }

    /// Closes the audio file and the recording's record; returns what was captured.
    private func finishRecording(status: Recording.Status) -> (UUID?, [Float]) {
        var samples = capture.finish()
        #if DEBUG
        // No microphone in the mocked simulator run: silence of the same length.
        if isMocked, let since { samples = [Float](repeating: 0, count: Int(Date().timeIntervalSince(since) * 16_000)) }
        #endif
        let id = recordingID
        recordingID = nil
        let state = AppState.shared
        if let id, let index = state.recordings.firstIndex(where: { $0.id == id }) {
            state.recordings[index].duration = Double(samples.count) / 16_000
            state.recordings[index].status = status
            state.saveRecordings()
        }
        return (id, samples)
    }

    /// Transcribes into History. `nil`: failed, the recording stays in History
    /// untranscribed. Nothing audible: the recording is deleted.
    private func transcribeAndStore(_ samples: [Float], recordingID id: UUID?) async -> String? {
        let seconds = Double(samples.count) / 16_000
        do {
            let start = Date()
            let text = try await transcribe(samples, seconds: seconds)
            log.notice("Transcribed \(String(format: "%.1f", seconds)) s in \(String(format: "%.2f", Date().timeIntervalSince(start))) s for the keyboard")
            if let id {
                if text.isEmpty {
                    AppState.shared.deleteRecording(id: id)
                } else {
                    AppState.shared.storeTranscript(text, forRecording: id, modeName: Self.modeName)
                }
            }
            return text
        } catch {
            log.error("Transcription for the keyboard failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func transcribe(_ samples: [Float], seconds: Double) async throws -> String {
        #if DEBUG
        if let mock = UserDefaults.standard.string(forKey: "mockTranscript") {
            try? await Task.sleep(for: .milliseconds(500))
            return mock
        }
        #endif
        guard seconds >= 0.3 else { return "" }
        let state = AppState.shared
        await state.ensureASRInitialized()
        guard let manager = state.asrManager else { throw AppState.TranscriptionError.modelNotLoaded }
        return try await state.transcribeSamples(samples, with: manager)
    }

    /// ✕ on the keyboard: nothing is kept.
    private func discard() {
        guard phase == .recording else { return }
        let (id, _) = finishRecording(status: .finished)
        if let id { AppState.shared.deleteRecording(id: id) }
        log.notice("Keyboard dictation discarded")
        phase = .ready
        publish()
        stayReady()
    }

    /// The keyboard was hidden or is gone (crashed, killed): nobody will get
    /// the text, but the recording is kept and transcribed into History.
    private func keyboardLeft() {
        guard phase == .recording else { return }
        log.notice("The keyboard left: keeping its recording in History")
        saveAbandonedRecording()
        phase = .ready
        publish()
        stayReady()
    }

    private func saveAbandonedRecording() {
        let (id, samples) = finishRecording(status: .finished)
        guard let id else { return }
        // Too short to hold anything (the keyboard was only passed through).
        guard samples.count >= 16_000 else {
            AppState.shared.deleteRecording(id: id)
            return
        }
        abandonedTranscriptions += 1
        Task {
            _ = await transcribeAndStore(samples, recordingID: id)
            abandonedTranscriptions -= 1
            if !isActive, UIApplication.shared.applicationState == .background {
                AppState.shared.exitWhenIdleInBackground()
            }
        }
    }

    private func fail(_ reason: String) {
        if phase == .recording { saveAbandonedRecording() }
        failure = reason
        phase = .failed
        publish()
        stayReady()
    }

    /// Keeps the microphone open for the next dictation, then closes it.
    private func stayReady() {
        showsReturnHint = false
        closeWhenIdle?.cancel()
        let seconds = AppGroup.defaults?.object(forKey: KeyboardLink.micReadyKey) as? Int
            ?? KeyboardLink.defaultMicReadySeconds
        closeWhenIdle = Task { [weak self] in
            // The result has to reach the keyboard before the status says "off".
            try? await Task.sleep(for: .seconds(max(seconds, 2)))
            guard !Task.isCancelled, let self, self.phase != .recording, self.phase != .transcribing else { return }
            log.notice("Keyboard microphone closed after \(seconds) s idle")
            self.close()
        }
    }

    /// Closes the microphone; the next dictation opens the app again. Also
    /// called when a regular recording starts.
    func close() {
        closeWhenIdle?.cancel()
        guard phase != .off || engine != nil else { return }
        if phase == .recording { saveAbandonedRecording() }
        closeMicrophone()
        phase = .off
        showsReturnHint = false
        publish()
        if UIApplication.shared.applicationState == .background {
            AppState.shared.exitWhenIdleInBackground()
        }
    }

    // MARK: - Status

    private var status: KeyboardLink.Status {
        .init(phase: phase, request: request, heartbeat: Date(),
              since: phase == .recording ? since : nil,
              text: phase == .done ? text : nil,
              error: phase == .failed ? failure : nil)
    }

    private func publish() {
        KeyboardLink.writeStatus(status)
        KeyboardLink.post(KeyboardLink.statusNotification)
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: KeyboardLink.heartbeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.beat() }
        }
    }

    private func beat() {
        guard isActive else { return }
        // Heartbeat only: no notification, the keyboard polls for staleness.
        KeyboardLink.writeStatus(status)
        if phase == .recording, let since, Date().timeIntervalSince(since) > Self.keyboardGrace,
           KeyboardLink.keyboardAliveAge > Self.keyboardGone {
            keyboardLeft()
        }
    }

    // MARK: - Microphone

    private func openMicrophone() throws {
        startHeartbeat()
        guard engine == nil, !isMocked else { return }
        let session = AVAudioSession.sharedInstance()
        // Mixable: the session stays open between dictations and must not stop
        // other apps' audio. A2DP keeps Bluetooth headphones in music quality
        // (the built-in microphone records).
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat)
        else { throw CaptureError.noInput }
        let capture = capture
        let level = KeyboardLink.LevelFile(writing: true)
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / inFormat.sampleRate) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var consumed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, out.frameLength > 0, let channel = out.floatChannelData?[0] else { return }
            let samples = UnsafeBufferPointer(start: channel, count: Int(out.frameLength))
            level?.write(capture.append(samples))
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
        observeSession()
        log.notice("Keyboard microphone open (\(Int(inFormat.sampleRate)) Hz)")
    }

    private func closeMicrophone() {
        heartbeat?.invalidate()
        heartbeat = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// A call, Siri, another app's recording or a media reset: the engine is
    /// dead and can't be restarted from the background.
    private func observeSession() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        let lost: (String) -> Void = { [weak self] why in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                log.notice("Keyboard microphone lost: \(why, privacy: .public)")
                let wasRecording = self.phase == .recording
                self.close()
                if wasRecording {
                    self.failure = "Recording was interrupted"
                    self.phase = .failed
                    self.publish()
                    self.phase = .off
                }
            }
        }
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            lost("interruption")
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { _ in
            lost("media services reset")
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // Route change: the engine stopped itself; restart on the new route.
                guard let self, let engine = self.engine, !engine.isRunning else { return }
                do { try engine.start() } catch { lost("route change") }
            }
        })
    }

    // MARK: - Back to the host app

    /// iOS has no API for "back to the previous app"; `LSApplicationWorkspace`
    /// (private) opens the host by its bundle identifier, which the keyboard
    /// reads from the keyboard arbiter. If that fails the user swipes back.
    private func returnToHost(_ host: String?) {
        guard let host, host != Bundle.main.bundleIdentifier, !KeyboardLink.unreturnableHosts.contains(host) else {
            didAskToReturn(host: host, opened: false)
            return
        }
        // The system takes the request only once the app is active (the end of
        // the opening animation): asked earlier it waits for that anyway, and
        // from the background it is held for 10 s and refused. So: in the same
        // main-queue turn as the activation, with no polling in between (the
        // main actor is busy during a cold launch).
        var asked = false
        var observer: NSObjectProtocol?
        let ask: () -> Void = { [weak self] in
            guard !asked else { return }
            asked = true
            if let observer { NotificationCenter.default.removeObserver(observer) }
            // Synchronous XPC (0.2–0.5 s): off the main thread.
            Task.detached {
                var opened = Self.openApplication(host)
                if !opened {
                    try? await Task.sleep(for: .milliseconds(300))
                    opened = Self.openApplication(host)
                }
                await self?.didAskToReturn(host: host, opened: opened)
            }
        }
        if UIApplication.shared.applicationState == .active {
            ask()
        } else {
            observer = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in ask() }
            // Never active (the user left meanwhile): don't wait forever.
            Task {
                try? await Task.sleep(for: .seconds(3))
                ask()
            }
        }
    }

    private func didAskToReturn(host: String?, opened: Bool) {
        if let host {
            log.notice("Back to \(host, privacy: .public): \(opened), \(Int(Date().timeIntervalSince(self.openedAt) * 1000)) ms after the keyboard's URL")
        }
        isReturning = false
        returnWaiters.forEach { $0.resume() }
        returnWaiters = []
        Task {
            await AppState.shared.ensureASRInitialized()
        }
        Task {
            try? await Task.sleep(for: .milliseconds(1200))
            if UIApplication.shared.applicationState == .active, phase == .recording {
                log.notice("Still in the foreground: showing the swipe-back hint")
                showsReturnHint = true
            }
        }
    }

    /// The app was launched by the keyboard (known when the scene connects,
    /// before the URL is delivered): launch work waits for `afterReturn()`.
    func launchedByKeyboard() {
        guard !isReturning else { return }
        isReturning = true
        Task {
            // The URL never came.
            try? await Task.sleep(for: .seconds(5))
            if isReturning, engine == nil, phase == .off { didAskToReturn(host: nil, opened: false) }
        }
    }

    /// Returns once the app is on its way back to the host app (at once when
    /// it wasn't opened by the keyboard).
    func afterReturn() async {
        guard isReturning else { return }
        await withCheckedContinuation { returnWaiters.append($0) }
    }

    func dismissReturnHint(cancelRecording: Bool) {
        showsReturnHint = false
        if cancelRecording { discard() }
    }

    private nonisolated static func openApplication(_ bundleID: String) -> Bool {
        // Names assembled at runtime (private API).
        guard let workspaceClass = NSClassFromString(["LS", "Application", "Workspace"].joined()) as? NSObject.Type,
              let workspace = workspaceClass.perform(NSSelectorFromString("default" + "Workspace"))?
                  .takeUnretainedValue() as? NSObject
        else { return false }
        let selector = NSSelectorFromString("open" + "Application" + "WithBundleID:")
        guard workspace.responds(to: selector) else { return false }
        typealias Function = @convention(c) (AnyObject, Selector, NSString) -> Bool
        let function = unsafeBitCast(workspace.method(for: selector), to: Function.self)
        return function(workspace, selector, bundleID as NSString)
    }

    enum CaptureError: Error { case noInput }
}

/// Samples from the audio thread; kept only while a dictation is recorded.
private final class CaptureBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var collecting = false
    private var writer: CrashSafeWAVWriter?
    private var converted: [Int16] = []
    /// Adaptive noise floor (dB) for the keyboard's glow.
    private var floor: Float = -50

    /// `writer`: the recording's file, written buffer by buffer.
    func start(writer: CrashSafeWAVWriter?) {
        lock.lock(); defer { lock.unlock() }
        samples.removeAll(keepingCapacity: true)
        self.writer = writer
        collecting = true
    }

    func finish() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        collecting = false
        writer?.close()
        writer = nil
        let result = samples
        samples = []
        return result
    }

    /// Returns the loudness above the room's noise floor, 0…1.
    func append(_ buffer: UnsafeBufferPointer<Float>) -> Float {
        var sum: Float = 0
        for sample in buffer { sum += sample * sample }
        let decibels = 10 * log10(max(sum / Float(max(buffer.count, 1)), 1e-10))
        lock.lock(); defer { lock.unlock() }
        guard collecting else { return 0 }
        samples.append(contentsOf: buffer)
        if let writer {
            converted.removeAll(keepingCapacity: true)
            for sample in buffer { converted.append(Int16(max(-1, min(1, sample)) * 32767)) }
            converted.withUnsafeBufferPointer { writer.append($0) }
        }
        // Falls quickly to quiet moments, rises slowly.
        floor = decibels < floor ? decibels : floor + 0.02
        return min(max((decibels - floor - 6) / 30, 0), 1)
    }
}
