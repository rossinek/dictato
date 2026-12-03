import os
import SwiftUI
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "Keyboard")

/// Dictation keyboard used as a "Record" key for the system keyboard: the
/// globe switches to it, it starts recording right away (hidden web view),
/// a tap anywhere stops, Parakeet transcribes inside the extension, the text
/// is inserted at the cursor and the keyboard switches back to the next one
/// (the system keyboard when the list is "Polish, Dictascade").
final class KeyboardViewController: UIInputViewController {
    private let model = KeyboardModel.shared

    override func viewDidLoad() {
        super.viewDidLoad()
        model.controller = self

        // The capture web view has to live in the keyboard's window (moved
        // from the previous controller's view, if any).
        let webView = model.capture.webView
        webView.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        view.addSubview(webView)

        // The process-wide SwiftUI hierarchy, moved from the previous controller.
        let hosting = model.hosting
        if hosting.parent != nil {
            hosting.willMove(toParent: nil)
            hosting.view.removeFromSuperview()
            hosting.removeFromParent()
        }
        addChild(hosting)
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hosting.didMove(toParent: self)
        view.bringSubviewToFront(webView)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        model.controller = self
        model.hasFullAccess = hasFullAccess
        model.returnKeyType = textDocumentProxy.returnKeyType ?? .default
        model.appeared()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // An older controller going away after a newer one is on screen.
        guard model.controller === self else { return }
        model.disappeared()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        log.error("Memory warning, footprint \(MemoryFootprint.megabytes) MB, available \(MemoryFootprint.availableMegabytes) MB")
        model.receivedMemoryWarning()
    }

    /// Opens the containing app. `extensionContext.open` doesn't work in a
    /// keyboard; `UIApplication` is in the responder chain (needs Full Access).
    func open(_ url: URL, completion: @escaping (Bool) -> Void) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication, application.responds(to: selector) {
                typealias Function = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?) -> Void
                let function = unsafeBitCast(application.method(for: selector), to: Function.self)
                function(application, selector, url as NSURL, [:]) { opened in
                    DispatchQueue.main.async { completion(opened) }
                }
                return
            }
            responder = current.next
        }
        completion(false)
    }

    /// Space and return keys: typed as is.
    func type(_ text: String) {
        textDocumentProxy.insertText(text)
    }

    func insert(_ text: String) {
        let proxy = textDocumentProxy
        var text = text
        if let before = proxy.documentContextBeforeInput, let last = before.last, !last.isWhitespace {
            text = " " + text
        }
        proxy.insertText(text)
    }
}

@MainActor
final class KeyboardModel: ObservableObject {
    /// One per process: iOS creates a new controller every time the keyboard
    /// is shown, and per-controller models (each with its own Parakeet) were
    /// never freed, so the footprint grew with every use until jetsam.
    /// Shared, the model loads once and is ready on every later show.
    static let shared = KeyboardModel()

    enum Phase: Equatable {
        /// Not recording: after an error, or before the first start.
        case idle
        case starting
        case recording(since: Date)
        case transcribing
    }

    @Published var phase: Phase = .idle
    /// Read every frame by the glow; not published (30 updates a second).
    let meter = AudioMeter()
    /// Stats lines (each keeps its place; empty or hidden ones only fade).
    @Published var memoryLine = ""
    @Published var returnKeyType: UIReturnKeyType = .default
    /// Only when loading takes noticeably long (a quick load never flashes).
    @Published var showsModelLoading = false
    /// Why the keyboard can't dictate, shown briefly before it switches back.
    @Published var note = ""
    /// iOS warned about memory: shown for a few seconds in the "loading
    /// model" line, never over the memory stats.
    @Published var showsMemoryWarning = false
    private var memoryWarningHide: Task<Void, Never>?
    var hasFullAccess = true

