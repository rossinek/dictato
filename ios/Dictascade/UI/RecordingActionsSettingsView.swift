import SwiftUI

/// Settings → After Recording. Every finished recording is transcribed right away.
struct RecordingActionsSettingsView: View {
    @AppStorage(RecordingSounds.enabledKey) private var playsSounds = true
    @AppStorage(AppState.copyTranscriptKey) private var copyTranscript = true
    @AppStorage(AppState.keepTranscriptKey) private var keepTranscript = true
    @AppStorage(HeadsetStopControl.enabledKey) private var stopWithAirPods = true
    @AppStorage(VolumeButtonStopControl.enabledKey) private var stopWithVolumeDown = true
    @AppStorage(RecordingNotifications.TranscriptNotification.defaultsKey)
    private var transcriptNotification = RecordingNotifications.TranscriptNotification.afterHeadsetStop
    @AppStorage(RecordingNotifications.hideTranscriptInForegroundKey) private var hideInForeground = true
    @State private var notificationBody = RecordingNotifications.NotificationBody.selected

    var body: some View {
        Form {
            Section {
                Toggle("Sound on Start and Stop", isOn: $playsSounds)
            } footer: {
                Text("A short tone when a recording starts and stops, also from the lock screen, the Action Button or Siri.")
            }

            Section {
                Toggle("Stop with AirPods", isOn: $stopWithAirPods)
            } footer: {
                Text("Press the stem of AirPods (or Beats with the mute gesture) to stop a recording, also when Dictascade isn't open. Records with voice processing (noise and echo suppression), which iOS requires for the gesture; turn off to record the raw microphone. Applies from the next recording.")
            }

            Section {
                Toggle("Stop with Volume Down Twice", isOn: $stopWithVolumeDown)
            } footer: {
                Text("Press the volume down button twice quickly to stop a recording, also on a locked phone. The volume goes back to where it was. Applies from the next recording.")
            }

            Section {
                Toggle("Copy Transcript", isOn: $copyTranscript)
            } footer: {
                Text("Puts the transcript on the clipboard when you stop a recording in the Live Activity or in Dictascade, and when you tap a transcript on the lock screen. Both open Dictascade: iOS doesn't let apps in the background change the clipboard. To copy without leaving the app you are in, run a shortcut with Stop Recording and Copy to Clipboard from the Action Button, Back Tap or Control Center.")
            }

            Section {
                Toggle("Show Transcript on Lock Screen", isOn: $keepTranscript)
            } footer: {
                Text("After a recording stopped outside Dictascade (Control Center, Siri, Shortcuts), its Live Activity stays on the lock screen with the beginning of the transcript (unless Notification Body is Private) for an hour. Tap it to copy. When off, it goes away once the transcript is ready.")
            }

            Section {
                Picker("Transcript Notification", selection: $transcriptNotification) {
                    ForEach(RecordingNotifications.TranscriptNotification.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .onChange(of: transcriptNotification) { _, value in
                    if value != .off { Task { await RecordingNotifications.shared.requestAuthorization() } }
                }
                if transcriptNotification != .off {
                    Toggle("Hide While Dictascade Is Open", isOn: $hideInForeground)
                }
            } footer: {
                Text("Posts a \"\(RecordingNotifications.transcriptReadyTitle)\" notification when a transcript is ready: only for recordings stopped with AirPods, or after every transcription. To run a shortcut afterwards, also on a locked iPhone: in Shortcuts, create an automation When a Notification Is Received from Dictascade with this title, and use Get Recording in it for the transcript. Hide While Dictascade Is Open skips the banner when you are in the app.")
            }

            Section {
                Picker("Notification Body", selection: $notificationBody) {
                    ForEach(RecordingNotifications.NotificationBody.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .onChange(of: notificationBody) { _, value in
                    UserDefaults.standard.set(value.rawValue, forKey: RecordingNotifications.NotificationBody.defaultsKey)
                }
            } footer: {
                Text("What the \"\(RecordingNotifications.transcriptReadyTitle)\" notification says under the recording's name. Recording ID: in an automation When a Notification Is Received, pass the Notification to Get Recording to get exactly the recording that posted it. Transcript: the beginning of the transcript. Private: the transcript never leaves Dictascade, neither in the notification nor in the Live Activity on the lock screen; the title stays the same, so automations still run, and Get Recording still returns it.")
            }
        }
        .navigationTitle("After Recording")
    }
}
