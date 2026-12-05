import SwiftUI
import KeyboardShortcuts
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject private var appState = AppState.shared
    @ObservedObject private var modelManager = AppState.shared.modelManager
    @AppStorage("openai_api_key") private var openAIKey = ""
    @AppStorage("groq_api_key") private var groqKey = ""
    @AppStorage("iCloudModeSync") private var iCloudModeSync = true
    @AppStorage("vocabulary") private var vocabulary = ""
    @AppStorage("autoPaste") private var autoPaste = true
    @AppStorage("restoreClipboard") private var restoreClipboard = true
    @AppStorage(MediaPlaybackController.enabledKey) private var pauseMedia = false
    @AppStorage(MediaPlaybackController.bluetoothOnlyKey) private var pauseMediaOnlyForBluetooth = true
    @State private var pendingConflictItem: PendingConflict?
    @State private var applicationPasteExceptions = ApplicationPasteExceptionStore.load()

    fileprivate static let languages: [(String?, String)] =
        [(nil, "Auto-detect")] + TranscriptionLanguage.all.map { ($0.code, $0.name) }

    var body: some View {
        Form {
            // Transcription Models
            Section("Transcription Models") {
                ForEach(TranscriptionEngine.allCases) { engine in
                    ModelRow(engine: engine, modelManager: modelManager)
                }
                CompiledModelCacheToggle()
            }

            Section("Recording Overlay") {
                OverlayStylePicker()
            }

            MicrophoneSettingsSection()

            Section("Media") {
                Toggle(isOn: $pauseMedia) {
                    Text("Pause media while recording")
                    Text("Pauses music or video when recording starts and resumes it afterwards. Bluetooth headsets switch to call quality while their microphone is in use.")
                }
                if pauseMedia {
                    Toggle("Only when recording from a Bluetooth microphone", isOn: $pauseMediaOnlyForBluetooth)
                }
            }

            // Keyboard Shortcuts
            Section("Keyboard Shortcuts") {
              KeyboardShortcuts.Recorder("Toggle Recording", name: .toggleRecording)
              KeyboardShortcuts.Recorder("Use Last Transcription", name: .pasteLastTranscription)
              if autoPaste && !PermissionsService.hasAccessibilityAccess {
                  Text("Without Accessibility, this shortcut will only copy to clipboard")
                      .font(.caption)
                      .foregroundStyle(.secondary)
              }
            }

            // iCloud
            Section("iCloud") {
                Toggle("Sync settings across devices", isOn: $iCloudModeSync)
                    .onChange(of: iCloudModeSync) { _, enabled in
                        if enabled {
                            let sync = ModeSync.shared
                            if let remote = sync.fetchRemote(), remote.deviceID != sync.deviceID {
                                let conflict = sync.analyzeConflict(local: appState.modes, remote: remote.modes)
                                if conflict.hasConflict {
                                    iCloudModeSync = false
                                    pendingConflictItem = PendingConflict(conflict: conflict, remoteModes: remote.modes)
                                    return
                                }
                            } else {
                                sync.pushModes(appState.modes)
                            }
                            let localVocab = UserDefaults.standard.string(forKey: "vocabulary") ?? ""
                            if !localVocab.isEmpty {
                                sync.pushVocabulary(localVocab)
                            }
                            sync.start()
                        } else {
                            ModeSync.shared.stop()
                        }
                    }
            }

            // Vocabulary
            Section("Vocabulary") {
                VStack(alignment: .leading, spacing: 6) {
                    TextEditor(text: $vocabulary)
                        .font(.callout.monospaced())
                        .frame(minHeight: 60, maxHeight: 120)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(alignment: .topLeading) {
                            if vocabulary.isEmpty {
                                Text("One word per line...")
                                    .foregroundStyle(.tertiary)
                                    .font(.callout.monospaced())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .allowsHitTesting(false)
                            }
                        }
                        .onChange(of: vocabulary) {
                            appState.modelManager.configureVocabulary(vocabulary)
                            ModeSync.shared.pushVocabulary(vocabulary)
                        }
                    Text("Words to boost during Parakeet transcription. Use word: alias1, alias2 for alternative spellings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // Clipboard
            Section("Clipboard") {
                let hasAccessibility = PermissionsService.hasAccessibilityAccess
                Toggle("Auto-paste", isOn: hasAccessibility ? $autoPaste : .constant(false))
                    .disabled(!hasAccessibility)
                if !hasAccessibility {
                    HStack {
                        Text("Requires Accessibility permission")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.regular)
                    }
                }
                if hasAccessibility && autoPaste {
                    Toggle("Restore clipboard after paste", isOn: $restoreClipboard)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Application-specific insertion")
                                    .font(.callout.weight(.medium))
                                Text("Choose how text is inserted, or use a different paste shortcut, for a selected application. Automatic types into browsers built on Chromium 155–156, which drop automatic pastes.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button {
                                addApplicationPasteException()
                            } label: {
                                Label("Add Application Exception", systemImage: "plus")
                            }
                            .controlSize(.small)
                        }

                        ForEach(applicationPasteExceptions) { exception in
                            ApplicationPasteExceptionRow(
                                exception: exception,
                                onMethodChange: { method in
                                    updateInsertionMethod(method, for: exception)
                                },
                                onDelete: {
                                    removeApplicationPasteException(exception)
                                }
                            )
                        }
                    }
                }
            }

            Section("History") {
                HistoryRetentionPicker(appState: appState)
            }

            // API Keys
            Section("API Keys") {
                SecureField("OpenAI", text: $openAIKey)
                SecureField("Groq", text: $groqKey)
            }

            // Modes
            Section("Modes") {
                ForEach(appState.modes) { mode in
                    let modeID = mode.id
                    ModeRow(
                        mode: Binding(
                            get: { appState.modes.first(where: { $0.id == modeID }) ?? mode },
                            set: {
                                if let idx = appState.modes.firstIndex(where: { $0.id == modeID }) {
                                    appState.modes[idx] = $0
                                    appState.saveModes()
                                }
                            }
                        ),
                        modelManager: modelManager,
                        canDelete: appState.modes.count > 1,
                        onDelete: {
                            if let idx = appState.modes.firstIndex(where: { $0.id == modeID }) {
                                withAnimation(.spring(duration: 0.3)) {
                                    appState.modes.remove(at: idx)
                                    if appState.selectedModeIndex >= appState.modes.count {
                                        appState.selectedModeIndex = 0
                                    }
                                    appState.saveModes()
                                }
                            }
                        }
                    )
                }

                Button {
                    withAnimation(.spring(duration: 0.3)) {
                        let mode = TranscriptionMode(
                            id: UUID(),
                            name: "Mode \(appState.modes.count + 1)",
                            language: nil,
                            prompt: ""
                        )
                        appState.modes.append(mode)
                        appState.saveModes()
                    }
                } label: {
                    Label("Add Mode", systemImage: "plus")
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $pendingConflictItem) { item in
            SyncConflictSheet(conflict: item.conflict, remoteModes: item.remoteModes) { resolution in
                let sync = ModeSync.shared
                switch resolution {
                case .useICloud:
                    appState.modes = sync.applyEngineMap(item.remoteModes)
                    appState.saveModes()
                case .keepLocal:
                    sync.pushModes(appState.modes)
                case .mergeBoth:
                    appState.modes = sync.mergeModes(local: appState.modes, remote: item.remoteModes)
                    appState.saveModes()
                    sync.pushModes(appState.modes)
                }
                iCloudModeSync = true
                sync.start()
                pendingConflictItem = nil
            }
        }
    }

    private func addApplicationPasteException() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Application"
        panel.prompt = "Add Application"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false

        guard panel.runModal() == .OK,
              let applicationURL = panel.url,
              let bundle = Bundle(url: applicationURL),
              let bundleIdentifier = bundle.bundleIdentifier else {
            return
        }

        let applicationName =
            bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? applicationURL.deletingPathExtension().lastPathComponent

        var exception = ApplicationPasteException(
            bundleIdentifier: bundleIdentifier,
            applicationName: applicationName,
            applicationPath: applicationURL.path
        )

        if let index = applicationPasteExceptions.firstIndex(where: {
            $0.bundleIdentifier == bundleIdentifier
        }) {
            exception.insertionMethod = applicationPasteExceptions[index].insertionMethod
            applicationPasteExceptions[index] = exception
        } else {
            applicationPasteExceptions.append(exception)
            applicationPasteExceptions.sort {
                $0.applicationName.localizedCaseInsensitiveCompare($1.applicationName) == .orderedAscending
            }
        }

        ApplicationPasteExceptionStore.save(applicationPasteExceptions)
    }

    private func updateInsertionMethod(
        _ method: TextInsertionMethod,
        for exception: ApplicationPasteException
    ) {
        guard let index = applicationPasteExceptions.firstIndex(where: {
            $0.bundleIdentifier == exception.bundleIdentifier
        }) else { return }
        applicationPasteExceptions[index].insertionMethod = method
        ApplicationPasteExceptionStore.save(applicationPasteExceptions)
    }

    private func removeApplicationPasteException(_ exception: ApplicationPasteException) {
        KeyboardShortcuts.setShortcut(nil, for: exception.shortcutName)
        applicationPasteExceptions.removeAll { $0.bundleIdentifier == exception.bundleIdentifier }
        ApplicationPasteExceptionStore.save(applicationPasteExceptions)
    }
}