    weak var controller: KeyboardViewController?
    let capture = WebAudioCapture()
    /// One SwiftUI hierarchy per process, moved into every new controller like
    /// the web view: a new `UIHostingController` per show left ~1 MB behind
    /// each time on a device (the footprint grew with every dictation).
    lazy var hosting: UIHostingController<KeyboardView> = {
        let hosting = UIHostingController(rootView: KeyboardView(model: self))
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        // Same top edge as the system keyboard (iPhone 17, iOS 26).
        hosting.view.heightAnchor.constraint(equalToConstant: 209).isActive = true
        return hosting
    }()
    private let transcriber = KeyboardTranscriber()
    private var modelState: ModelState = .notLoaded
    private var memoryTimer: Timer?
    private var returnAfterNote: Task<Void, Never>?
    private let haptics = UIImpactFeedbackGenerator(style: .soft)
    /// Bumped on every show: a transcript finished after the keyboard was
    /// hidden belongs to the previous text field and is dropped.
    private var session = 0

    private enum ModelState { case notLoaded, loading, loaded, failed }

    /// Who records: the app (opened once, then from the background) or the
    /// keyboard itself through the web view, as chosen in the app's settings.
    private enum Backend { case none, app, web }
    private var backend: Backend = .none
    /// The dictation the app is asked to record.
    private var request: String?
    private var isVisible = false
    /// From opening Dictascade until the keyboard is shown again (in between
    /// it disappears, which must not cancel the recording).
    private var openingApp = false
    /// The keyboard was hidden while the app records: cancelled shortly after,
    /// unless the keyboard is shown again.
    private var pendingCancel: Task<Void, Never>?
    private var openedAppAt = Date()
    private var appStartTimeout: Task<Void, Never>?
    private var levelFile: KeyboardLink.LevelFile?
    private var levelTimer: Timer?

