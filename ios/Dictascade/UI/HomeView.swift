import SwiftUI

// MARK: - Center-Snapping Scroll

private struct PillFramesKey: PreferenceKey {
    static var defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

private struct CenterSnappingBehavior: ScrollTargetBehavior {
    let pillFrames: [CGRect]

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        let proposedCenter = target.rect.midX
        guard let nearest = pillFrames.min(by: {
            abs($0.midX - proposedCenter) < abs($1.midX - proposedCenter)
        }) else { return }
        target.rect.origin.x = nearest.midX - context.containerSize.width / 2
        target.rect.size.width = context.containerSize.width
        target.anchor = .leading
    }
}

struct HomeView: View {
    @ObservedObject var appState: AppState
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isLandscape: Bool {
        verticalSizeClass == .compact
    }

    var body: some View {
        VStack(spacing: 4) {
            VStack(spacing: 2) {
                DictascadeIcon()
                    .frame(width: 36, height: 36)
                    .foregroundStyle(.primary.opacity(0.4))
              VStack {
                Text("dicta")
                  .font(.system(size: 22, weight: .semibold, design: .monospaced))
                  .tracking(4)
                  .textCase(.lowercase)
                  .padding(.trailing, 16)

                Text("scade")
                  .font(.system(size: 22, weight: .semibold, design: .monospaced))
                  .tracking(4)
                  .textCase(.lowercase)
                  .padding(.leading, 18)
              }
            }
            .padding(.top, 20)

            Spacer()

            // ZStack: the loading view and the controls cross-fade in place
            // instead of pushing each other around while both are on screen.
            ZStack {
            if !appState.isModelLoaded && !appState.isRecording && !appState.isPaused {
                modelLoadingView
                    .transition(.offset(y: -24).combined(with: .opacity))
            } else if isLandscape {
                HStack(spacing: 0) {
                    AudioVisualizerView(levels: appState.audioLevels)
                        .opacity(appState.isRecording ? 1 : 0)
                        .animation(.easeInOut(duration: 0.3), value: appState.isRecording)
                        .frame(maxWidth: .infinity)
                    VStack {
                        buttonRow
                        modePills
                    }
                    .frame(maxWidth: .infinity)
                }
                .transition(.scale(scale: 1.2).combined(with: .opacity))
            } else {
                VStack {
                    AudioVisualizerView(levels: appState.audioLevels)
                        .frame(height: 100)
                        .padding(.vertical, 32)
                        .opacity(appState.isRecording ? 1 : 0)
                        .animation(.easeInOut(duration: 0.3), value: appState.isRecording)
                    buttonRow
                    modePills
                }
                .transition(.scale(scale: 1.2).combined(with: .opacity))
            }
            }

            Spacer()
        }
        .animation(.spring(duration: 0.8, bounce: 0.1), value: appState.isModelLoaded)
        .padding(20)
        .navigationBarHidden(true)
        .onAppear {
            if appState.pendingDeepLink != nil { handleDeepLink() }
        }
        .onChange(of: appState.pendingDeepLink) { _, link in
            if link != nil { handleDeepLink() }
        }
        .alert("Recording", isPresented: Binding(
            get: { startError != nil },
            set: { if !$0 { startError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(startError ?? "")
        }
        .sheet(item: $appState.lastTranscriptionResult) { transcription in
            ResultSheet(transcription: transcription) {
                appState.lastTranscriptionResult = nil
            }
        }
    }

    // MARK: - Subviews

    private func handleDeepLink() {
        guard case .record(let modeName) = appState.pendingDeepLink else { return }
        appState.pendingDeepLink = nil
        if let modeName {
            let normalize = { (s: String) -> String in
                s.lowercased()
                    .replacingOccurrences(of: "+", with: " ")
                    .replacingOccurrences(of: "-", with: " ")
                    .replacingOccurrences(of: "_", with: " ")
            }
            let param = normalize(modeName)
            if let index = appState.modes.firstIndex(where: { normalize($0.name) == param }) {
                appState.selectMode(index: index)
            }
        }
        startRecording()
    }

    @State private var startError: String?

    private func startRecording() {
        Task {
            do {
                try await appState.startRecording()
            } catch {
                startError = error.localizedDescription
            }
        }
    }

    // MARK: - Model loading

    /// Phase, caption and progress as shown. FluidAudio reports several phases within a
    /// few dozen milliseconds when the models are cached; each shown status is
    /// held for `minimumStatusDuration` so captions and icons don't flicker, and
    /// the latest one is shown once that time has passed.
    @State private var shownPhase: AppState.ModelLoadingPhase?
    @State private var shownCaption: String?
    @State private var shownFraction: Double?
    @State private var lastStatusChange = Date.distantPast
    @State private var pendingStatus: Task<Void, Never>?
    private static let minimumStatusDuration: TimeInterval = 0.5
    private static let statusAnimation: Animation = .smooth(duration: 0.45)

    private var displayedPhase: AppState.ModelLoadingPhase { shownPhase ?? appState.modelLoadingPhase }
    private var displayedCaption: String { shownCaption ?? appState.modelLoadingProgress }
    private var displayedFraction: Double { shownFraction ?? appState.modelLoadingFraction }

    private func scheduleStatusUpdate() {
        pendingStatus?.cancel()
        let wait = Self.minimumStatusDuration - Date.now.timeIntervalSince(lastStatusChange)
        pendingStatus = Task { @MainActor in
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
            }
            let phase = appState.modelLoadingPhase
            let caption = appState.modelLoadingProgress
            let fraction = appState.modelLoadingFraction
            guard phase != shownPhase || caption != shownCaption || fraction != shownFraction else { return }
            // A new phase kind (icon, color, ring) gets the full transition;
            // a caption within the same phase (file counts) just morphs.
            withAnimation(Self.statusAnimation) {
                shownPhase = phase
                shownCaption = caption
                shownFraction = fraction
            }
            lastStatusChange = .now
        }
    }

    private var modelLoadingView: some View {
        GlassEffectContainer {
            VStack(spacing: 20) {
                loadingRing
                loadingLabel
            }
        }
        .onAppear {
            shownPhase = appState.modelLoadingPhase
            shownCaption = appState.modelLoadingProgress
            shownFraction = appState.modelLoadingFraction
            lastStatusChange = .now
        }
        .onChange(of: appState.modelLoadingPhase) { scheduleStatusUpdate() }
        .onChange(of: appState.modelLoadingProgress) { scheduleStatusUpdate() }
        .onChange(of: appState.modelLoadingFraction) { scheduleStatusUpdate() }
        .onDisappear { pendingStatus?.cancel() }
    }

    private var loadingRing: some View {
        ZStack {
            // Track ring
            Circle()
                .stroke(.primary.opacity(0.08), lineWidth: 3)

            // One arc for both states: spins while indeterminate, then settles
            // at the top and grows to the progress.
            LoadingArc(
                fraction: displayedFraction,
                isIndeterminate: isIndeterminate,
                color: phaseColor
            )

            // Center icon: cross-fades with a blur when the phase kind changes.
            ZStack {
                if case .downloading = displayedPhase {
                    LoopingArrowIcon(color: phaseColor)
                } else {
                    Image(systemName: phaseIcon)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(phaseColor)
                }
            }
            .id(phaseIcon)
            .transition(.blurReplace)
        }
        .frame(width: 80, height: 80)
        .clipShape(.circle)
        .glassEffect(.clear.tint(phaseColor.opacity(0.08)), in: .circle)
        .overlay {
            if case .ready = displayedPhase {
                SunburstView(color: .green)
            }
        }
    }

    private var loadingLabel: some View {
        let percent = Int(displayedFraction * 100)
        return HStack(spacing: 6) {
            Text(displayedCaption)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .contentTransition(.interpolate)

            if !isIndeterminate {
                Text("\(percent)%")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.5))
                    .contentTransition(.numericText(value: Double(percent)))
                    .transition(.blurReplace)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .glassEffect(.regular)
        .animation(Self.statusAnimation, value: percent)
    }

    private var phaseColor: Color {
        switch displayedPhase {
        case .idle, .listing: return .secondary
        case .downloading: return .blue
        case .compiling: return .orange
        case .loading: return .green
        case .initializing: return .purple
        case .ready: return .green
        case .failed: return .red
        }
    }

    private var phaseIcon: String {
        switch displayedPhase {
        case .idle, .listing: return "sparkle"
        case .downloading: return "arrow.down"
        case .compiling: return "cpu"
        case .loading: return "memorychip"
        case .initializing: return "bolt"
        case .ready: return "checkmark"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private var isIndeterminate: Bool {
        switch displayedPhase {
        case .idle, .listing: return true
        default: return false
        }
    }

    private var pillsDisabled: Bool {
        appState.isError || appState.isPostProcessing || appState.isTranscribing
    }

    @State private var scrolledModeID: TranscriptionMode.ID?
    @State private var pillFrames: [CGRect] = []
    @Namespace private var pillNamespace

    private var modePills: some View {
        GeometryReader { geo in
            let sideSpace = geo.size.width / 2
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    Color.clear.frame(width: sideSpace)
                    GlassEffectContainer {
                        HStack(spacing: 8) {
                            ForEach(Array(appState.modes.enumerated()), id: \.element.id) { index, mode in
                                Text(mode.name)
                                    .font(.caption)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .foregroundStyle(appState.selectedModeIndex == index ? .primary : .secondary)
                                    .glassEffect(appState.selectedModeIndex == index ? .clear : .identity, in: .capsule)
                                    .glassEffectID("modePillGlass", in: pillNamespace)
                                    .glassEffectTransition(.matchedGeometry)
                                    .background {
                                        GeometryReader { pillGeo in
                                            Color.clear.preference(
                                                key: PillFramesKey.self,
                                                value: [pillGeo.frame(in: .named("pillScroll"))]
                                            )
                                        }
                                    }
                                    .onTapGesture {
                                        if !pillsDisabled {
                                            withAnimation(.spring(duration: 0.35, bounce: 0.15)) {
                                                appState.selectMode(index: index)
                                                scrolledModeID = mode.id
                                            }
                                        }
                                    }
                            }
                        }
                    }
                    .padding(.vertical, 8)
                    .scrollTargetLayout()
                    Color.clear.frame(width: sideSpace)
                }
                .coordinateSpace(name: "pillScroll")
            }
            .scrollTargetBehavior(CenterSnappingBehavior(pillFrames: pillFrames))
            .scrollPosition(id: $scrolledModeID, anchor: .center)
            .onPreferenceChange(PillFramesKey.self) { pillFrames = $0 }
            .onChange(of: geo.size.width) {
                let targetID = appState.modes[appState.selectedModeIndex].id
                if scrolledModeID == targetID {
                    scrolledModeID = nil
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    scrolledModeID = targetID
                }
            }
        }
        .frame(height: 46)
        .mask(
            HStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 70)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 70)
            }
        )
        .onAppear {
            if appState.modes.indices.contains(appState.selectedModeIndex) {
                scrolledModeID = appState.modes[appState.selectedModeIndex].id
            }
        }
        .onChange(of: scrolledModeID) { _, newID in
            if let newID, let index = appState.modes.firstIndex(where: { $0.id == newID }) {
                if !pillsDisabled {
                    appState.selectMode(index: index)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }
        }
        .opacity(pillsDisabled ? 0.4 : 1.0)
        .animation(.default, value: pillsDisabled)
    }

