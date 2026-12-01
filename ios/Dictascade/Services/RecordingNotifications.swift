import Foundation
import os
import UserNotifications

private let log = Logger(subsystem: "com.dictascade.app", category: "Notifications")

/// Local notification posted when a recording ends while the app isn't in the
/// foreground, with the action buttons configured in Settings. The recording ID
/// is in `userInfo["recordingID"]`.
@MainActor
final class RecordingNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = RecordingNotifications()
    static let categoryID = "recording.ended"
    nonisolated static let recordingIDKey = "recordingID"

    private var center: UNUserNotificationCenter { .current() }

    /// Call from `application(_:didFinishLaunchingWithOptions:)` so taps that
    /// launch the app are delivered.
    func configure() {
        center.delegate = self
        registerCategories()
    }

    func requestAuthorization() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            log.info("Notifications authorized: \(granted)")
        } catch {
            log.error("Notification authorization failed: \(error.localizedDescription)")
        }
    }

    /// Re-registered whenever the configured actions change.
    func registerCategories() {
        // Run Shortcut needs the app in the foreground to open the shortcuts:// URL,
        // so every button unlocks the device and opens the app.
        let actions = RecordingActionsStore.shared.buttons
            .prefix(RecordingActionsStore.maxButtons)
            .filter { $0.kind != .runShortcut || !$0.shortcutName.isEmpty }
            .map { UNNotificationAction(identifier: $0.id.uuidString, title: $0.title, options: [.foreground]) }
        let category = UNNotificationCategory(identifier: Self.categoryID, actions: Array(actions), intentIdentifiers: [], options: [])
        center.setNotificationCategories([category])
    }

    func postEnded(_ recording: Recording) async {
        guard RecordingActionsStore.shared.notifyWhenFinished else { return }
        let content = UNMutableNotificationContent()
        content.title = recording.status == .interrupted ? "Recording interrupted" : "Recording saved"
        let duration = Duration.seconds(recording.duration).formatted(.time(pattern: recording.duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
        content.body = recording.status == .interrupted
            ? "\(recording.name) · \(duration) kept. Open Dictascade to continue."
            : "\(recording.name) · \(duration)"
        content.categoryIdentifier = Self.categoryID
        content.userInfo = [Self.recordingIDKey: recording.id.uuidString]
        content.sound = .default
        let request = UNNotificationRequest(identifier: recording.id.uuidString, content: content, trigger: nil)
        do {
            try await center.add(request)
        } catch {
            log.error("Failed to post notification: \(error.localizedDescription)")
        }
    }

    /// A start from the lock screen control was refused (the process was already
    /// alive in the background); it exits right after, so the next press works.
    func postStartFailed() async {
        let content = UNMutableNotificationContent()
        content.title = "Recording didn't start"
        content.body = "Press the control again."
        content.sound = .default
        let request = UNNotificationRequest(identifier: "startFailed", content: content, trigger: nil)
        try? await center.add(request)
    }

    // MARK: - UNUserNotificationCenterDelegate

    // Completion-handler variants on purpose: with the async ones the system's
    // completion runs off the main thread and UIKit aborts
    // (-[UIApplication _performBlockAfterCATransactionCommitSynchronizes:]).

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        DispatchQueue.main.async { completionHandler([.banner, .list, .sound]) }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let recordingID = (userInfo[Self.recordingIDKey] as? String).flatMap(UUID.init(uuidString:))
        let actionID = response.actionIdentifier
        DispatchQueue.main.async {
            defer { completionHandler() }
            guard let recordingID else { return }
            MainActor.assumeIsolated {
                let store = RecordingActionsStore.shared
                switch actionID {
                case UNNotificationDefaultActionIdentifier:
                    store.perform(store.tapAction, recordingID: recordingID)
                case UNNotificationDismissActionIdentifier:
                    break
                default:
                    if let action = store.action(id: actionID) {
                        store.perform(action, recordingID: recordingID)
                    } else {
                        AppState.shared.presentedRecordingID = recordingID
                    }
                }
            }
        }
    }
}
