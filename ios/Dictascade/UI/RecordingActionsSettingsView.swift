import SwiftUI

/// Settings → After Recording: the notification posted when a recording ends in the
/// background, its buttons and what tapping it does. The same buttons are shown in
/// the app when a recording ends in the foreground.
struct RecordingActionsSettingsView: View {
    @ObservedObject private var store = RecordingActionsStore.shared
    @AppStorage(RecordingSounds.enabledKey) private var playsSounds = true

    private var tapKind: Binding<RecordingAction.Kind> {
        Binding(
            get: { store.tapAction.kind },
            set: { kind in
                store.tapAction = kind == .runShortcut
                    ? RecordingAction(title: "Run Shortcut", kind: .runShortcut, shortcutName: store.tapAction.shortcutName)
                    : .openRecording
            }
        )
    }

    var body: some View {
        Form {
            Section {
                Toggle("Sound on Start and Stop", isOn: $playsSounds)
            } footer: {
                Text("A short tone when a recording starts and stops, also from the lock screen, the Action Button or Siri.")
            }

            Section {
                Toggle("Notify When Recording Ends", isOn: $store.notifyWhenFinished)
            } footer: {
                Text("Posted when a recording ends while Dictascade isn't open (stopped from the lock screen, Siri, Shortcuts or interrupted by a call).")
            }

            Section {
                Picker("Action", selection: tapKind) {
                    Text("Open Recording").tag(RecordingAction.Kind.openRecording)
                    Text("Run Shortcut").tag(RecordingAction.Kind.runShortcut)
                }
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
                        TextField("Button title", text: $action.title)
                            .font(.body.weight(.medium))
                        TextField("Shortcut name", text: $action.shortcutName)
                            .autocorrectionDisabled()
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .onDelete { store.buttons.remove(atOffsets: $0) }
                .onMove { store.buttons.move(fromOffsets: $0, toOffset: $1) }

                if store.buttons.count < RecordingActionsStore.maxButtons {
                    Button {
                        store.buttons.append(RecordingAction(title: "Run Shortcut", kind: .runShortcut))
                    } label: {
                        Label("Add Button", systemImage: "plus")
                    }
                }
            } header: {
                Text("Buttons")
            } footer: {
                Text("Each button runs a shortcut with the recording ID as text input. In the shortcut, use \"Get Recording\" with that ID to get the audio. Notification buttons unlock the device and open Dictascade first.")
            }
        }
        .navigationTitle("After Recording")
        .toolbar { EditButton() }
    }
}