    private init() {
        CompiledModelCachePruner.pruneIfBinaryChanged()
        capture.onEvent = { [weak self] event in self?.handle(event) }
        HostApp.install()
        KeyboardLink.observe(KeyboardLink.statusNotification) { [weak self] in
            MainActor.assumeIsolated { self?.appStatusChanged() }
        }
        updateDiagnostics()
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateDiagnostics()
                self?.watchApp()
            }
        }
    }

    deinit { memoryTimer?.invalidate() }

    func receivedMemoryWarning() {
        showsMemoryWarning = true
        memoryWarningHide?.cancel()
        memoryWarningHide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.showsMemoryWarning = false
        }
    }

    /// Every time the keyboard is shown: record right away.
    func appeared() {
        session += 1
        isVisible = true
        returnAfterNote?.cancel()
        note = ""
        haptics.prepare()
        HostApp.refresh()
        // Shown again right after it was hidden (iOS replaces the controller
        // when the host app comes back): the app's recording goes on.
        let resumed = pendingCancel != nil
        pendingCancel?.cancel()
        pendingCancel = nil
        if backend == .app, openingApp || resumed {
            // Back from Dictascade, which opened the microphone.
            if openingApp {
                log.notice("Back from Dictascade \(Int(Date().timeIntervalSince(self.openedAppAt) * 1000)) ms after opening it")
            }
            openingApp = false
            if let status = KeyboardLink.readStatus(), status.isFresh, status.request == request,
               status.phase == .recording {
                if phase.isRecording { startLevel() } else { appStatusChanged() }
                return
            }
            // Still starting: its status or the timeout decides.
            if phase == .starting, appStartTimeout != nil { return }
            phase = .idle
        }
        if phase == .idle { startRecording() }
    }

    /// Switched away or the text field lost focus: drop the recording.
    func disappeared() {
        isVisible = false
        returnAfterNote?.cancel()
        switch backend {
        case .app:
            stopLevel()
            // Dictascade is coming to the front to open the microphone; the
            // recording is picked up when the keyboard is shown again.
            if openingApp { return }
            appStartTimeout?.cancel()
            appStartTimeout = nil
            if phase == .starting || phase.isRecording {
                // Not at once: hide and show come in any order around an app switch.
                pendingCancel = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(700))
                    guard !Task.isCancelled, let self else { return }
                    self.pendingCancel = nil
                    KeyboardLink.post(KeyboardLink.cancelNotification)
                    self.phase = .idle
                }
                return
            }
        case .web:
            if phase == .starting || phase.isRecording { capture.stop() }
        case .none:
            break
        }
        phase = .idle
    }

    private func startRecording() {
        phase = .starting
        appStartTimeout?.cancel()
        appStartTimeout = nil
        // Settings → Dictation Keyboard → Recording; no fallback between the two.
        guard KeyboardLink.RecordingMode.current == .app else {
            startInKeyboard()
            return
        }
        // Without Full Access the keyboard can neither open the app nor write
        // to the App Group.
        guard hasFullAccess else {
            backend = .app
            fail("Turn on Full Access for Dictascade")
            return
        }
        let request = UUID().uuidString
        self.request = request
        backend = .app
        if let status = KeyboardLink.readStatus(), status.isFresh, status.phase != .off {
            // The app's microphone is open: no app switch.
            KeyboardLink.writeRequest(request)
            KeyboardLink.post(KeyboardLink.startNotification)
            waitForApp(seconds: 1.2) { [weak self] in self?.openApp(request: request) }
        } else {
            openApp(request: request)
        }
    }

    /// Dictascade opens the microphone in the foreground and comes straight
    /// back to the host app (which it has to know).
    private func openApp(request: String) {
        Task {
            // The arbiter answers `HostApp.refresh()` within a few ms.
            for _ in 0..<8 where HostApp.bundleID == nil {
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard request == self.request, phase == .starting, isVisible else { return }
            guard let host = HostApp.bundleID, !KeyboardLink.unreturnableHosts.contains(host),
                  let url = KeyboardLink.launchURL(request: request, host: host), let controller
            else {
                // Dictascade couldn't come back here after opening the microphone.
                log.error("Host app unknown or not an app (\(HostApp.bundleID ?? "-", privacy: .public))")
                fail("Dictascade can't record here")
                return
            }
            waitForApp(seconds: 6) { [weak self] in self?.appDidNotStart() }
            openingApp = true
            openedAppAt = Date()
            controller.open(url) { [weak self] opened in
                guard let self, !opened, request == self.request, self.phase == .starting else { return }
                log.error("Dictascade didn't open")
                self.appDidNotStart()
            }
        }
    }

    private func waitForApp(seconds: Double, otherwise: @escaping () -> Void) {
        appStartTimeout?.cancel()
        appStartTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.appStartTimeout = nil
            // Hidden: decided when the keyboard is shown again.
            guard self.phase == .starting, self.backend == .app, self.isVisible else { return }
            otherwise()
        }
    }

    private func appDidNotStart() {
        appStartTimeout?.cancel()
        appStartTimeout = nil
        openingApp = false
        // If the app starts late after all, nobody is waiting for its recording.
        KeyboardLink.post(KeyboardLink.discardNotification)
        guard isVisible else {
            phase = .idle
            return
        }
        fail("Dictascade didn't start")
    }

    /// The keyboard records and transcribes by itself (hidden web view).
    private func startInKeyboard() {
        backend = .web
        request = nil
        phase = .starting
        if KeyboardLink.sequentialModels {
            // Nothing loaded while recording; models loaded earlier (before
            // the setting was turned on) are released now.
            if modelState != .notLoaded {
                modelState = .notLoaded
                Task { await transcriber.releaseAll() }
            }
            guard KeyboardTranscriber.hasSharedModel else {
                fail(Self.reason(for: KeyboardTranscriber.TranscriberError.noSharedModel))
                return
            }
        } else {
            preload()
        }
        if modelState != .failed { capture.start() }
    }

    /// The app wrote a new status (also polled, in case a notification is lost).
    private func appStatusChanged() {
        guard backend == .app, let status = KeyboardLink.readStatus(), status.request == request else { return }
        switch status.phase {
        case .recording:
            guard phase == .starting, isVisible, status.isFresh else { return }
            appStartTimeout?.cancel()
            appStartTimeout = nil
            phase = .recording(since: status.since ?? Date())
            haptics.impactOccurred()
            startLevel()
        case .done:
            guard phase == .transcribing else { return }
            phase = .idle
            if let text = status.text, !text.isEmpty { controller?.insert(text) }
            returnToSystemKeyboard()
        case .failed:
            guard phase != .idle else { return }
            fail(status.error ?? "Recording failed")
        case .off:
            guard phase.isRecording || phase == .transcribing else { return }
            fail("Dictascade stopped recording")
        case .ready, .transcribing:
            break
        }
    }

    /// Every 0.5 s: tells the app the keyboard is still there, notices an app
    /// that died (stale heartbeat).
    private func watchApp() {
        guard backend == .app else { return }
        if phase.isRecording { KeyboardLink.touchKeyboardAlive() }
        guard phase.isRecording || phase == .transcribing else { return }
        if let status = KeyboardLink.readStatus(), status.isFresh {
            appStatusChanged()
        } else {
            fail("Dictascade stopped recording")
        }
    }

    private func startLevel() {
        KeyboardLink.touchKeyboardAlive()
        if levelFile == nil { levelFile = KeyboardLink.LevelFile(writing: false) }
        levelTimer?.invalidate()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.meter.level = self.levelFile?.read() ?? 0
            }
        }
    }

    private func stopLevel() {
        levelTimer?.invalidate()
        levelTimer = nil
        meter.level = 0
    }

    /// The whole keyboard is the stop button while recording (only then).
    func stop() {
        guard phase.isRecording else { return }
        haptics.impactOccurred()
        if backend == .app {
            stopLevel()
            phase = .transcribing
            KeyboardLink.post(KeyboardLink.stopNotification)
        } else {
            capture.stop()
        }
    }

    /// Discards the recording and goes back to the system keyboard.
    func cancel() {
        abandon(discard: true)
        phase = .idle
        returnToSystemKeyboard()
    }

    /// Stops whoever is recording, without a transcript.
    private func abandon(discard: Bool = false) {
        switch backend {
        case .app:
            appStartTimeout?.cancel()
            appStartTimeout = nil
            pendingCancel?.cancel()
            pendingCancel = nil
            openingApp = false
            if phase == .starting || phase.isRecording {
                // ✕ deletes the recording; otherwise the app keeps it in History.
                KeyboardLink.post(discard ? KeyboardLink.discardNotification : KeyboardLink.cancelNotification)
            }
            stopLevel()
        case .web:
            if phase == .starting || phase.isRecording { capture.stop() }
        case .none:
            break
        }
    }

    func returnToSystemKeyboard() {
        returnAfterNote?.cancel()
        controller?.advanceToNextInputMode()
    }

    /// Shows why dictation can't go on, then switches back to the system
    /// keyboard, so a broken setup never keeps the keyboard recording.
    private func fail(_ reason: String) {
        log.error("Keyboard: \(reason, privacy: .public)")
        abandon()
        phase = .idle
        note = reason
        returnAfterNote?.cancel()
        returnAfterNote = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, self.phase == .idle else { return }
            self.returnToSystemKeyboard()
        }
    }

    private func preload() {
        guard modelState == .notLoaded || modelState == .failed else { return }
        modelState = .loading
        let reveal = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.showsModelLoading = true
        }
        Task {
            do {
                _ = try await transcriber.load()
                modelState = .loaded
            } catch {
                modelState = .failed
                fail(Self.reason(for: error))
            }
            reveal.cancel()
            showsModelLoading = false
        }
    }

    private func handle(_ event: WebAudioCapture.Event) {
        guard backend == .web else {
            if case .started = event { capture.stop() }
            return
        }
        switch event {
        case .started:
            // Cancelled while the microphone was opening.
            guard phase == .starting else {
                capture.stop()
                return
            }
            phase = .recording(since: Date())
            haptics.impactOccurred()
        case .level(let value):
            meter.level = value
        case .failed(let message):
            fail(microphoneReason(message))
        case .stopped:
            meter.level = 0
            guard phase.isRecording else { return }
            transcribe(capture.samples)
        }
    }

    private func transcribe(_ samples: [Float]) {
        let seconds = Double(samples.count) / 16_000
        guard seconds >= 0.3 else {
            phase = .idle
            returnToSystemKeyboard()
            return
        }
        phase = .transcribing
        let start = Date()
        let session = session
        let sequential = KeyboardLink.sequentialModels
        Task {
            do {
                let text = try await transcriber.transcribe(samples, sequential: sequential)
                guard session == self.session else {
                    log.notice("Transcript dropped: the keyboard was hidden")
                    return
                }
                let elapsed = Date().timeIntervalSince(start)
                log.notice("Transcribed \(String(format: "%.1f", seconds)) s in \(String(format: "%.2f", elapsed)) s, footprint \(MemoryFootprint.megabytes) MB")
                phase = .idle
                if !text.isEmpty { controller?.insert(text) }
                returnToSystemKeyboard()
            } catch {
                if error is KeyboardTranscriber.TranscriberError { modelState = .failed }
                guard session == self.session else { return }
                fail(Self.reason(for: error))
            }
            updateDiagnostics()
        }
    }

    /// Short, actionable reasons (the web page reports DOMException names).
    private func microphoneReason(_ message: String) -> String {
        if message.hasPrefix("NotAllowedError") {
            return hasFullAccess ? "Microphone access is off for Dictascade" : "Turn on Full Access for Dictascade"
        }
        if message.hasPrefix("NotFoundError") { return "No microphone available" }
        if message.hasPrefix("NotReadableError") { return "Microphone is busy" }
        return "Microphone didn't start"
    }

    private static func reason(for error: Error) -> String {
        if error is KeyboardTranscriber.TranscriberError {
            return "Open Dictascade once to set up the model"
        }
        return "Transcription failed"
    }

    private func updateDiagnostics() {
        var parts = ["\(MemoryFootprint.megabytes) MB"]
        // 0 in the simulator (no limit).
        if MemoryFootprint.availableMegabytes > 0 { parts.append("\(MemoryFootprint.availableMegabytes) MB free") }
        memoryLine = parts.joined(separator: " · ")
    }
}