    // MARK: - Central Button

    @State private var pulsing = false

    private var centralButtonIcon: String {
        if appState.isError { return "xmark" }
        if appState.isPostProcessing { return "sparkles" }
        if appState.isTranscribing { return "waveform" }
        if appState.isPaused { return "play.fill" }
        if appState.isRecording { return "stop.fill" }
        return "mic.fill"
    }

    private var centralButtonColor: Color {
        if appState.isError { return .red }
        if appState.isPostProcessing { return .blue }
        if appState.isTranscribing { return .orange }
        if appState.isPaused { return .yellow }
        return .red
    }

    private var centralButtonEnabled: Bool {
        !appState.isError && !appState.isPostProcessing && !appState.isTranscribing
    }

    private var shouldPulse: Bool {
        appState.isRecording || appState.isPostProcessing
    }

    private var hasLeftSecondary: Bool {
        appState.isRecording || appState.isPaused || appState.isTranscribing || appState.isPostProcessing || appState.isError
    }

    private var hasRightSecondary: Bool {
        appState.isError
    }

    private var leftSecondaryIcon: String {
        if appState.isRecording { return "pause.fill" }
        if appState.isPaused { return "trash" }
        if appState.isTranscribing || appState.isPostProcessing { return "xmark" }
        if appState.isError { return "arrow.counterclockwise" }
        return "circle"
    }

