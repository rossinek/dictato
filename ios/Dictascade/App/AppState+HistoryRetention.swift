import ActivityKit
import Foundation
import os
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "AppState")

/// Settings → History → Delete History After: transcriptions and untranscribed
/// recordings older than the chosen period are deleted with their audio.
///
/// The clock starts when a transcript enters History (`Transcription.addedAt`) or,
/// for a recording without one (failed or not yet transcribed), when it stopped
/// (`Recording.stoppedAt`). Applied at launch, after every change to the history or
/// the recordings, when the setting changes, when the app becomes active, and by a
/// timer set for the next entry to expire (it runs only while the process does: the
/// app exits when idle in the background, so in the background entries are deleted
/// at the next launch, which an intent also causes).
extension AppState {
    private struct RetentionPlan {
        var transcriptionIDs: Set<UUID>
        var recordingIDs: Set<UUID>
        var nextExpiry: Date?
    }

    /// Recordings that must not disappear now: being recorded, transcribed or shown.
    private var recordingsInUse: Set<UUID> {
        var ids = Set(autoTranscriptions.keys)
        for id in [activeRecordingID, transcribingRecordingID, presentedRecordingID] {
            if let id { ids.insert(id) }
        }
        for recording in recordings where recording.isActive { ids.insert(recording.id) }
        return ids
    }

    private func retentionPlan(_ retention: HistoryRetention, protecting inUse: Set<UUID>) -> RetentionPlan {
        let transcriptionIDs = Set(transcriptionHistory.map(\.id))
        var items: [HistoryRetention.Item<UUID>] = []
        var heldItems: [HistoryRetention.Item<UUID>] = []
        for t in transcriptionHistory {
            let item = HistoryRetention.Item(id: t.id, since: t.retentionStart)
            if t.id == reTranscribingID || t.recordingID.map(inUse.contains) == true {
                heldItems.append(item)
            } else {
                items.append(item)
            }
        }
        // Recordings without a transcription in History (a transcribed one goes with it).
        for r in recordings where !r.isActive {
            if let transcriptionID = r.transcriptionID, transcriptionIDs.contains(transcriptionID) { continue }
            let item = HistoryRetention.Item(id: r.id, since: r.retentionStart)
            if inUse.contains(r.id) { heldItems.append(item) } else { items.append(item) }
        }
        let now = Date.now
        let plan = retention.plan(items, now: now)
        let expired = Set(plan.expired)
        // An expired entry still in use is checked again in a minute (the sheet
        // showing it may have closed without changing anything).
        let held = retention.plan(heldItems, now: now)
        let heldExpiry = held.expired.isEmpty ? held.nextExpiry : now.addingTimeInterval(60)
        return RetentionPlan(
            transcriptionIDs: transcriptionIDs.intersection(expired),
            recordingIDs: Set(recordings.map(\.id)).intersection(expired),
            nextExpiry: [plan.nextExpiry, heldExpiry].compactMap { $0 }.min()
        )
    }

    /// Deletes what expired and waits for the next entry to expire.
    func applyHistoryRetention() {
        let retention = HistoryRetention.current
        let plan = retentionPlan(retention, protecting: recordingsInUse)

        if !plan.transcriptionIDs.isEmpty || !plan.recordingIDs.isEmpty {
            var deletedRecordings = plan.recordingIDs
            for t in transcriptionHistory where plan.transcriptionIDs.contains(t.id) {
                if let fileName = t.audioFileName {
                    try? FileManager.default.removeItem(at: recordingsDirectoryURL.appendingPathComponent(fileName))
                }
                if let recordingID = t.recordingID { deletedRecordings.insert(recordingID) }
            }
            for r in recordings where deletedRecordings.contains(r.id) {
                try? FileManager.default.removeItem(at: fileURL(for: r))
            }
            transcriptionHistory.removeAll { plan.transcriptionIDs.contains($0.id) }
            recordings.removeAll { deletedRecordings.contains($0.id) }
            writeHistory()
            writeRecordings()
            // Their transcript on the lock screen goes too.
            for activity in Activity<RecordingAttributes>.activities
            where UUID(uuidString: activity.attributes.recordingID).map(deletedRecordings.contains) ?? false {
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
            }
            log.notice("History retention (\(retention.rawValue, privacy: .public)): deleted \(plan.transcriptionIDs.count) transcriptions, \(plan.recordingIDs.count) untranscribed recordings")
        }

        historyRetentionTask?.cancel()
        historyRetentionTask = nil
        guard let next = plan.nextExpiry else { return }
        historyRetentionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0) + 0.5), tolerance: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.applyHistoryRetention()
        }
    }

    /// Number of History entries a change to `retention` would delete right away.
    func historyEntriesExpiring(with retention: HistoryRetention) -> Int {
        let plan = retentionPlan(retention, protecting: recordingsInUse)
        return plan.transcriptionIDs.count + plan.recordingIDs.count
    }

    /// The timer doesn't run while the app is suspended.
    func observeActivationForHistoryRetention() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in AppState.shared.applyHistoryRetention() }
        }
    }
}