extension KeyboardModel.Phase {
    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel

    static let red = Color(red: 1, green: 0.23, blue: 0.19)
    private let mainSize: CGFloat = 92
    /// Width of the timer slot left of the button.
    private let sideSlot: CGFloat = 48
    @State private var dynamics = VoiceDynamics()

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let center = CGPoint(x: width / 2, y: Self.buttonCenterY)
            let side = mainSize / 2 + 16 + sideSlot / 2
            let keys = NativeKeyRow(width: width, height: geometry.size.height)
            ZStack {
                // Per frame: the glow and the button follow the voice.
                TimelineView(.animation) { timeline in
                    let d = dynamics.step(to: timeline.date, phase: model.phase, meter: model.meter)
                    ZStack {
                        VoiceGlow(dynamics: d)
                            .allowsHitTesting(false)
                        mainButton(dynamics: d)
                    }
                    .position(center)
                }
                timer
                    .frame(width: sideSlot + 24)
                    .position(x: center.x - side, y: center.y)

                header
                    .frame(width: width - 32)
                    .position(x: width / 2, y: 22)

                key(frame: keys.cancel, label: {
                    Image(systemName: "xmark").font(.system(size: 18, weight: .medium))
                }, action: model.cancel)
                    .accessibilityLabel("Cancel")
                key(frame: keys.space, label: { Color.clear }, action: { controller?.type(" ") })
                    .accessibilityLabel("Space")
                key(frame: keys.returnKey, label: { returnLabel }, action: { controller?.type("\n") })
                    .accessibilityLabel("Return")
            }
        }
        .animation(.smooth(duration: 0.45), value: model.phase)
        .animation(.smooth(duration: 0.3), value: model.note)
        .animation(.smooth(duration: 0.3), value: model.memoryLine)
        .animation(.smooth(duration: 0.4), value: model.showsModelLoading)
        .animation(.smooth(duration: 0.4), value: model.showsMemoryWarning)
        // While recording the whole keyboard stops it (buttons take precedence).
        // Fully transparent pixels of a keyboard get no touches.
        .background(Color.black.opacity(0.001))
        .contentShape(.rect)
        .onTapGesture {
            if model.phase.isRecording { model.stop() }
        }
    }

    private var controller: KeyboardViewController? { model.controller }

    /// Between the stats and the key row.
    private static let buttonCenterY: CGFloat = 98

    /// Stats, or why dictation can't go on (in their place).
    private var header: some View {
        ZStack {
            VStack(spacing: 1) {
                ZStack {
                    statLine("loading model", visible: model.showsModelLoading)
                    statLine("memory warning", visible: model.showsMemoryWarning && !model.showsModelLoading,
                             style: Color.orange.opacity(0.55))
                }
                statLine(model.memoryLine, visible: true)
            }
            .opacity(model.note.isEmpty ? 1 : 0)
            Text(model.note)
                .font(.footnote)
                .foregroundStyle(.orange.opacity(0.9))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .opacity(model.note.isEmpty ? 0 : 1)
        }
    }

    @ViewBuilder
    private var timer: some View {
        if case .recording(let since) = model.phase {
            Text(timerInterval: since...Date.distantFuture, countsDown: false)
                .font(.footnote.weight(.light).monospacedDigit())
                .foregroundStyle(Color.primary.opacity(0.4))
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
        }
    }

    /// A glass key at the native key's place.
    private func key<Label: View>(frame: CGRect, @ViewBuilder label: () -> Label, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            label()
                .frame(width: frame.width, height: frame.height)
                .contentShape(.rect(cornerRadius: NativeKeyRow.cornerRadius))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: NativeKeyRow.cornerRadius, style: .continuous))
        .position(x: frame.midX, y: frame.midY)
    }

    /// Like the system keyboard: an icon for return and search, a word otherwise.
    @ViewBuilder
    private var returnLabel: some View {
        switch model.returnKeyType {
        case .search, .google, .yahoo:
            Image(systemName: "magnifyingglass").font(.system(size: 20, weight: .medium))
        case .go, .route: Text("go").font(.system(size: 18))
        case .send: Text("send").font(.system(size: 18))
        case .done: Text("done").font(.system(size: 18))
        case .next: Text("next").font(.system(size: 18))
        case .join: Text("join").font(.system(size: 18))
        case .continue: Text("continue").font(.system(size: 18))
        default:
            Image(systemName: "return").font(.system(size: 20, weight: .medium))
        }
    }

    /// Red Liquid Glass; while recording it swells slightly with the voice and
    /// its rim catches the light. Neutral glass with a spinner while starting
    /// (microphone, model on the first start) and transcribing.
    private func mainButton(dynamics d: VoiceDynamics.Snapshot) -> some View {
        Button {
            model.stop()
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.white)
                    .frame(width: 26, height: 26)
                    .scaleEffect(showsStop ? 1 : 0.4)
                    .opacity(showsStop ? 1 : 0)
                if showsSpinner {
                    RingSpinner(time: d.time)
                        .frame(width: 34, height: 34)
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }
            .frame(width: mainSize, height: mainSize)
            .contentShape(.circle)
        }
        .buttonStyle(PressScaleStyle())
        .glassEffect(.regular.tint(Self.red.opacity(tintOpacity)).interactive(), in: .circle)
        .overlay {
            Circle()
                .strokeBorder(.white.opacity(d.recording * (0.04 + d.level * 0.45)), lineWidth: 1 + d.level * 1.5)
                .allowsHitTesting(false)
        }
        .scaleEffect(1 + d.recording * d.level * 0.1)
        .disabled(!model.phase.isRecording)
        .accessibilityLabel(model.phase.isRecording ? "Stop" : "Loading")
    }

    /// Reserves its line even when hidden, so the others never move.
    private func statLine(_ text: String, visible: Bool, style: Color = .primary.opacity(0.22)) -> some View {
        Text(text.isEmpty ? " " : text)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(style)
            .lineLimit(1)
            .contentTransition(.numericText())
            .opacity(visible ? 1 : 0)
    }

    private var showsStop: Bool { model.phase.isRecording }
    /// Waiting for the microphone (and the model on the first start) or the
    /// transcript; idle only for a moment before the recording starts, or
    /// with an error (then no spinner).
    private var showsSpinner: Bool {
        switch model.phase {
        case .starting, .transcribing: true
        case .idle: model.note.isEmpty
        case .recording: false
        }
    }

    private var tintOpacity: Double {
        switch model.phase {
        case .idle, .starting, .transcribing: 0
        case .recording: 0.9
        }
    }
}

