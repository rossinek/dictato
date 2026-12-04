import AVFAudio
import MediaPlayer
import os
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "VolumeStop")

/// Stops the recording when Volume Down is pressed twice within `doublePressWindow`,
/// also on a locked phone (the app runs in the background while recording).
///
/// While recording, the buttons change the call volume, which never goes below
/// ~0.05: at the minimum a press changes nothing and KVO on
/// `AVAudioSession.outputVolume` sees nothing (tested on iOS 27). So presses come
/// from `AVSystemController`'s private notification (`SystemVolumeDidChange`,
/// `Reason` `ExplicitVolumeChange`), posted for every press, also at a limit (two presses can come 77 ms apart with the same volume, so duplicates are told apart by `SequenceNumber`). It is
/// posted in our process only once an `MPVolumeView` exists (it subscribes for its
/// slider): without one it never came. Each press arrives once per subscribed
/// name (same `SequenceNumber`), and its volume scale differs from `outputVolume`, so the two sources are
/// not mixed: KVO is the fallback only when the private class is missing.
/// After the gesture the volume is put back to what it was before the first press
/// (the `MPVolumeView`'s slider).
@MainActor
final class VolumeButtonStopControl {
    static let shared = VolumeButtonStopControl()

    /// Settings → After Recording → Stop with Volume Down Twice (on by default).
    nonisolated static let enabledKey = "stopWithVolumeDown"
    nonisolated static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    private static let doublePressWindow: TimeInterval = 0.7
    private static let privateNotificationNames = [
        "SystemVolumeDidChange",
        "AVSystemController_SystemVolumeDidChangeNotification",
    ]

    private enum Source: String { case kvo, system }

    private var onStop: (() -> Void)?
    private var source: Source = .kvo
    private var volumeView: MPVolumeView?
    private var volumeObservation: NSKeyValueObservation?
    private var systemObservers: [NSObjectProtocol] = []
    private var lastVolume: Float = 0
    private var lastEventAt: Date = .distantPast
    /// `SequenceNumber` of the last press: each press arrives once per subscribed name.
    private var lastSequenceNumber: Int?
    private var firstDownAt: Date?
    /// `outputVolume` before the first press of a gesture (the slider's scale).
    private var outputVolumeBeforeGesture: Float?
    private var outputVolume: Float = 0

