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

    /// Settings → After Recording → Notification Body of "Transcript ready".
    enum NotificationBody: String, CaseIterable, Identifiable {
        /// The recording's ID: the notification passed to Get Recording gets exactly it.
        case recordingID = "uuid"
        case transcript
        /// The transcript text never leaves the app: neither the notification
        /// body nor the Live Activity content state (which goes through the system).
        case `private`

        static let defaultsKey = "notificationBody"
        var id: String { rawValue }

        var title: String {
            switch self {
            case .recordingID: "Recording ID"
            case .transcript: "Transcript"
            case .private: "Private"
            }
        }

        nonisolated static var selected: NotificationBody {
            UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .recordingID
        }
    }

    /// Notification body and Live Activity text when the transcript is private.
    static let hiddenTranscriptBody = "Tap to open Dictascade."

    /// The Live Activity shows the transcript unless Notification Body is Private.
    nonisolated static var transcriptLeavesApp: Bool {
        NotificationBody.selected != .private
    }

    /// The recording of a delivered "Transcript ready" notification whose title or
    /// body appears in `text`: a notification passed whole from a Shortcuts
    /// automation arrives as its title and body (no subtitle), so with Notification
    /// Body Transcript or Private this finds it. A matching body wins over
    /// a matching title alone (titles are usually all the same), then the newest.
    func recordingID(forNotificationText text: String) async -> UUID? {
        let delivered = await center.deliveredNotifications()
        let best = delivered
            .filter { $0.request.identifier.hasPrefix(Self.transcriptIdentifierPrefix) }
            .compactMap { notification -> (score: Int, date: Date, id: UUID)? in
                let content = notification.request.content
                guard let id = UUID(uuidString: String(notification.request.identifier.dropFirst(Self.transcriptIdentifierPrefix.count))) else { return nil }
                let body = content.body.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = content.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let score = (!body.isEmpty && text.contains(body) ? 2 : 0) + (!title.isEmpty && text.contains(title) ? 1 : 0)
                return score > 0 ? (score, notification.date, id) : nil
            }
            .max { ($0.score, $0.date) < ($1.score, $1.date) }
        log.notice("Recording for notification text: \(best?.id.uuidString ?? "none", privacy: .public) among \(delivered.count) delivered")
        return best?.id
    }

    /// Removes a delivered "Transcript ready" notification (Get Recording's Hide Notification).
    func removeTranscriptNotification(for recordingID: UUID) {
        center.removeDeliveredNotifications(withIdentifiers: ["\(Self.transcriptIdentifierPrefix)\(recordingID.uuidString)"])
        log.notice("Transcript notification removed")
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
        switch NotificationBody.selected {
        case .recordingID: content.body = recordingID.uuidString
        case .transcript: content.body = String(text.prefix(300))
        case .private: content.body = Self.hiddenTranscriptBody
        }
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
