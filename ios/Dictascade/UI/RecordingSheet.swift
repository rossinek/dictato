import SwiftUI

/// Details of one recording: rename, mode, transcribe, resume, share, configured actions.
/// Shown after an in-app stop that didn't transcribe, from a notification and from History.
struct RecordingSheet: View {
    let recordingID: UUID
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var showShareSheet = false
    @State private var errorMessage: String?
    @State private var copied = false

    private var recording: Recording? { appState.recording(id: recordingID) }

    var body: some View {
        NavigationStack {
            Group {
                if let recording {
                    content(recording)
                } else {
                    Text("This recording was deleted")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Recording")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { name = recording?.name ?? "" }
        .alert("Recording", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func content(_ recording: Recording) -> some View {
        let transcription = appState.transcription(for: recording)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                TextField("Name", text: $name)
                    .font(.title3.weight(.semibold))
                    .submitLabel(.done)
                    .onSubmit { appState.renameRecording(id: recordingID, to: name) }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular, in: .rect(cornerRadius: 14))

                HStack(spacing: 8) {
                    Text(recording.date.formatted(date: .abbreviated, time: .shortened))
                    Text("·")
                    RecordingDurationText(recording: recording, appState: appState)
                    RecordingStatusBadge(status: recording.status)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)

                if recording.isActive {
                    activeControls(recording)
                } else {
                    controls(recording, transcription: transcription)
                }

                if let transcription {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(transcription.postProcessedText ?? transcription.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            UIPasteboard.general.string = transcription.postProcessedText ?? transcription.text
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        } label: {
                            Label(copied ? "Copied!" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .font(.subheadline.weight(.medium))
                        }
                    }
                    .padding(16)
                    .glassEffect(.clear, in: .rect(cornerRadius: 16))
                }

                if !recording.isActive {
                    RecordingActionButtons(recordingID: recordingID)
                }

                if !recording.isActive && transcription == nil {
                    Button(role: .destructive) {
                        appState.deleteRecording(id: recordingID)
                        dismiss()
                    } label: {
                        Label("Delete Recording", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .glassEffect(.regular.interactive())
                }
            }
            .padding()
        }
        .onDisappear { appState.renameRecording(id: recordingID, to: name) }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(activityItems: [appState.fileURL(for: recording)])
        }
    }

    private func activeControls(_ recording: Recording) -> some View {
        HStack(spacing: 12) {
            Button {
                appState.togglePause()
            } label: {
                Label(recording.status == .paused ? "Resume" : "Pause", systemImage: recording.status == .paused ? "play.fill" : "pause.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .glassEffect(.regular.interactive())

            Button {
                Task { await appState.stopRecording(trigger: .inApp) }
            } label: {
                Label("Stop", systemImage: "stop.fill")
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .glassEffect(.regular.tint(.red.opacity(0.15)).interactive())
        }
    }

    private func controls(_ recording: Recording, transcription: Transcription?) -> some View {
        let isTranscribingThis = appState.transcribingRecordingID == recordingID
        return VStack(spacing: 12) {
            HStack(spacing: 12) {
                Menu {
                    ForEach(appState.modes) { mode in
                        Button {
                            if transcription != nil {
                                transcribe(mode: mode)
                            } else {
                                appState.setMode(mode, forRecording: recordingID)
                            }
                        } label: {
                            if mode.id == recording.modeID {
                                Label(mode.name, systemImage: "checkmark")
                            } else {
                                Text(mode.name)
                            }
                        }
                    }
                } label: {
                    Label(recording.modeName ?? "Mode", systemImage: "chevron.up.chevron.down")
                        .font(.subheadline)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
                .glassEffect(.regular.interactive())
                .disabled(isTranscribingThis)

                Spacer()

                Button {
                    showShareSheet = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 40, height: 40)
                }
                .glassEffect(.regular.interactive(), in: .circle)
            }

            if transcription == nil {
                Button {
                    transcribe(mode: nil)
                } label: {
                    HStack {
                        if isTranscribingThis {
                            ProgressView()
                        } else {
                            Image(systemName: "text.bubble")
                        }
                        Text(appState.isModelLoaded ? "Transcribe" : "Transcribe (model loading…)")
                    }
                    .font(.body.weight(.medium))
                    .foregroundStyle(.blue)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                }
                .glassEffect(.regular.tint(.blue.opacity(0.15)).interactive())
                .disabled(!appState.isModelLoaded || appState.transcribingRecordingID != nil)
            }

            if recording.status == .interrupted && transcription == nil {
                Button {
                    Task {
                        do {
                            try await appState.resumeRecording(id: recordingID)
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                } label: {
                    Label("Continue Recording", systemImage: "record.circle")
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .glassEffect(.regular.interactive())
                .disabled(appState.activeRecordingID != nil)
            }
        }
    }

    private func transcribe(mode: TranscriptionMode?) {
        Task {
            do {
                try await appState.transcribeRecording(id: recordingID, mode: mode)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Buttons for the actions configured in Settings → After Recording.
struct RecordingActionButtons: View {
    let recordingID: UUID
    @ObservedObject private var store = RecordingActionsStore.shared

    var body: some View {
        let actions = store.buttons.filter { $0.kind != .runShortcut || !$0.shortcutName.isEmpty }
        if !actions.isEmpty {
            VStack(spacing: 8) {
                ForEach(actions) { action in
                    Button {
                        store.perform(action, recordingID: recordingID)
                    } label: {
                        Label(action.title, systemImage: action.kind == .runShortcut ? "square.2.layers.3d" : "arrow.up.right")
                            .font(.body.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .glassEffect(.regular.interactive())
                }
            }
        }
    }
}

/// Duration that keeps counting while the recording is in progress.
struct RecordingDurationText: View {
    let recording: Recording
    @ObservedObject var appState: AppState

    var body: some View {
        if recording.status == .recording {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(format(appState.recorder.duration))
            }
        } else {
            Text(format(recording.duration))
        }
    }

    private func format(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

struct RecordingStatusBadge: View {
    let status: Recording.Status

    var body: some View {
        switch status {
        case .recording:
            badge("Recording", color: .red)
        case .paused:
            badge("Paused", color: .yellow)
        case .interrupted:
            badge("Interrupted", color: .orange)
        case .finished:
            EmptyView()
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
    }
}