    private var leftSecondaryTint: Color? {
        if appState.isPaused { return .red }
        return nil
    }

    private var buttonRow: some View {
        GlassEffectContainer(spacing: 20) {
            HStack(spacing: 4) {
                // Left secondary — always present, animated via offset+opacity
                smallCircleButton(icon: leftSecondaryIcon, tint: leftSecondaryTint, visible: hasLeftSecondary) {
                    withAnimation(.spring(duration: 0.4, bounce: 0.2)) {
                        if appState.isRecording { appState.togglePause() }
                        else if appState.isPaused { appState.discardRecording() }
                        else if appState.isTranscribing || appState.isPostProcessing { appState.cancelTranscription() }
                        else if appState.isError { appState.dismissError() }
                    }
                }
                .offset(x: hasLeftSecondary ? 0 : 52)
                .allowsHitTesting(hasLeftSecondary)

                // Main button
                Button {
                    withAnimation(.spring(duration: 0.4, bounce: 0.2)) {
                        if appState.isPaused {
                            appState.togglePause()
                        } else if appState.isRecording {
                            Task { await appState.stopRecording(trigger: .inApp) }
                        } else {
                            startRecording()
                        }
                    }
                } label: {
                    Image(systemName: centralButtonIcon)
                        .font(.system(size: 32))
                        .foregroundStyle(centralButtonColor)
                        .frame(width: 80, height: 80)
                        .scaleEffect(pulsing ? 1.08 : 1.0)
                        .contentTransition(.symbolEffect(.replace))
                }
                .glassEffect(.clear.tint(centralButtonColor.opacity(0.1)).interactive(), in: .circle)
                .disabled(!centralButtonEnabled)
                .zIndex(1)
                .onChange(of: shouldPulse) { _, newValue in
                    if newValue {
                        withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                            pulsing = true
                        }
                    } else {
                        withAnimation(.default) {
                            pulsing = false
                        }
                    }
                }

                // Right secondary — always present, animated via offset+opacity
                smallCircleButton(icon: "square.and.arrow.up", tint: .blue, visible: hasRightSecondary) {
                    withAnimation(.spring(duration: 0.4, bounce: 0.2)) {
                        appState.saveFailedRecording()
                    }
                }
                .offset(x: hasRightSecondary ? 0 : -52)
                .allowsHitTesting(hasRightSecondary)
                .sheet(item: $appState.failedRecordingURL) { url in
                    ShareSheet(activityItems: [url])
                }
            }
        }
        .animation(.spring(duration: 0.4, bounce: 0.2), value: hasLeftSecondary)
        .animation(.spring(duration: 0.4, bounce: 0.2), value: hasRightSecondary)
        .animation(.spring(duration: 0.3, bounce: 0.15), value: leftSecondaryIcon)
    }

    private func smallCircleButton(icon: String, tint: Color?, visible: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(tint ?? .primary)
                .opacity(visible ? 1 : 0)
                .frame(width: 48, height: 48)
        }
        .glassEffect(.clear.interactive(), in: .circle)
    }

}