// MARK: - Application Paste Exceptions

private struct ApplicationPasteExceptionRow: View {
    let exception: ApplicationPasteException
    let onMethodChange: (TextInsertionMethod) -> Void
    let onDelete: () -> Void

    private var applicationURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: exception.bundleIdentifier)
            ?? URL(fileURLWithPath: exception.applicationPath)
    }

    private var applicationIcon: NSImage {
        guard let applicationURL else {
            return NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
        }
        return NSWorkspace.shared.icon(forFile: applicationURL.path)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: applicationIcon)
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(exception.applicationName)
                    .lineLimit(1)
                Text(exception.bundleIdentifier)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Picker("Insertion method", selection: Binding(
                get: { exception.insertionMethod },
                set: onMethodChange
            )) {
                ForEach(TextInsertionMethod.allCases) { method in
                    Text(method.title).tag(method)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .help("Automatic pastes, except in browsers that drop automatic pastes. Type sends text as keystrokes without using the clipboard. Type Keys presses the keys of the current keyboard layout, for apps (remote desktops, virtual machines, some terminals) where Type inserts only \"aaa\".")

            KeyboardShortcuts.Recorder(for: exception.shortcutName)
                .disabled(exception.insertionMethod.isTyping)

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .help("Remove application exception")
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Sync Conflict Sheet

private struct PendingConflict: Identifiable {
    let id = UUID()
    let conflict: SyncConflict
    let remoteModes: [SharedMode]
}

private enum SyncResolution {
    case useICloud, keepLocal, mergeBoth
}

private struct SyncConflictSheet: View {
    let conflict: SyncConflict
    let remoteModes: [SharedMode]
    let onResolve: (SyncResolution) -> Void

    @Environment(\.dismiss) private var dismiss

    private var localModes: [TranscriptionMode] {
        AppState.shared.modes
    }

    private var mergedNames: [String] {
        let sync = ModeSync.shared
        let localIDs = Set(localModes.map { $0.id })
        let remoteIDs = Set(remoteModes.map { $0.id })
        let matchingIDs = Set(conflict.matching)

        var names: [String] = []
        // Remote-order modes first
        for r in remoteModes {
            if matchingIDs.contains(r.id) {
                names.append(r.name)
            } else if localIDs.contains(r.id) {
                names.append("\(r.name) (remote)")
            } else {
                names.append("\(r.name) (remote)")
            }
        }
        // Local-only modes
        for l in localModes where !remoteIDs.contains(l.id) {
            names.append("\(l.name) (local)")
        }
        return names
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Modes differ from iCloud")
                .font(.headline)
                .padding(.top, 4)

            optionButton("Use iCloud", resolution: .useICloud) {
                ForEach(remoteModes, id: \.id) { mode in
                    Label(mode.name, systemImage: "circle.fill")
                        .font(.callout)
                        .labelStyle(BulletLabelStyle())
                }
            }

            optionButton("Keep Local", resolution: .keepLocal) {
                ForEach(localModes) { mode in
                    Label(mode.name, systemImage: "circle.fill")
                        .font(.callout)
                        .labelStyle(BulletLabelStyle())
                }
            }

            optionButton("Merge Both", resolution: .mergeBoth) {
                ForEach(Array(mergedNames.enumerated()), id: \.offset) { _, name in
                    Label(name, systemImage: "circle.fill")
                        .font(.callout)
                        .labelStyle(BulletLabelStyle())
                }
            }

            Button("Cancel") {
                dismiss()
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.bottom, 4)
        }
        .padding(20)
        .frame(width: 320)
    }

    private func optionButton<Content: View>(_ title: String, resolution: SyncResolution, @ViewBuilder content: () -> Content) -> some View {
        Button {
            onResolve(resolution)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.callout.weight(.semibold))
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

private struct BulletLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
                .font(.system(size: 4))
                .foregroundStyle(.secondary)
            configuration.title
        }
    }
}

