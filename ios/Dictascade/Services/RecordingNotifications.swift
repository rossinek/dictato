import Foundation
import os
import UIKit
import UserNotifications

private let log = Logger(subsystem: "com.dictascade.app", category: "Notifications")

/// A start from the lock screen control that iOS refused, and (optional) a
/// transcript that is ready — for a Shortcuts automation "When a notification
/// is received" from Dictascade, which runs a shortcut on a locked phone.
@MainActor
final class RecordingNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = RecordingNotifications()

    private var center: UNUserNotificationCenter { .current() }

    /// Call from `application(_:didFinishLaunchingWithOptions:)`.
    func configure() {
        center.delegate = self
    }

    func requestAuthorization() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            log.info("Notifications authorized: \(granted)")
        } catch {
            log.error("Notification authorization failed: \(error.localizedDescription)")
        }
    }

    /// A start from the lock screen control was refused (the process was already
    /// alive in the background); it exits right after, so the next press works.
    func postStartFailed() async {
        let content = UNMutableNotificationContent()
        content.title = "Recording didn't start"
        content.body = "Press the control again."
        content.sound = .default
        // One at a time: a new one replaces the previous one.
        let request = UNNotificationRequest(identifier: "recording", content: content, trigger: nil)
        do {
            try await center.add(request)
        } catch {
            log.error("Failed to post notification: \(error.localizedDescription)")
        }
    }

    /// Settings → After Recording → Transcript Notification.
    enum TranscriptNotification: String, CaseIterable, Identifiable {
        case off
        /// Only when the AirPods mute gesture stopped the recording.
        case afterHeadsetStop
        case always

        static let defaultsKey = "transcriptNotification"
        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: "Off"
            case .afterHeadsetStop: "After AirPods Stop"
            case .always: "Always"
            }
        }

        nonisolated static var selected: TranscriptNotification {
            UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .afterHeadsetStop
        }
    }

    static let transcriptReadyTitle = "Transcript ready"

    /// Settings → After Recording → Hide While Dictascade Is Open: the banner is
    /// not shown when the transcript is ready in the foreground.
    static let hideTranscriptInForegroundKey = "hideTranscriptNotificationInForeground"
    static let transcriptIdentifierPrefix = "transcript-"

    nonisolated static var hideTranscriptInForeground: Bool {
        UserDefaults.standard.object(forKey: hideTranscriptInForegroundKey) as? Bool ?? true
    }

    /// Settings → After Recording → Show Transcript in Notifications: when off,
    /// the transcript text never leaves the app — the notification body and the
    /// Live Activity content state (which goes through the system) carry none.
    static let showTranscriptInNotificationsKey = "showTranscriptInNotifications"
    /// Notification body and Live Activity text when the transcript is hidden.
    static let hiddenTranscriptBody = "Tap to open Dictascade."

    nonisolated static var showTranscriptInNotifications: Bool {
        UserDefaults.standard.object(forKey: showTranscriptInNotificationsKey) as? Bool ?? true
    }

    /// Posted after a transcription (every one, or only after an AirPods stop),
    /// in the foreground too, so an automation filtered on the title fires. The
    /// recording's own choice and title (Start Recording's parameters) win over
    /// Settings. The title stays the same when the transcript is hidden;
    /// `userInfo` holds only the recording ID.
    func postTranscriptReady(for recording: Recording, text: String, stoppedWithHeadset: Bool) async {
        if let posts = recording.postsNotification {
            guard posts else { return }
        } else {
            switch TranscriptNotification.selected {
            case .off: return
            case .afterHeadsetStop: guard stoppedWithHeadset else { return }
            case .always: break
            }
        }
        let recordingID = recording.id
        let content = UNMutableNotificationContent()
        content.title = recording.notificationTitle ?? Self.transcriptReadyTitle
        content.subtitle = recording.name
        content.body = Self.showTranscriptInNotifications ? String(text.prefix(300)) : Self.hiddenTranscriptBody
        content.threadIdentifier = "transcripts"
        content.userInfo = ["recordingID": recordingID.uuidString]
        let request = UNNotificationRequest(identifier: "\(Self.transcriptIdentifierPrefix)\(recordingID.uuidString)", content: content, trigger: nil)
        do {
            try await center.add(request)
            log.notice("Transcript ready notification posted (app state \(UIApplication.shared.applicationState.rawValue))")
        } catch {
            log.error("Failed to post the transcript notification: \(error.localizedDescription)")
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    // Completion-handler variant on purpose: with the async one the system's
    // completion runs off the main thread and UIKit aborts
    // (-[UIApplication _performBlockAfterCATransactionCommitSynchronizes:]).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Called only while the app is in the foreground.
        let hidden = notification.request.identifier.hasPrefix(Self.transcriptIdentifierPrefix)
            && Self.hideTranscriptInForeground
        DispatchQueue.main.async { completionHandler(hidden ? [] : [.banner, .list, .sound]) }
    }
}