/// A round spinner: an arc on a faint track that turns and stretches,
/// driven by the per-frame clock (no repeating animation to restart).
private struct RingSpinner: View {
    let time: Double

    var body: some View {
        let stretch = 0.5 - 0.5 * cos(time * 2.6)
        let length = 0.12 + 0.5 * stretch
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.12), lineWidth: 3)
            Circle()
                .trim(from: 0, to: length)
                .stroke(Color.primary.opacity(0.85), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.radians(time * 5.2 + stretch * 1.6))
        }
    }
}

private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.smooth(duration: 0.2), value: configuration.isPressed)
    }
}

/// Space and return of the system keyboard's bottom row, measured on iOS 26
/// (iPhone 17, 402 pt: space x 105.3–296.7, return 302.7–395.7, keys 42.7 pt
/// tall), scaled to the width. The native row ends 3.7 pt below the area a
/// custom keyboard can draw in (the system clips anything past it), so our
/// full-height keys sit on the bottom edge, 3.7 pt above the native ones.
struct NativeKeyRow {
    static let cornerRadius: CGFloat = 8.5
    let space: CGRect
    let returnKey: CGRect
    /// Cancel, mirroring return on the left (where the native 123/emoji keys are).
    let cancel: CGRect

    init(width: CGFloat, height: CGFloat) {
        let scale = width / 402
        let keyHeight: CGFloat = 42.7
        let top = height - keyHeight
        space = CGRect(x: 105.3 * scale, y: top, width: 191.4 * scale, height: keyHeight)
        returnKey = CGRect(x: 302.7 * scale, y: top, width: 93 * scale, height: keyHeight)
        cancel = CGRect(x: width - returnKey.maxX, y: top, width: returnKey.width, height: keyHeight)
    }
}