// MARK: - Result Sheet

struct ResultSheet: View {
    let transcription: Transcription
    let onDismiss: () -> Void
    @State private var selectedTab: Int
    @State private var copied = false

    init(transcription: Transcription, onDismiss: @escaping () -> Void) {
        self.transcription = transcription
        self.onDismiss = onDismiss
        self._selectedTab = State(initialValue: transcription.postProcessedText != nil ? 1 : 0)
    }

    private var displayedText: String {
        if selectedTab == 1, let processed = transcription.postProcessedText {
            return processed
        }
        return transcription.text
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if transcription.postProcessedText != nil {
                    HStack(spacing: 0) {
                        tabButton("Original", tag: 0)
                        tabButton("Post-processed", tag: 1)
                    }
                    .background(Color.secondary.opacity(0.2), in: Capsule())
                }

                ScrollView {
                    Text(displayedText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }

                if let modeName = transcription.modeName {
                    Text(modeName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    UIPasteboard.general.string = displayedText
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied!" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.blue)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .glassEffect(.regular.tint(.blue.opacity(0.15)).interactive())
                .padding(.horizontal)
                .padding(.bottom, 8)

                if let recordingID = transcription.recordingID {
                    RecordingActionButtons(recordingID: recordingID)
                        .padding(.horizontal)
                }
            }
            .padding()
            .navigationTitle("Transcription")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { onDismiss() }
                }
            }
        }
    }

    private func tabButton(_ label: String, tag: Int) -> some View {
        Text(label)
            .font(.caption)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(selectedTab == tag ? Color.accentColor : Color.clear, in: Capsule())
            .foregroundStyle(selectedTab == tag ? .white : .secondary)
            .onTapGesture { selectedTab = tag }
    }
}

// MARK: - Share Sheet

struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Dictascade Icon

