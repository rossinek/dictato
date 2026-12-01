import SwiftUI

/// Settings → After Recording: automatic transcription, the notification posted
/// when a recording ends in the background, its buttons and what tapping it does.
/// The same buttons are shown in the app when a recording ends in the foreground.
struct RecordingActionsSettingsView: View {
    @ObservedObject private var store = RecordingActionsStore.shared
    @AppStorage(RecordingSounds.enabledKey) private var playsSounds = true
    @AppStorage(AppState.autoTranscribeKey) private var autoTranscribe = true
    @AppStorage(AppState.copyTranscriptKey) private var copyTranscript = false

    var body: some View {
        Form {
            Section {
                Toggle("Sound on Start and Stop", isOn: $playsSounds)
            } footer: {
                Text("A short tone when a recording starts and stops, also from the lock screen, the Action Button or Siri.")
            }

            Section {
                Toggle("Transcribe Automatically", isOn: $autoTranscribe)
                Toggle("Copy Transcript", isOn: $copyTranscript)
                    .disabled(!autoTranscribe)
            } footer: {
                Text("Every finished recording is transcribed right away, also when it was stopped from the lock screen. The audio is saved first: if iOS stops the app before the transcript is ready, the recording waits in History with a Transcribe button. Copy Transcript puts the text on the clipboard when it is ready.")
            }

            Section {
                Toggle("Notify When Recording Ends", isOn: $store.notifyWhenFinished)
            } footer: {
                Text("Posted when a recording ends while Dictascade isn't open (stopped from the lock screen, Siri, Shortcuts or interrupted by a call), and updated with the transcript.")
            }

            Section {
                ActionKindPicker(action: $store.tapAction)
                if store.tapAction.kind == .runShortcut {
                    TextField("Shortcut name", text: $store.tapAction.shortcutName)
                        .autocorrectionDisabled()
                }
            } header: {
                Text("Tapping the Notification")
            }

            Section {
                ForEach($store.buttons) { $action in
                    VStack(alignment: .leading, spacing: 6) {
                        ActionKindPicker(action: $action)
                        TextField("Button title", text: $action.title)
                            .foregroundStyle(.secondary)
                        if action.kind == .runShortcut {
                            TextField("Shortcut name", text: $action.shortcutName)
                                .autocorrectionDisabled()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .onDelete { store.buttons.remove(atOffsets: $0) }
                .onMove { store.buttons.move(fromOffsets: $0, toOffset: $1) }

                if store.buttons.count < RecordingActionsStore.maxButtons {
                    Menu {
                        ForEach(RecordingAction.Kind.allCases) { kind in
                            Button(kind.defaultTitle, systemImage: kind.systemImage) {
                                store.buttons.append(RecordingAction(kind: kind))
                            }
                        }
                    } label: {
                        Label("Add Button", systemImage: "plus")
                    }
                }
            } header: {
                Text("Buttons")
            } footer: {
                Text("Run Shortcut passes the recording ID as text input; in the shortcut, use \"Get Recording\" with that ID to get the audio. Notification buttons unlock the device first; Copy Transcript and Delete Recording then run without opening Dictascade.")
            }
        }
        .navigationTitle("After Recording")
        .toolbar { EditButton() }
    }
}

/// Picks an action's kind; the title follows unless it was edited.
private struct ActionKindPicker: View {
    @Binding var action: RecordingAction

    var body: some View {
        Picker("Action", selection: Binding(
            get: { action.kind },
            set: { kind in
                if action.title == action.kind.defaultTitle || action.title.isEmpty {
                    action.title = kind.defaultTitle
                }
                action.kind = kind
            }
        )) {
            ForEach(RecordingAction.Kind.allCases) { kind in
                Label(kind.defaultTitle, systemImage: kind.systemImage).tag(kind)
            }
        }
    }
}