/// Latest microphone loudness (0…1), from the capture page.
final class AudioMeter {
    var level: Float = 0
}

/// Soft light under the glass button: grows and brightens with the voice,
/// a faint ember when quiet, a calm neutral glow while starting or transcribing.
private struct VoiceGlow: View {
    let dynamics: VoiceDynamics.Snapshot
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let d = dynamics
        let breathe = 0.5 + 0.5 * sin(d.time * 1.8)
        let red = KeyboardView.red
        let pink = Color(red: 1, green: 0.18, blue: 0.33)
        let neutral: Color = colorScheme == .dark ? .white : .black
        ZStack {
            // The system clips the keyboard at its top edge, 98 pt above the
            // button's center, and the glow reaches ~96 pt at scale 1: it
            // grows sideways with the voice, upward only up to that edge.
            let base = (d.starting + d.transcribing) * 0.9 + d.idle * 0.6
            glow([red.opacity(0.95), pink.opacity(0.55), red.opacity(0)])
                .scaleEffect(
                    x: base + d.recording * (0.8 + 1.0 * d.level),
                    y: base + d.recording * (0.8 + 0.2 * d.level))
                .opacity(d.recording * (0.2 + 0.75 * d.level))
            glow([neutral.opacity(0.5), neutral.opacity(0.2), neutral.opacity(0)])
                .scaleEffect(0.85 + 0.15 * breathe)
                .opacity((d.starting + d.transcribing) * (0.12 + 0.1 * breathe))
        }
    }

    private func glow(_ colors: [Color]) -> some View {
        Circle()
            .fill(RadialGradient(
                gradient: Gradient(stops: [
                    .init(color: colors[0], location: 0),
                    .init(color: colors[1], location: 0.35),
                    .init(color: colors[2], location: 0.7),
                ]),
                center: .center, startRadius: 0, endRadius: 86))
            .frame(width: 172, height: 172)
            .blur(radius: 18)
    }
}

/// Per-frame eased state: phase weights (~0.3 s cross-fade, so phase changes
/// never snap) and loudness with a fast attack and slower release.
private final class VoiceDynamics {
    struct Snapshot {
        var starting = 0.0, recording = 0.0, transcribing = 0.0
        var level = 0.0
        var time = 0.0
        var idle: Double { max(0, 1 - starting - recording - transcribing) }
    }

    private var state = Snapshot()
    private var last: Date?

    func step(to date: Date, phase: KeyboardModel.Phase, meter: AudioMeter) -> Snapshot {
        let dt = min(1.0 / 20, last.map { date.timeIntervalSince($0) } ?? 0)
        last = date
        let k = 1 - exp(-dt * 8)
        state.starting += ((phase == .starting ? 1 : 0) - state.starting) * k
        state.recording += ((phase.isRecording ? 1 : 0) - state.recording) * k
        state.transcribing += ((phase == .transcribing ? 1 : 0) - state.transcribing) * k
        state.time += dt

        let target = phase.isRecording ? Double(meter.level) : 0
        let rate = target > state.level ? 30.0 : 7.0
        state.level += (target - state.level) * (1 - exp(-dt * rate))
        return state
    }
}
