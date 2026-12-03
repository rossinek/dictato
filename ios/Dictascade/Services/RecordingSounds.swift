import AVFoundation
import os

private let log = Logger(subsystem: "com.dictascade.app", category: "RecordingSounds")

/// Short tones when a recording starts (rising) and stops (falling), so a start
/// from the lock screen, the Action Button or Siri can be heard. Played through
/// the app's own `.playAndRecord` session, which is active at both moments, so
/// they also play in the background. Settings → After Recording.
@MainActor
final class RecordingSounds {
    static let shared = RecordingSounds()
    static let enabledKey = "recordingSounds"

    private var player: AVAudioPlayer?
    private lazy var startTone = Self.tone(frequencies: [880, 1320])
    private lazy var stopTone = Self.tone(frequencies: [1320, 880])

    private var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    /// Played right after capture starts (it is in the first fraction of a second
    /// of the recording, which doesn't affect transcription). `enabled` is the
    /// recording's own choice (`Recording.playsSounds`); nil follows Settings.
    func playStart(enabled: Bool?) {
        guard enabled ?? isEnabled else { return }
        play(startTone)
    }

    /// Played after capture stops, before the session is deactivated. Returns
    /// once the tone has finished.
    func playStop(enabled: Bool?) async {
        guard enabled ?? isEnabled, play(stopTone) else { return }
        try? await Task.sleep(for: .milliseconds(Int(Self.duration * 1000) + 80))
    }

    @discardableResult
    private func play(_ data: Data) -> Bool {
        do {
            let player = try AVAudioPlayer(data: data)
            player.volume = 0.6
            player.play()
            self.player = player
            return true
        } catch {
            log.error("Could not play tone: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Tone synthesis

    private static let sampleRate = 44_100
    /// Each note's length; the tone is two notes.
    private static let noteDuration = 0.09
    private static var duration: Double { noteDuration * 2 }

    /// A two-note sine chime as a 16-bit mono WAV file in memory.
    private static func tone(frequencies: [Double]) -> Data {
        let noteFrames = Int(Double(sampleRate) * noteDuration)
        var samples: [Int16] = []
        samples.reserveCapacity(noteFrames * frequencies.count)
        for frequency in frequencies {
            for i in 0..<noteFrames {
                let t = Double(i) / Double(sampleRate)
                // 5 ms attack, exponential decay: a soft "ding" without clicks.
                let attack = min(1, t / 0.005)
                let decay = exp(-t * 18)
                let value = sin(2 * .pi * frequency * t) * attack * decay * 0.5
                samples.append(Int16(value * Double(Int16.max)))
            }
        }
        var data = Data()
        let dataBytes = samples.count * 2
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + dataBytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(dataBytes))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