private struct DictascadeIcon: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 20
        let sy = rect.height / 20
        var p = Path()
        // From SVG: M1 3.5a.5.5 0 0 1 .5-.5H7a2 2 0 0 1 2 2v4.5h6c1.035 0 2 .741 2 1.8V16h1.5a.5.5 0 0 1 0 1H13c-1.035 0-2-.741-2-1.8v-4.7H5a2 2 0 0 1-2-2V4H1.5a.5.5 0 0 1-.5-.5
        p.move(to: CGPoint(x: 1 * sx, y: 3.5 * sy))
        // top-left arc (.5x.5 rounded corner) → to (1.5, 3)
        p.addQuadCurve(to: CGPoint(x: 1.5 * sx, y: 3 * sy), control: CGPoint(x: 1 * sx, y: 3 * sy))
        p.addLine(to: CGPoint(x: 7 * sx, y: 3 * sy))
        // arc to (9, 5) — 2x2 rounded corner
        p.addQuadCurve(to: CGPoint(x: 9 * sx, y: 5 * sy), control: CGPoint(x: 9 * sx, y: 3 * sy))
        p.addLine(to: CGPoint(x: 9 * sx, y: 9.5 * sy))
        p.addLine(to: CGPoint(x: 15 * sx, y: 9.5 * sy))
        // arc to (17, 11.3) — curve
        p.addQuadCurve(to: CGPoint(x: 17 * sx, y: 11.3 * sy), control: CGPoint(x: 17 * sx, y: 9.5 * sy))
        p.addLine(to: CGPoint(x: 17 * sx, y: 16 * sy))
        p.addLine(to: CGPoint(x: 18.5 * sx, y: 16 * sy))
        // arc .5x.5 → to (19, 16.5)
        p.addQuadCurve(to: CGPoint(x: 19 * sx, y: 16.5 * sy), control: CGPoint(x: 19 * sx, y: 16 * sy))
        // arc .5x.5 → to (18.5, 17)
        p.addQuadCurve(to: CGPoint(x: 18.5 * sx, y: 17 * sy), control: CGPoint(x: 19 * sx, y: 17 * sy))
        p.addLine(to: CGPoint(x: 13 * sx, y: 17 * sy))
        // arc to (11, 15.2) — curve
        p.addQuadCurve(to: CGPoint(x: 11 * sx, y: 15.2 * sy), control: CGPoint(x: 11 * sx, y: 17 * sy))
        p.addLine(to: CGPoint(x: 11 * sx, y: 10.5 * sy))
        p.addLine(to: CGPoint(x: 5 * sx, y: 10.5 * sy))
        // arc to (3, 8.5) — 2x2 rounded corner
        p.addQuadCurve(to: CGPoint(x: 3 * sx, y: 8.5 * sy), control: CGPoint(x: 3 * sx, y: 10.5 * sy))
        p.addLine(to: CGPoint(x: 3 * sx, y: 4 * sy))
        p.addLine(to: CGPoint(x: 1.5 * sx, y: 4 * sy))
        // arc .5x.5 → to (1, 3.5)
        p.addQuadCurve(to: CGPoint(x: 1 * sx, y: 3.5 * sy), control: CGPoint(x: 1 * sx, y: 4 * sy))
        p.closeSubpath()
        return p
    }
}

// MARK: - URL Identifiable

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}

// MARK: - Previews

#Preview("Ready") {
    NavigationStack {
        HomeView(appState: .preview())
    }
}

#Preview("Recording") {
    NavigationStack {
        HomeView(appState: .preview(isRecording: true))
    }
}

#Preview("Paused") {
    NavigationStack {
        HomeView(appState: .preview(isPaused: true))
    }
}

#Preview("Transcribing") {
    NavigationStack {
        HomeView(appState: .preview(isTranscribing: true))
    }
}

#Preview("Post-processing") {
    NavigationStack {
        HomeView(appState: .preview(isPostProcessing: true))
    }
}

#Preview("Error") {
    NavigationStack {
        HomeView(appState: .preview(isError: true))
    }
}

#Preview("Loading") {
    NavigationStack {
        HomeView(appState: .preview(isModelLoaded: false))
    }
}

#Preview("Downloading") {
    NavigationStack {
        HomeView(appState: .preview(
            isModelLoaded: false,
            loadingPhase: .downloading(completedFiles: 14, totalFiles: 23),
            loadingFraction: 0.24,
            loadingProgress: "Downloading 14 of 23 files..."
        ))
    }
}

#Preview("Compiling") {
    NavigationStack {
        HomeView(appState: .preview(
            isModelLoaded: false,
            loadingPhase: .compiling(modelName: "Encoder.mlmodelc"),
            loadingFraction: 0.42,
            loadingProgress: "Compiling Encoder..."
        ))
    }
}