    func activate(onStop: @escaping () -> Void) {
        guard Self.isEnabled, self.onStop == nil else { return }
        self.onStop = onStop
        let session = AVAudioSession.sharedInstance()
        outputVolume = session.outputVolume
        lastVolume = outputVolume
        // Loads AVSystemController and makes it post the volume notifications here.
        volumeView = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
        let subscribed = subscribeToSystemVolumeNotifications()
        source = NSClassFromString("AVSystemController") != nil ? .system : .kvo
        volumeObservation = session.observe(\.outputVolume, options: [.old, .new]) { _, change in
            guard let volume = change.newValue else { return }
            Task { @MainActor in VolumeButtonStopControl.shared.outputVolumeChanged(volume) }
        }
        for name in Self.privateNotificationNames {
            systemObservers.append(NotificationCenter.default.addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { note in
                let info = note.userInfo ?? [:]
                let volume = (info["Volume"] as? NSNumber ?? info["AVSystemController_AudioVolumeNotificationParameter"] as? NSNumber)?.floatValue
                let reason = (info["Reason"] ?? info["AVSystemController_AudioVolumeChangeReasonNotificationParameter"]) as? String
                let sequence = (info["SequenceNumber"] as? NSNumber)?.intValue
                let details = info.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", ")
                MainActor.assumeIsolated {
                    VolumeButtonStopControl.shared.systemVolumeEvent(volume, reason: reason, sequence: sequence, details: details)
                }
            })
        }
        log.notice("Volume Down stop active: volume \(self.outputVolume, format: .fixed(precision: 3)), source \(self.source.rawValue, privacy: .public), subscribed \(subscribed)")
    }

    func deactivate() {
        guard onStop != nil else { return }
        onStop = nil
        volumeObservation?.invalidate()
        volumeObservation = nil
        systemObservers.forEach(NotificationCenter.default.removeObserver)
        systemObservers = []
        firstDownAt = nil
        outputVolumeBeforeGesture = nil
        lastEventAt = .distantPast
        lastSequenceNumber = nil
        volumeView = nil
    }

    private func outputVolumeChanged(_ volume: Float) {
        guard onStop != nil else { return }
        let previous = outputVolume
        outputVolume = volume
        log.notice("Volume kvo: \(volume, format: .fixed(precision: 3)) (was \(previous, format: .fixed(precision: 3)))")
        if source == .system {
            // A change without a system notification: they don't arrive, use KVO from now on.
            let changedAt = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in
                guard onStop != nil, source == .system, lastEventAt < changedAt.addingTimeInterval(-0.25) else { return }
                log.notice("Volume: no system notifications, switching to KVO")
                source = .kvo
                press(isDown: volume < previous, outputVolumeBefore: previous)
            }
            return
        }
        press(isDown: volume < previous, outputVolumeBefore: previous)
    }

    private func systemVolumeEvent(_ volume: Float?, reason: String?, sequence: Int?, details: String) {
        guard onStop != nil else { return }
        let now = Date()
        log.notice("Volume system: \(details, privacy: .public)")
        guard source == .system, reason == "ExplicitVolumeChange", let volume else { return }
        if let sequence {
            if sequence == lastSequenceNumber { return }
            lastSequenceNumber = sequence
        } else if now.timeIntervalSince(lastEventAt) < 0.02, volume == lastVolume {
            return  // no sequence number: same press under the other name
        }
        lastEventAt = now
        let previous = lastVolume
        lastVolume = volume
        // At the bottom of the range a press leaves the volume unchanged.
        let isDown = volume < previous || (volume == previous && volume < 0.5)
        // KVO for this press may not have arrived yet: `outputVolume` is still the value before it.
        press(isDown: isDown, outputVolumeBefore: outputVolume)
    }

    private func press(isDown: Bool, outputVolumeBefore: Float) {
        let now = Date()
        log.notice("Volume press: \(isDown ? "down" : "up", privacy: .public)")
        guard isDown else {
            firstDownAt = nil
            outputVolumeBeforeGesture = nil
            return
        }
        if let first = firstDownAt, now.timeIntervalSince(first) < Self.doublePressWindow {
            trigger()
        } else {
            firstDownAt = now
            outputVolumeBeforeGesture = outputVolumeBefore
        }
    }

    private func trigger() {
        guard let onStop else { return }
        log.notice("Stopping with Volume Down twice")
        // Restore while the recording's session (and its volume category) is still active.
        if let restore = outputVolumeBeforeGesture, let slider = volumeView?.subviews.compactMap({ $0 as? UISlider }).first {
            slider.value = restore
            let view = volumeView
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                _ = view
                log.notice("Volume restore to \(restore, format: .fixed(precision: 3)): now \(AVAudioSession.sharedInstance().outputVolume, format: .fixed(precision: 3))")
            }
        }
        deactivate()
        onStop()
    }

    // MARK: - Private API

    /// `[[AVSystemController sharedAVSystemController] setAttribute:@[names]
    /// forKey:@"AVSystemController_SubscribeToNotificationsAttribute" error:nil]`.
    private func subscribeToSystemVolumeNotifications() -> Bool {
        guard let cls = NSClassFromString("AVSystemController") as? NSObject.Type else { return false }
        let sharedSel = NSSelectorFromString("sharedAVSystemController")
        guard cls.responds(to: sharedSel),
              let controller = cls.perform(sharedSel)?.takeUnretainedValue() as? NSObject else { return false }
        let setSel = NSSelectorFromString("setAttribute:forKey:error:")
        guard controller.responds(to: setSel), let imp = controller.method(for: setSel) else { return false }
        typealias SetAttribute = @convention(c) (NSObject, Selector, AnyObject, NSString, UnsafeMutableRawPointer?) -> Bool
        let setAttribute = unsafeBitCast(imp, to: SetAttribute.self)
        return setAttribute(controller, setSel, Self.privateNotificationNames as NSArray,
                            "AVSystemController_SubscribeToNotificationsAttribute", nil)
    }
}