// MARK: - Model Row

private struct ModelRow: View {
    let engine: TranscriptionEngine
    @ObservedObject var modelManager: ModelManager
    @State private var showDeleteConfirmation = false
    @State private var showWhisperSettings = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(engine.displayName)
                        .font(.body.bold())
                    if engine == .parakeetUltra {
                        Text("Recommended")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.blue.opacity(0.15), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                }
                Text(engine.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if engine == .whisperKit, modelManager.isDownloaded(engine) {
                Button {
                    showWhisperSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                }
                .buttonStyle(.borderless)
                .help("Whisper settings")
                .sheet(isPresented: $showWhisperSettings) {
                    WhisperAccelerationPanel(modelManager: modelManager)
                }
            }

            statusView
        }
    }

    @ViewBuilder
    private var statusView: some View {
        let status = modelManager.status(for: engine)

        switch status {
        case .notDownloaded:
            Button("Download") {
                Task {
                    await modelManager.download(engine)
                }
            }
            .buttonStyle(.glass)
            .controlSize(.regular)

        case .downloading(let progress):
            HStack(spacing: 8) {
                if let progress {
                    ProgressView(value: progress)
                        .frame(width: 80)
                    Text("\(Int(progress * 100))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    ProgressView()
                        .scaleEffect(0.6)
                    Text("Downloading...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case .compiling:
            HStack(spacing: 8) {
                ProgressView()
                    .scaleEffect(0.6)
                Text("Compiling model…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .downloaded:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Downloaded")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Image(systemName: "trash")
                      .font(.system(size: 12))
                      .foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .confirmationDialog("Delete \(engine.displayName)?", isPresented: $showDeleteConfirmation) {
                    Button("Delete", role: .destructive) {
                        modelManager.delete(engine)
                    }
                } message: {
                    Text("This will remove the downloaded model files. You can re-download later.")
                }
            }

        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                    .scaleEffect(0.6)
                Text("Loading...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .error(let message):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)

                Button("Retry") {
                    Task {
                        await modelManager.download(engine)
                    }
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
    }
}

// MARK: - Recording Overlay Style

private struct OverlayStylePicker: View {
    @AppStorage(OverlayStyle.defaultsKey) private var style: OverlayStyle = .full

    var body: some View {
        HStack(spacing: 12) {
            ForEach(OverlayStyle.allCases) { option in
                Button {
                    style = option
                } label: {
                    VStack(spacing: 6) {
                        OverlayStylePreview(style: option)
                            .frame(maxWidth: .infinity)
                            .frame(height: 64)
                            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(style == option ? Color.accentColor : .clear, lineWidth: 2)
                            }
                        Text(option.title)
                            .font(.callout.weight(style == option ? .semibold : .regular))
                            .foregroundStyle(style == option ? .primary : .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(style == option ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
    }
}

/// Simplified drawing of each overlay style.
private struct OverlayStylePreview: View {
    let style: OverlayStyle
    private static let bars: [CGFloat] = [0.3, 0.6, 0.9, 0.5, 1, 0.7, 0.4, 0.8, 0.55, 0.3, 0.65, 0.45, 0.85, 0.5, 0.35]

    var body: some View {
        switch style {
        case .full:
            VStack(spacing: 4) {
                VStack(spacing: 5) {
                    bars(count: 15, height: 12)
                    HStack(spacing: 6) {
                        Capsule().frame(width: 22, height: 3)
                        Capsule().frame(width: 18, height: 3)
                    }
                    .foregroundStyle(.tertiary)
                }
                .frame(width: 120, height: 32)
                .background(.background, in: Capsule())
                Capsule()
                    .fill(.background)
                    .frame(width: 34, height: 10)
                    .overlay(Capsule().fill(.tertiary).frame(width: 18, height: 3))
            }
        case .mini:
            bars(count: 7, height: 10)
                .frame(width: 38, height: 16)
                .background(.background, in: Capsule())
        }
    }

    private func bars(count: Int, height: CGFloat) -> some View {
        HStack(spacing: 2) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(.secondary)
                    .frame(width: 2, height: max(2, height * Self.bars[index % Self.bars.count]))
            }
        }
    }
}

// MARK: - History Retention

/// Settings → History → Delete History After. A choice that would delete entries
/// right away asks first.
private struct HistoryRetentionPicker: View {
    @ObservedObject var appState: AppState
    @AppStorage(HistoryRetention.defaultsKey) private var retention: HistoryRetention = .never
    @State private var pending: HistoryRetention?
    @State private var pendingCount = 0

    var body: some View {
        Picker(selection: Binding(get: { retention }, set: choose)) {
            ForEach(HistoryRetention.allCases) { option in
                Text(option.title).tag(option)
            }
        } label: {
            Text("Delete history after")
            Text("Transcriptions older than this are deleted automatically, with their audio.")
        }
        .confirmationDialog(
            "Delete \(pendingCount) \(pendingCount == 1 ? "entry" : "entries") now?",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            presenting: pending
        ) { option in
            Button("Delete", role: .destructive) { apply(option) }
            Button("Cancel", role: .cancel) {}
        } message: { option in
            Text("They are older than \(option.title). This can't be undone.")
        }
    }

    private func choose(_ option: HistoryRetention) {
        let count = appState.historyEntriesExpiring(with: option)
        if count > 0 {
            pendingCount = count
            pending = option
        } else {
            apply(option)
        }
    }

    private func apply(_ option: HistoryRetention) {
        retention = option
        appState.applyHistoryRetention()
    }
}

// MARK: - Compiled Model Cache

/// Keeps a copy of the compiled models, so a system cache purge does not force a
/// recompilation (see `CompiledModelCache`).
private struct CompiledModelCacheToggle: View {
    @AppStorage(CompiledModelCache.defaultsKey) private var isEnabled = true
    @State private var backupSize: Int64 = 0

    var body: some View {
        Toggle(isOn: $isEnabled) {
            Text("Keep compiled models on disk")
            Text("""
                macOS deletes compiled models when disk space runs low, and the next recording \
                then waits 15–30 s for them to be compiled again. A copy outside the system's \
                reach lets them be restored at once.\(sizeNote)
                """)
        }
        .onChange(of: isEnabled) { _, enabled in
            Task {
                await CompiledModelCacheGuard.shared.setEnabled(enabled)
                await refreshSize()
            }
        }
        .task { await refreshSize() }
    }

    private var sizeNote: String {
        guard isEnabled, backupSize > 0 else { return "" }
        return " Currently \(ByteCountFormatter.string(fromByteCount: backupSize, countStyle: .file))."
    }

    private func refreshSize() async {
        backupSize = await CompiledModelCacheGuard.shared.backupSize()
    }
}

// MARK: - Whisper Acceleration

/// Sheet opened from the gear button next to Whisper in the model list.
private struct WhisperAccelerationPanel: View {
    @ObservedObject var modelManager: ModelManager
    @AppStorage(WhisperAcceleration.defaultsKey) private var selection: WhisperAcceleration = .hybrid
    @AppStorage(WhisperHoldDuration.defaultsKey) private var holdDuration: WhisperHoldDuration = .oneMinute
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Whisper Settings")
                .font(.title3.bold())

            Text("Acceleration")
                .font(.headline)

            VStack(alignment: .leading, spacing: 12) {
                ForEach(WhisperAcceleration.allCases) { acceleration in
                    if acceleration != WhisperAcceleration.allCases.first { Divider() }
                    WhisperAccelerationOption(acceleration: acceleration, isSelected: selection == acceleration) {
                        selection = acceleration
                        modelManager.setWhisperAcceleration(acceleration)
                    }
                }
            }

            Text("Applies from the next recording.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Picker("Keep in Memory", selection: $holdDuration) {
                    ForEach(WhisperHoldDuration.allCases) { hold in
                        Text(hold.title).tag(hold)
                    }
                }
                .font(.headline)
                .onChange(of: holdDuration) { _, hold in
                    modelManager.setWhisperHoldDuration(hold)
                }

                Text("How long Whisper stays loaded after each use. A loaded model starts transcribing at once, at full speed; a released one is loaded again when recording starts, and a recording shorter than about 7 s then takes ~3 s instead of ~1 s. Uses about 0.5 GB of memory while loaded; released early when the system runs low on memory.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            WhisperAutoDetectLanguagesPicker(modelManager: modelManager)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}

/// Languages Whisper picks from when a mode's language is Auto-detect.
private struct WhisperAutoDetectLanguagesPicker: View {
    @ObservedObject var modelManager: ModelManager
    @State private var selection = Set(WhisperAutoDetectLanguages.current)

    private let columns = [GridItem(.adaptive(minimum: 110), alignment: .leading)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Auto-detect Languages")
                .font(.headline)

            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(TranscriptionLanguage.all, id: \.code) { language in
                    Toggle(language.name, isOn: binding(for: language.code))
                        .toggleStyle(.checkbox)
                }
            }

            Text(selection.isEmpty
                 ? "None selected: Whisper detects any of its ~100 languages, so short or quiet recordings may come out in a wrong language."
                 : "Modes set to Auto-detect transcribe in the most likely of these languages. Recordings in other languages need a mode with that language set.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func binding(for code: String) -> Binding<Bool> {
        Binding {
            selection.contains(code)
        } set: { isOn in
            if isOn { selection.insert(code) } else { selection.remove(code) }
            // Keep the Settings list order for a stable stored value.
            modelManager.setWhisperAutoDetectLanguages(
                TranscriptionLanguage.all.map(\.code).filter(selection.contains)
            )
        }
    }
}

private struct WhisperAccelerationOption: View {
    let acceleration: WhisperAcceleration
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .font(.system(size: 14))
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(acceleration.title)
                            .font(.body.bold())
                        if acceleration == .hybrid {
                            Text("Recommended")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.blue.opacity(0.15), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                    }
                    Text(acceleration.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(acceleration.pros, id: \.self) { point(text: $0, isPro: true) }
                        ForEach(acceleration.cons, id: \.self) { point(text: $0, isPro: false) }
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func point(text: String, isPro: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: isPro ? "plus.circle.fill" : "minus.circle.fill")
                .foregroundStyle(isPro ? .green : .orange)
                .font(.system(size: 10))
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Mode Row

private struct ModeRow: View {
    @Binding var mode: TranscriptionMode
    @ObservedObject var modelManager: ModelManager
    let canDelete: Bool
    let onDelete: () -> Void

    @State private var isExpanded = false
    @State private var availableModels: [String] = []
    @State private var isLoadingModels = false
    @State private var modelLoadError: String?
    @State private var lastFetchedProvider: LLMProvider?

    private var isSelectedEngineDownloaded: Bool {
        modelManager.isDownloaded(mode.transcriptionEngine)
    }

    private var isMissingLLMModel: Bool {
        mode.provider != .none && mode.provider.requiresModel && mode.model == nil
    }

    private var hasAlert: Bool {
        !isSelectedEngineDownloaded || isMissingAPIKey || isMissingLLMModel
    }

    private var isMissingAPIKey: Bool {
        guard mode.provider != .none, mode.provider.baseURL != nil else { return false }
        guard let key = mode.provider.apiKey() else { return true }
        return key.isEmpty
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(spacing: 0) {
                settingsRow("Name") {
                    TextField("", text: $mode.name)
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                }

                Divider()

                settingsRow("Language") {
                    Picker("", selection: languageBinding) {
                        ForEach(SettingsView.languages, id: \.0) { code, name in
                            Text(name).tag(code as String?)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                Divider()

                settingsRow("Model") {
                    HStack(spacing: 6) {
                        if !isSelectedEngineDownloaded {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                                .help("Model not downloaded")
                        }
                        Picker("", selection: $mode.transcriptionEngine) {
                            ForEach(TranscriptionEngine.allCases) { engine in
                                HStack {
                                    Text(engine.displayName)
                                    if !modelManager.isDownloaded(engine) {
                                        Text("(not downloaded)")
                                    }
                                }.tag(engine)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }

                Divider()

                settingsRow("Post-processing") {
                    HStack(spacing: 6) {
                        if isMissingAPIKey {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                                .help("API key not set")
                        }
                        Picker("", selection: $mode.provider) {
                            ForEach(LLMProvider.allCases, id: \.self) { provider in
                                if provider == .appleIntelligence && !LLMProvider.isAppleIntelligenceAvailable {
                                    Text("\(provider.displayName) (not available)").tag(provider)
                                        .disabled(true)
                                } else {
                                    Text(provider.displayName).tag(provider)
                                }
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }

                if mode.provider != .none {
                    if mode.provider.requiresModel {
                        Divider()

                        settingsRow("LLM") {
                            HStack(spacing: 6) {
                                if isMissingLLMModel {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .font(.caption)
                                        .help("No model selected")
                                }
                                Picker("", selection: modelBinding) {
                                    if isLoadingModels {
                                        Text("Loading…").tag(nil as String?)
                                    } else if let error = modelLoadError {
                                        Text(error).tag(nil as String?)
                                    } else {
                                        Text("Select model").tag(nil as String?)
                                        ForEach(availableModels, id: \.self) { model in
                                            Text(model).tag(model as String?)
                                        }
                                    }
                                }
                                .labelsHidden()
                                .fixedSize()
                                .disabled(isLoadingModels || modelLoadError != nil)
                                .onChange(of: mode.provider) {
                                    availableModels = []
                                    modelLoadError = nil
                                    mode.model = nil
                                    fetchModels()
                                }
                                .onAppear {
                                    if lastFetchedProvider != mode.provider {
                                        fetchModels()
                                    }
                                }
                            }
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("System prompt")
                            .font(.callout)
                            .foregroundStyle(.secondary)

                        TextEditor(text: $mode.prompt)
                            .font(.callout)
                            .frame(minHeight: 50, maxHeight: 100)
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(alignment: .topLeading) {
                                if mode.prompt.isEmpty {
                                    Text("Instructions for post-processing…")
                                        .foregroundStyle(.tertiary)
                                        .font(.callout)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                    .padding(.vertical, 6)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        } label: {
            HStack {
                Text(mode.name)
                    .font(.body.weight(.medium))
                if hasAlert {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                }

                if canDelete {
                    Spacer()
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation {
                    isExpanded.toggle()
                }
            }
        }
    }

    private func settingsRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            content()
        }
        .padding(.vertical, 6)
    }

    private var languageBinding: Binding<String?> {
        Binding(
            get: { mode.language },
            set: { mode.language = $0 }
        )
    }

    private var modelBinding: Binding<String?> {
        Binding(
            get: { mode.model },
            set: { mode.model = $0 }
        )
    }

    private func fetchModels() {
        guard mode.provider != .none else { return }
        isLoadingModels = true
        modelLoadError = nil
        lastFetchedProvider = mode.provider
        Task {
            do {
                let models = try await LLMService.fetchModels(provider: mode.provider)
                availableModels = models
                if let current = mode.model, !models.contains(current) {
                    mode.model = nil
                }
            } catch {
                modelLoadError = error.localizedDescription
            }
            isLoadingModels = false
        }
    }
}
