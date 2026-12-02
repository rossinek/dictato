import os
import SwiftUI
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "Keyboard")

/// Prototype dictation keyboard: records through a hidden web view and
/// transcribes with Parakeet inside the extension, then inserts at the cursor.
/// Typing and corrections happen on the system keyboard (globe / ABC).
final class KeyboardViewController: UIInputViewController {
    private let model = KeyboardModel()
    private var hosting: UIHostingController<KeyboardView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        model.controller = self

        // The capture web view has to live in the keyboard's window.
        let webView = model.capture.webView
        webView.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        view.addSubview(webView)

        let hosting = UIHostingController(rootView: KeyboardView(model: model))
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(hosting)
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.heightAnchor.constraint(equalToConstant: 250),
        ])
        hosting.didMove(toParent: self)
        self.hosting = hosting
        view.bringSubviewToFront(webView)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        model.hasFullAccess = hasFullAccess
        model.preload()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        model.cancel()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        log.error("Memory warning, footprint \(MemoryFootprint.megabytes) MB, available \(MemoryFootprint.availableMegabytes) MB")
        model.note = "Memory warning (\(MemoryFootprint.megabytes) MB)"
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
    enum Phase: Equatable {
        case idle
        case starting
        case recording(since: Date)
        case transcribing
    }

    @Published var phase: Phase = .idle
    @Published var level: Float = 0
    @Published var modelStatus = "Model not loaded"
    @Published var memory = ""
    @Published var note = ""
    @Published var hasFullAccess = true

    weak var controller: KeyboardViewController?
    let capture = WebAudioCapture()
    private let transcriber = KeyboardTranscriber()
    private var memoryTimer: Timer?

    init() {
        capture.onEvent = { [weak self] event in self?.handle(event) }
        updateMemory()
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateMemory() }
        }
    }

    deinit { memoryTimer?.invalidate() }

    func preload() {
        guard modelStatus != "Model ready" else { return }
        modelStatus = "Loading model…"
        let start = Date()
        Task {
            do {
                _ = try await transcriber.load()
                modelStatus = "Model ready (\(String(format: "%.1f", Date().timeIntervalSince(start))) s)"
            } catch {
                modelStatus = error.localizedDescription
            }
        }
    }

    func toggle() {
        switch phase {
        case .idle:
            // Reported only: the simulator says false even with Full Access on.
            note = hasFullAccess ? "" : "Full Access is off"
            phase = .starting
            capture.start()
        case .starting:
            capture.stop()
            phase = .idle
        case .recording:
            capture.stop()
        case .transcribing:
            break
        }
    }

    func cancel() {
        if phase == .starting || phase.isRecording {
            capture.stop()
            phase = .idle
        }
    }

    private func handle(_ event: WebAudioCapture.Event) {
        switch event {
        case .started(let rate, let latency):
            // Cancelled while the microphone was opening.
            guard phase == .starting else {
                capture.stop()
                return
            }
            phase = .recording(since: Date())
            note = "Mic \(Int(rate)) Hz, started in \(Int(latency * 1000)) ms"
        case .level(let value):
            level = value
        case .failed(let message):
            phase = .idle
            note = "Mic failed: \(message)"
        case .stopped:
            level = 0
            guard phase != .idle else { return }
            transcribe(capture.samples)
        }
    }

    private func transcribe(_ samples: [Float]) {
        let seconds = Double(samples.count) / 16_000
        guard seconds >= 0.3 else {
            phase = .idle
            note = "Too short"
            return
        }
        phase = .transcribing
        let start = Date()
        Task {
            do {
                let text = try await transcriber.transcribe(samples)
                let elapsed = Date().timeIntervalSince(start)
                log.notice("Transcribed \(String(format: "%.1f", seconds)) s in \(String(format: "%.2f", elapsed)) s, footprint \(MemoryFootprint.megabytes) MB")
                note = String(format: "%.1f s of audio in %.2f s", seconds, elapsed)
                modelStatus = "Model ready"
                if !text.isEmpty { controller?.insert(text) }
            } catch {
                note = "Transcription failed: \(error.localizedDescription)"
            }
            phase = .idle
        }
    }

    private func updateMemory() {
        memory = "\(MemoryFootprint.megabytes) MB used · \(MemoryFootprint.availableMegabytes) MB left"
    }

    // MARK: - Keys

    func deleteBackward() { controller?.textDocumentProxy.deleteBackward() }
    func space() { controller?.textDocumentProxy.insertText(" ") }
    func newline() { controller?.textDocumentProxy.insertText("\n") }
    func nextKeyboard() { controller?.advanceToNextInputMode() }
}

private extension KeyboardModel.Phase {
    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel

    var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 2) {
                Text(model.modelStatus)
                Text(model.memory).monospacedDigit()
                if !model.note.isEmpty {
                    Text(model.note).foregroundStyle(.orange)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity)

            micButton
                .frame(maxHeight: .infinity)

            HStack(spacing: 8) {
                key(systemImage: "globe", action: model.nextKeyboard)
                key(title: "ABC", action: model.nextKeyboard)
                key(title: "space", action: model.space)
                    .frame(maxWidth: .infinity)
                key(systemImage: "delete.left", action: model.deleteBackward)
                key(systemImage: "return", action: model.newline)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    private var micButton: some View {
        Button(action: model.toggle) {
            ZStack {
                Circle()
                    .fill(fill)
                    .frame(width: 92, height: 92)
                    .scaleEffect(model.phase.isRecording ? 1 + CGFloat(min(model.level * 4, 0.25)) : 1)
                    .animation(.easeOut(duration: 0.1), value: model.level)
                switch model.phase {
                case .idle:
                    Image(systemName: "mic.fill").font(.system(size: 34, weight: .semibold))
                case .starting:
                    ProgressView().tint(.white)
                case .recording(let since):
                    VStack(spacing: 2) {
                        Image(systemName: "stop.fill").font(.system(size: 26, weight: .semibold))
                        Text(timerInterval: since...Date.distantFuture, countsDown: false)
                            .font(.caption2.monospacedDigit())
                    }
                case .transcribing:
                    ProgressView().tint(.white)
                }
            }
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .disabled(model.phase == .transcribing)
    }

    private var fill: Color {
        switch model.phase {
        case .recording, .starting: .red
        case .transcribing: .gray
        case .idle: .accentColor
        }
    }

    private func key(title: String? = nil, systemImage: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let title { Text(title).font(.callout) } else if let systemImage { Image(systemName: systemImage) }
            }
            .frame(minWidth: 44, minHeight: 42)
            .padding(.horizontal, 4)
            .background(Color(uiColor: .secondarySystemFill), in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}
