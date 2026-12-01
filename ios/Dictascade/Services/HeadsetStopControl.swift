import AVFAudio
import os

private let log = Logger(subsystem: "com.dictascade.app", category: "HeadsetStop")

/// Stops the recording with the AirPods / Beats mute gesture (stem press while
/// the microphone is in use), also in the background, e.g. after a start by
/// Siri on a locked phone.
///
/// iOS mutes the app's input and posts `AVAudioApplication.inputMuteStateChangeNotification`
/// (iOS 17+; the handler API is macOS-only); we unmute and stop instead. iOS
/// sends the gesture only to a `.voiceChat` session (`BackgroundRecorder.sessionMode`):
/// with `.measurement` nothing arrived. Play/Pause through `MPRemoteCommandCenter`
/// never arrived either (the app plays nothing, so it isn't Now Playing).
@MainActor
final class HeadsetStopControl {
    static let shared = HeadsetStopControl()

    /// Settings → After Recording → Stop with AirPods (on by default). Off: raw
    /// input (`.measurement`) and no gesture.
    static let enabledKey = "stopWithAirPods"
    nonisolated static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    private var onStop: (() -> Void)?
    private var muteObserver: NSObjectProtocol?

    func activate(onStop: @escaping () -> Void) {
        guard Self.isEnabled, self.onStop == nil else { return }
        self.onStop = onStop
        try? AVAudioApplication.shared.setInputMuted(false)
        muteObserver = NotificationCenter.default.addObserver(
            forName: AVAudioApplication.inputMuteStateChangeNotification, object: nil, queue: .main
        ) { note in
            let muted = (note.userInfo?[AVAudioApplication.muteStateKey] as? NSNumber)?.boolValue ?? false
            guard muted else { return }
            MainActor.assumeIsolated {
                // Stop instead of recording silence.
                try? AVAudioApplication.shared.setInputMuted(false)
                HeadsetStopControl.shared.trigger()
            }
        }
    }

    func deactivate() {
        guard onStop != nil else { return }
        onStop = nil
        if let muteObserver { NotificationCenter.default.removeObserver(muteObserver) }
        muteObserver = nil
        try? AVAudioApplication.shared.setInputMuted(false)
    }

    private func trigger() {
        guard let onStop else { return }
        log.notice("Stopping with the headset mute gesture")
        deactivate()
        onStop()
    }
}
