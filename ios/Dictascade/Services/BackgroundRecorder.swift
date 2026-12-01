import AVFoundation
import os

private let log = Logger(subsystem: "com.dictascade.app", category: "Recorder")

/// Captures the microphone with `AVAudioEngine` and streams 16 kHz mono 16-bit PCM
/// into a `CrashSafeWAVWriter`. Owned and driven from the main thread by `AppState`;
/// the tap runs on the audio thread and touches only the writer and the converter.
///
/// The session uses `.record` (not mixable), so another app starting playback
/// interrupts the recording, like Voice Memos. An interruption closes the file
/// and calls `onInterruption`; iOS does not allow restarting capture from the
/// background, so resuming is left to the user in the app.
final class BackgroundRecorder {
    enum RecorderError: LocalizedError {
        case noInput, converterUnavailable
        var errorDescription: String? {
            switch self {
            case .noInput: return "No microphone input is available"
            case .converterUnavailable: return "Cannot convert the microphone format"
            }
        }
    }

    /// RMS level of each captured buffer, delivered on the main queue.
    var onLevel: ((Float) -> Void)?
    /// Capture stopped by the system; the file is already closed. Passes the
    /// file's duration in seconds. Main queue.
    var onInterruption: ((TimeInterval) -> Void)?

    private var engine: AVAudioEngine?
    private var writer: CrashSafeWAVWriter?
    private var observers: [NSObjectProtocol] = []

    var isRunning: Bool { engine != nil }
    var duration: TimeInterval { writer?.durationSeconds ?? 0 }

    /// Starts capturing into `fileURL`, appending if the file already exists.
    func start(fileURL: URL) throws {
        stop()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        let writer = try CrashSafeWAVWriter(url: fileURL)
        self.writer = writer
        do {
            try startEngine(writer: writer)
        } catch {
            writer.close()
            self.writer = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
        observeSession()
        log.notice("Capture started: \(fileURL.lastPathComponent), \(String(format: "%.1f", writer.durationSeconds)) s already in file")
    }

    /// Stops capturing and closes the file. Returns the file's duration in seconds.
    @discardableResult
    func stop() -> TimeInterval {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        stopEngine()
        let duration = writer?.durationSeconds ?? 0
        if let writer {
            writer.close()
            self.writer = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            log.notice("Capture stopped: \(String(format: "%.1f", duration)) s")
        }
        return duration
    }

    // MARK: - Engine

    private func startEngine(writer: CrashSafeWAVWriter) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else { throw RecorderError.noInput }
        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(CrashSafeWAVWriter.sampleRate), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw RecorderError.converterUnavailable
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat,
                         block: Self.makeTap(converter: converter, outFormat: outFormat, writer: writer) { [weak self] rms in
            self?.onLevel?(rms)
        })
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine

        // Route changes (headset plugged in, Bluetooth) stop the engine; rebuild it
        // with the new input format and keep writing to the same file.
        observers.append(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        })
        log.info("Engine started: input \(inFormat.sampleRate) Hz, \(inFormat.channelCount) ch")
    }

    private func stopEngine() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    private func handleConfigurationChange() {
        guard let writer, engine != nil else { return }
        log.notice("Audio configuration changed, restarting engine")
        stopEngine()
        do {
            try startEngine(writer: writer)
        } catch {
            log.error("Engine restart failed: \(error.localizedDescription)")
            interrupt()
        }
    }

    /// Built outside any actor so the closure isn't main-actor isolated.
    private static func makeTap(
        converter: AVAudioConverter,
        outFormat: AVAudioFormat,
        writer: CrashSafeWAVWriter,
        level: @escaping (Float) -> Void
    ) -> AVAudioNodeTapBlock {
        let ratio = outFormat.sampleRate / converter.inputFormat.sampleRate
        return { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var consumed = false
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                if consumed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                inputStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, let channel = out.int16ChannelData else { return }
            writer.append(UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength)))

            var rms: Float = 0
            if let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                var sum: Float = 0
                for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
                rms = sqrt(sum / Float(buffer.frameLength))
            }
            DispatchQueue.main.async { level(rms) }
        }
    }

    // MARK: - Session events

    private func observeSession() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            log.notice("Audio session interrupted")
            self?.interrupt()
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            log.error("Media services were reset")
            self?.interrupt()
        })
    }

    private func interrupt() {
        guard writer != nil else { return }
        let duration = stop()
        onInterruption?(duration)
    }
}
