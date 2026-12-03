import SwiftUI
import UIKit

/// Settings → Dictation Keyboard: how to set up the globe-to-dictate keyboard.
struct KeyboardSetupView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var keyboardAdded = false
    @State private var modelShared = false
    @AppStorage(KeyboardLink.recordingModeKey, store: AppGroup.defaults)
    private var recordingMode = KeyboardLink.RecordingMode.app.rawValue
    @AppStorage(KeyboardLink.micReadyKey, store: AppGroup.defaults)
    private var micReadySeconds = KeyboardLink.defaultMicReadySeconds
    @AppStorage(KeyboardLink.sequentialModelsKey, store: AppGroup.defaults)
    private var sequentialModels = false

    var body: some View {
        Form {
            Section {
                status("Keyboard added", isOn: keyboardAdded)
                // Only the keyboard's own transcription needs the shared model.
                if recordsInKeyboard { status("Model ready for the keyboard", isOn: modelShared) }
            } footer: {
                if recordsInKeyboard, !modelShared {
                    Text("The keyboard uses the model loaded in Dictascade. Record once to load it.")
                }
            }

            Section {
                step(1, "Open Settings, tap Keyboards, turn on Dictascade and Allow Full Access.")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            } header: {
                Text("Set up")
            } footer: {
                Text("Full Access lets the keyboard use the microphone and the model. Nothing you type or say leaves the iPhone.")
            }

            Section {
                step(2, "In Settings → General → Keyboard → Keyboards, keep only your keyboard and Dictascade.")
            } footer: {
                Text("The globe key switches to the next keyboard in the list, so with two it always switches straight to dictation and back.")
            }

            Section {
                step(3, "Tap the globe to start dictating. Tap anywhere to stop, ✕ to cancel.")
            } header: {
                Text("Use")
            } footer: {
                Text("The text is typed at the cursor and your keyboard comes back. The keyboard uses the model selected in Settings, detects the language and applies your vocabulary.")
            }

            Section {
                Picker("Recording", selection: $recordingMode) {
                    Text("In Dictascade").tag(KeyboardLink.RecordingMode.app.rawValue)
                    Text("In the Keyboard").tag(KeyboardLink.RecordingMode.webView.rawValue)
                }
                .pickerStyle(.segmented)
                if !recordsInKeyboard {
                    Picker("Keep Microphone Ready", selection: $micReadySeconds) {
                        Text("Off").tag(0)
                        Text("5 seconds").tag(5)
                        Text("10 seconds").tag(10)
                        Text("30 seconds").tag(30)
                        Text("1 minute").tag(60)
                        Text("5 minutes").tag(300)
                        Text("15 minutes").tag(900)
                        Text("1 hour").tag(3600)
                    }
                }
            } header: {
                Text("Recording")
            } footer: {
                if !recordsInKeyboard {
                    Text("Dictascade records and transcribes for the keyboard, and every dictation is saved in History. Starting opens Dictascade for a moment and returns to the app you are typing in. After a dictation the microphone stays open for Keep Microphone Ready (orange dot, nothing is recorded), so the next one starts without leaving the app.")
                } else {
                    Text("The keyboard records and transcribes by itself, without opening Dictascade. Nothing is saved in History. Needs more memory than older iPhones give a keyboard.")
                }
            }

            if recordsInKeyboard {
                Section {
                    Toggle("Load Models Only When Needed", isOn: $sequentialModels)
                } footer: {
                    Text("Uses less memory: nothing is loaded while recording, then the transcription model and the vocabulary model are loaded one at a time and released right after. Each transcription takes longer. Turn on if iOS closes the keyboard.")
                }
            }
        }
        .navigationTitle("Dictation Keyboard")
        .onAppear(perform: refresh)
        .onChange(of: scenePhase) { _, phase in if phase == .active { refresh() } }
    }

    private var recordsInKeyboard: Bool { recordingMode == KeyboardLink.RecordingMode.webView.rawValue }

    private func refresh() {
        // The global keyboard list; readable by apps, not documented.
        let keyboards = UserDefaults.standard.stringArray(forKey: "AppleKeyboards") ?? []
        keyboardAdded = keyboards.contains("com.dictascade.app.keyboard")
        modelShared = AppGroup.defaults?.string(forKey: AppGroup.keyboardModelKey) != nil
    }

    private func status(_ title: String, isOn: Bool) -> some View {
        LabeledContent(title) {
            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isOn ? .green : .secondary)
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)")
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
            Text(text)
        }
    }
}
