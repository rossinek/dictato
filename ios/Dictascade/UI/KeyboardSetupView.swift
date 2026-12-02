import SwiftUI
import UIKit

/// Settings → Dictation Keyboard: how to set up the globe-to-dictate keyboard.
struct KeyboardSetupView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var keyboardAdded = false
    @State private var modelShared = false

    var body: some View {
        Form {
            Section {
                status("Keyboard added", isOn: keyboardAdded)
                status("Model ready for the keyboard", isOn: modelShared)
            } footer: {
                if !modelShared {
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
        }
        .navigationTitle("Dictation Keyboard")
        .onAppear(perform: refresh)
        .onChange(of: scenePhase) { _, phase in if phase == .active { refresh() } }
    }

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