#Preview("Loading Model") {
    NavigationStack {
        HomeView(appState: .preview(
            isModelLoaded: false,
            loadingPhase: .loading(modelName: "Encoder.mlmodelc"),
            loadingFraction: 0.82,
            loadingProgress: "Loading Encoder..."
        ))
    }
}

#Preview("Booting") {
    NavigationStack {
        HomeView(appState: .preview(
            isModelLoaded: false,
            loadingPhase: .initializing,
            loadingFraction: 0.95,
            loadingProgress: "Booting ASR engine..."
        ))
    }
}

// MARK: - Sunburst Celebration

private struct SunburstView: View {
    let color: Color
    private let rayCount = 12
    private let rayLength: CGFloat = 10
    private let rayWidth: CGFloat = 2.5

    @State private var burst = false

    var body: some View {
        ZStack {
            ForEach(0..<rayCount, id: \.self) { i in
                Capsule()
                    .fill(color)
                    .frame(width: rayWidth, height: rayLength)
                    .offset(y: burst ? -68 : -48)
                    .opacity(burst ? 0 : 0.9)
                    .rotationEffect(.degrees(Double(i) * 360 / Double(rayCount)))
            }
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.6)) {
                burst = true
            }
        }
    }
}

// MARK: - Loading Arc

/// The loading ring's arc. Indeterminate: a 30 % arc spinning at 300°/s.
/// Determinate: an arc from the top to `fraction`. Switching keeps the arc on
/// screen: the spin eases out to the top while the length animates.
private struct LoadingArc: View {
    let fraction: Double
    let isIndeterminate: Bool
    let color: Color

    private static let degreesPerSecond = 300.0

    /// Angle the arc rests at, or spins from since `spinStart`.
    @State private var baseAngle = 0.0
    @State private var spinStart: Date?

    private func angle(at date: Date) -> Double {
        guard let spinStart else { return baseAngle }
        return baseAngle + date.timeIntervalSince(spinStart) * Self.degreesPerSecond
    }

    var body: some View {
        TimelineView(.animation(paused: spinStart == nil)) { context in
            Circle()
                .trim(from: 0, to: isIndeterminate ? 0.3 : max(fraction, 0.005))
                .stroke(
                    color.opacity(isIndeterminate ? 0.6 : 1),
                    style: StrokeStyle(lineWidth: 3, lineCap: .round)
                )
                .rotationEffect(.degrees(angle(at: context.date) - 90))
        }
        .animation(.smooth(duration: 0.5), value: fraction)
        .animation(.smooth(duration: 0.6), value: isIndeterminate)
        .onAppear {
            if isIndeterminate { spinStart = .now }
        }
        .onChange(of: isIndeterminate) { _, spinning in
            if spinning {
                baseAngle = angle(at: .now)
                spinStart = .now
            } else {
                // Continue forward to the next full turn (at least 90° away),
                // decelerating from roughly the spin speed.
                let current = angle(at: .now)
                let target = ((current + 90) / 360).rounded(.up) * 360
                let duration = min(max(2 * (target - current) / Self.degreesPerSecond, 0.5), 1.2)
                baseAngle = current
                spinStart = nil
                withAnimation(.easeOut(duration: duration)) {
                    baseAngle = target
                }
            }
        }
    }
}

// MARK: - Looping Arrow Animation

private struct LoopingArrowIcon: View {
    let color: Color

    var body: some View {
        KeyframeAnimator(initialValue: AnimationValues(), repeating: true) { values in
            Image(systemName: "arrow.down")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(color)
                .offset(y: values.y)
                .opacity(values.opacity)
        } keyframes: { _ in
            KeyframeTrack(\.y) {
                CubicKeyframe(0, duration: 0.4)        // ease in to center
                LinearKeyframe(0, duration: 0.5)        // hold at center
                LinearKeyframe(70, duration: 0.5)       // ease out downward
                LinearKeyframe(-70, duration: 0.01)     // snap back to top
            }
            KeyframeTrack(\.opacity) {
                LinearKeyframe(1, duration: 0.9)        // visible through hold
                CubicKeyframe(0, duration: 0.2)         // fade out at bottom
                LinearKeyframe(0, duration: 0.31)       // stay hidden during snap
                CubicKeyframe(1, duration: 0.2)         // fade in at top
            }
        }
    }

    private struct AnimationValues {
        var y: CGFloat = -70
        var opacity: Double = 0
    }
}
