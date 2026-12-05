import ActivityKit
import AVFoundation
import FluidAudio
import Foundation
import os
import SwiftUI
import UIKit

private let log = Logger(subsystem: "com.dictascade.app", category: "AppState")

enum DeepLink: Equatable {
    case record(mode: String?)
}

@MainActor
class AppState: ObservableObject {
    static let shared = AppState()

    @Published var isRecording = false
    @Published var isPaused = false
    @Published var isTranscribing = false
    @Published var isModelLoaded = false
    @Published var modelLoadingProgress: String = "Starting..."
    @Published var modelLoadingFraction: Double = 0
    @Published var modelLoadingPhase: ModelLoadingPhase = .idle

    enum ModelLoadingPhase: Equatable {
        case idle
        case listing
        case downloading(completedFiles: Int, totalFiles: Int)
        case compiling(modelName: String)
        case loading(modelName: String)
        case initializing
        case ready
        case failed
    }

    // Tracks whether we've finished the initial bulk download (23 files)
    // so we can distinguish "compiling" (first pass) from "loading" (second pass)
    private var bulkDownloadDone = false
    private var compiledModels: Set<String> = []
    // Model names and their weights for progress calculation
    // Encoder is ~16s, others are <200ms — weight accordingly
    private static let modelWeights: [(name: String, weight: Double)] = [
        ("Preprocessor.mlmodelc", 0.02),
        ("Encoder.mlmodelc", 0.90),
        ("Decoder.mlmodelc", 0.02),
        ("JointDecision.mlmodelc", 0.02),
    ]
    // We don't know total weight up front; vocab loading has no callback
    @Published var transcriptionHistory: [Transcription] = []
    @Published var modes: [TranscriptionMode] = []
    @Published var selectedModeIndex: Int = 0
    @Published var isPostProcessing = false
    @Published var isError = false
    @Published var reTranscribingID: UUID?
    @Published var isFileTranscribing = false
    @Published var lastTranscriptionResult: Transcription?
    @Published var failedRecordingURL: URL?
    @Published var pendingDeepLink: DeepLink?
    /// Microphone levels for the waveform (not published per buffer).
    let audioLevelMeter = AudioLevelMeter()
    @Published var recordings: [Recording] = []
    @Published var activeRecordingID: UUID? {
        didSet {
            if activeRecordingID == nil {
                HeadsetStopControl.shared.deactivate()
                VolumeButtonStopControl.shared.deactivate()
            }
        }
    }
    /// Recording whose details sheet is shown (after an in-app stop without transcription, or from history).
    @Published var presentedRecordingID: UUID?
    @Published var transcribingRecordingID: UUID?
    /// Recording whose transcription failed (offered for sharing in the error state).
    var failedRecordingID: UUID?

    var selectedMode: TranscriptionMode {
        modes[min(selectedModeIndex, modes.count - 1)]
    }

    var asrManager: AsrManager?
    /// The Parakeet model `asrManager` was loaded with.
    var loadedParakeetModel: ParakeetModel?
    private var ctcModels: CtcModels?
    // Vocabulary rescoring after transcription (as on macOS).
    private var ctcSpotter: CtcKeywordSpotter?
    private var vocabularyRescorer: VocabularyRescorer?
    private var customVocabularyContext: CustomVocabularyContext?
    var transcriptionTask: Task<Void, Never>?
    var recordingActivity: Activity<RecordingAttributes>?
    let recorder = BackgroundRecorder()
    /// See AppState+BackgroundExit.swift.
    var backgroundExitTask: Task<Void, Never>?
    var intentsInProgress = 0
    /// See AppState+AutoTranscription.swift.
    var autoTranscriptions: [UUID: Task<Transcription?, Never>] = [:]
    var asrInitialization: Task<Void, Never>?
    /// See AppState+HistoryRetention.swift.
    var historyRetentionTask: Task<Void, Never>?
    @Published var selectedTab = 0

    private let modeSync = ModeSync.shared

    private init() {
        log.notice("AppState initialized (prewarm: \(ProcessInfo.processInfo.environment["ActivePrewarm"] ?? "-", privacy: .public), app state \(UIApplication.shared.applicationState.rawValue), protected data \(UIApplication.shared.isProtectedDataAvailable))")
        // Before any model loads (all go through AppState).
        CompiledModelCachePruner.pruneIfBinaryChanged()
        loadModes()
        setupModeSync()
        loadHistory()
        loadRecordings()
        recoverInterruptedRecordings()
        cleanupOldRecordings()
        applyHistoryRetention()
        observeActivationForHistoryRetention()
        setupRecorderCallbacks()
        observeBackgroundExit()
        KeyboardDictation.shared.observeKeyboard()
    }

    private func setupModeSync() {
        modeSync.onRemoteChange = { [weak self] sharedModes in
            guard let self else { return }
            // Accept remote as truth
            self.modes = self.modeSync.toLocalModes(sharedModes)
            self.saveModesLocal()
            // Do NOT push back — avoid ping-pong
            if self.selectedModeIndex >= self.modes.count {
                self.selectedModeIndex = max(0, self.modes.count - 1)
            }
            if self.modes.isEmpty {
                self.modes.append(TranscriptionMode.default)
                self.saveModesLocal()
                self.modeSync.pushModes(self.modes)
            }
        }

        modeSync.onVocabularyChange = { [weak self] remoteVocab in
            guard let self else { return }
            UserDefaults.standard.set(remoteVocab, forKey: "vocabulary")
            self.configureVocabulary(remoteVocab)
        }

        // Initial sync
        if let remote = modeSync.fetchRemote() {
            if remote.deviceID != modeSync.deviceID {
                // Accept remote modes
                modes = modeSync.toLocalModes(remote.modes)
                saveModesLocal()
                if selectedModeIndex >= modes.count {
                    selectedModeIndex = max(0, modes.count - 1)
                }
            }
            // If own device: no-op, already up to date
        } else {
            // No remote data — push local modes
            modeSync.pushModes(modes)
        }

        if modes.isEmpty {
            modes.append(TranscriptionMode.default)
            saveModes()
        }

        // Initial vocabulary sync
        if let remoteVocab = modeSync.fetchRemoteVocabulary() {
            let localVocab = UserDefaults.standard.string(forKey: "vocabulary") ?? ""
            if localVocab.isEmpty && !remoteVocab.isEmpty {
                UserDefaults.standard.set(remoteVocab, forKey: "vocabulary")
            } else if !localVocab.isEmpty {
                modeSync.pushVocabulary(localVocab)
            }
        } else {
            let localVocab = UserDefaults.standard.string(forKey: "vocabulary") ?? ""
            if !localVocab.isEmpty {
                modeSync.pushVocabulary(localVocab)
            }
        }

        modeSync.start()
    }

    /// For SwiftUI previews only
    static func preview(
        isModelLoaded: Bool = true,
        isRecording: Bool = false,
        isPaused: Bool = false,
        isTranscribing: Bool = false,
        isPostProcessing: Bool = false,
        isError: Bool = false,
        loadingPhase: ModelLoadingPhase? = nil,
        loadingFraction: Double = 0,
        loadingProgress: String? = nil
    ) -> AppState {
        let state = AppState()
        state.isModelLoaded = isModelLoaded
        if let loadingPhase {
            state.modelLoadingPhase = loadingPhase
            state.modelLoadingFraction = loadingFraction
            state.modelLoadingProgress = loadingProgress ?? "Loading..."
        }
        state.isRecording = isRecording
        state.isPaused = isPaused
        state.isTranscribing = isTranscribing
        state.isPostProcessing = isPostProcessing
        state.isError = isError
        state.modes = [TranscriptionMode.default, TranscriptionMode(id: UUID(), name: "Email", language: "en", prompt: "Fix grammar")]
        state.transcriptionHistory = [
            Transcription(text: "Hey, remind me to pick up groceries on the way home tonight. Also, can you check if the dry cleaning is ready?", postProcessedText: "Remind me to pick up groceries on the way home tonight. Also, check if the dry cleaning is ready.", modeName: "Default"),
            {
                let fileName = "preview-audio.wav"
                let url = state.recordingsDirectoryURL.appendingPathComponent(fileName)
                if !FileManager.default.fileExists(atPath: url.path) {
                    // Create a tiny valid WAV so audioFileURL(for:) finds it
                    let header = Data([
                        0x52,0x49,0x46,0x46, 0x24,0x00,0x00,0x00, 0x57,0x41,0x56,0x45,
                        0x66,0x6D,0x74,0x20, 0x10,0x00,0x00,0x00, 0x01,0x00,0x01,0x00,
                        0x80,0x3E,0x00,0x00, 0x00,0x7D,0x00,0x00, 0x02,0x00,0x10,0x00,
                        0x64,0x61,0x74,0x61, 0x00,0x00,0x00,0x00,
                    ])
                    try? header.write(to: url)
                }
                return Transcription(text: "The quick brown fox jumps over the lazy dog. This is a test of the transcription system.", modeName: "Email", audioFileName: fileName)
            }(),
            Transcription(text: "Meeting notes from today: we discussed the Q2 roadmap and agreed to prioritize the mobile app launch.", postProcessedText: nil, modeName: "Default"),
        ]
        return state
    }

    func selectMode(index: Int) {
        guard index >= 0, index < modes.count else { return }
        selectedModeIndex = index
        UserDefaults.standard.set(modes[index].id.uuidString, forKey: "selectedModeID")
        log.info("Selected mode: \(self.modes[index].name)")
    }

    func requestPermissions() async {
        log.info("Checking permissions...")
        let micGranted = await PermissionsService.requestMicrophoneAccess()
        log.info("Microphone access: \(micGranted)")
    }

    func initializeASR() async {
        let startTime = Date.now
        log.info("Starting FluidAudio initialization")

        // Request background execution time so download/compile continues if app is backgrounded
        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        backgroundTaskID = await UIApplication.shared.beginBackgroundTask {
            log.warning("Background time expired during model initialization")
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
        defer {
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
            }
        }

        // Progress layout: download=40%, compile=40%, load=15%, init=5%
        let downloadWeight = 0.40
        let compileWeight = 0.40
        let loadWeight = 0.15

        bulkDownloadDone = false
        compiledModels = []

        do {
            modelLoadingProgress = "Checking models..."
            modelLoadingPhase = .listing
            modelLoadingFraction = 0
            log.info("Phase: checking models")

            let parakeetModel = ParakeetModel.selected
            log.notice("Loading \(parakeetModel.title, privacy: .public)")
            let models = try await AsrModels.downloadAndLoad(version: parakeetModel.asrVersion) { [weak self] progress in
                Task { @MainActor in
                    guard let self else { return }

                    switch progress.phase {
                    case .listing:
                        self.modelLoadingPhase = .listing
                        self.modelLoadingProgress = "Listing model files..."
                        self.modelLoadingFraction = 0
                        log.info("Phase: listing files")

                    case .downloading(let completed, let total):
                        // Skip spurious 0/0 cache-check callbacks
                        guard total > 0 else { return }
                        self.bulkDownloadDone = true
                        let fileFraction = Double(completed) / Double(total)
                        self.modelLoadingFraction = fileFraction * downloadWeight
                        self.modelLoadingPhase = .downloading(completedFiles: completed, totalFiles: total)
                        self.modelLoadingProgress = "Downloading \(completed) of \(total) files..."
                        log.info("Phase: downloading \(completed)/\(total) (\(String(format: "%.1f%%", self.modelLoadingFraction * 100)))")

                    case .compiling(let modelName):
                        // Empty name = completion signal, ignore
                        guard !modelName.isEmpty else { return }

                        if self.compiledModels.contains(modelName) {
                            // Second pass = loading from cache
                            let loadedWeight = Self.modelWeights
                                .filter { self.compiledModels.contains($0.name) }
                                .map(\.weight).reduce(0, +)
                            // We're currently loading this one, so count prior ones as done
                            let priorWeight = Self.modelWeights
                                .prefix(while: { $0.name != modelName })
                                .filter { self.compiledModels.contains($0.name) }
                                .map(\.weight).reduce(0, +)
                            let loadFraction = loadedWeight > 0 ? priorWeight / loadedWeight : 0
                            self.modelLoadingFraction = downloadWeight + compileWeight + loadFraction * loadWeight
                            self.modelLoadingPhase = .loading(modelName: modelName)
                            let shortName = modelName.replacingOccurrences(of: ".mlmodelc", with: "")
                            self.modelLoadingProgress = "Loading \(shortName)..."
                            log.info("Phase: loading \(modelName) (\(String(format: "%.0f%%", self.modelLoadingFraction * 100)))")
                        } else {
                            // First pass = actual compilation
                            self.compiledModels.insert(modelName)
                            let compiledWeight = Self.modelWeights
                                .filter { self.compiledModels.contains($0.name) }
                                .map(\.weight).reduce(0, +)
                            // compiledWeight is normalized to ~0.96 (sum of known models)
                            let totalCompileWeight = Self.modelWeights.map(\.weight).reduce(0, +)
                            let compileFraction = totalCompileWeight > 0 ? compiledWeight / totalCompileWeight : 0
                            self.modelLoadingFraction = downloadWeight + compileFraction * compileWeight
                            self.modelLoadingPhase = .compiling(modelName: modelName)
                            let shortName = modelName.replacingOccurrences(of: ".mlmodelc", with: "")
                            self.modelLoadingProgress = "Compiling \(shortName)..."
                            log.info("Phase: compiling \(modelName) (\(String(format: "%.0f%%", self.modelLoadingFraction * 100)))")
                        }
                    }
                }
            }

            modelLoadingPhase = .initializing
            modelLoadingProgress = "Booting ASR engine..."
            modelLoadingFraction = downloadWeight + compileWeight + loadWeight
            log.info("Phase: initializing ASR manager (\(String(format: "%.0f%%", self.modelLoadingFraction * 100)))")

            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)

            self.asrManager = manager
            self.loadedParakeetModel = parakeetModel
            Task { await KeyboardModelSharing.share(parakeetModel) }

            // Apply vocabulary boosting if configured
            let vocab = UserDefaults.standard.string(forKey: "vocabulary") ?? ""
            if !vocab.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                configureVocabulary(vocab)
            }

            let loadDuration = Date.now.timeIntervalSince(startTime)

            if loadDuration > 5 {
                // Show celebration only after a meaningful loading process
                modelLoadingFraction = 1.0
                modelLoadingPhase = .ready
                modelLoadingProgress = "Ready"
                log.info("Phase: ready — model loaded successfully (took \(String(format: "%.1f", loadDuration))s, showing celebration)")
                try? await Task.sleep(for: .seconds(2.0))
            } else {
                log.info("Phase: ready — model loaded quickly (\(String(format: "%.1f", loadDuration))s, skipping celebration)")
            }
            isModelLoaded = true
        } catch {
            modelLoadingPhase = .failed
            modelLoadingProgress = "Model failed: \(error.localizedDescription)"
            log.error("FluidAudio init failed: \(error)")
        }
    }

    /// Settings → Transcription Model: loads the chosen model once nothing is
    /// loading or transcribing (downloading it first if needed).
    func selectParakeetModel(_ model: ParakeetModel) {
        guard model != ParakeetModel.selected else { return }
        ParakeetModel.selected = model
        Task { await reloadASRIfModelChanged() }
    }

    private func reloadASRIfModelChanged() async {
        await asrInitialization?.value
        while transcribingRecordingID != nil || isTranscribing || reTranscribingID != nil || isFileTranscribing {
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard let loaded = loadedParakeetModel, loaded != ParakeetModel.selected else {
            // Nothing loaded yet: the next load uses the selected model.
            return
        }
        log.notice("Switching from \(loaded.title, privacy: .public) to \(ParakeetModel.selected.title, privacy: .public)")
        if let asrManager { await asrManager.cleanup() }
        asrManager = nil
        loadedParakeetModel = nil
        isModelLoaded = false
        asrInitialization = nil
        await ensureASRInitialized()
    }

    // MARK: - Vocabulary Boosting

    func configureVocabulary(_ text: String) {
        let terms = VocabularyTerms.parse(text)
        guard !terms.isEmpty else {
            ctcSpotter = nil
            vocabularyRescorer = nil
            customVocabularyContext = nil
            log.info("Vocabulary: disabled (no terms)")
            Task { await KeyboardModelSharing.shareVocabulary("") }
            return
        }

        Task {
            do {
                if ctcModels == nil {
                    log.info("Vocabulary: downloading CTC models...")
                    ctcModels = try await CtcModels.downloadAndLoad(variant: .ctc110m)
                    fixCtcConfigJson()
                    log.info("Vocabulary: CTC models ready")
                }

                guard let ctcModels else { return }

                let tokenizer = try await CtcTokenizer.load(
                    from: CtcModels.defaultCacheDirectory(for: .ctc110m)
                )
                let tokenizedTerms = terms.compactMap { term -> CustomVocabularyTerm? in
                    let ids = tokenizer.encode(term.text)
                    guard !ids.isEmpty else { return nil }
                    return CustomVocabularyTerm(
                        text: term.text,
                        weight: term.weight,
                        aliases: term.aliases,
                        ctcTokenIds: ids
                    )
                }

                let vocab = CustomVocabularyContext(terms: tokenizedTerms, minSimilarity: 0.8)
                let spotter = CtcKeywordSpotter(models: ctcModels, blankId: ctcModels.vocabulary.count)
                let rescorer = try await VocabularyRescorer.create(
                    spotter: spotter,
                    vocabulary: vocab,
                    config: VocabularyRescorer.Config(spotterRescueEnabled: false),
                    ctcModelDirectory: CtcModels.defaultCacheDirectory(for: ctcModels.variant)
                )
                self.ctcSpotter = spotter
                self.vocabularyRescorer = rescorer
                self.customVocabularyContext = vocab
                log.info("Vocabulary: configured \(tokenizedTerms.count) terms")
                await KeyboardModelSharing.shareVocabulary(text)
            } catch {
                log.error("Vocabulary: configuration failed: \(error)")
            }
        }
    }

    /// Parakeet with a fresh decoder state, then vocabulary rescoring when terms
    /// are configured (same as macOS; 0.85 avoids partial span matches).
    func transcribeSamples(_ samples: [Float], with manager: AsrManager) async throws -> String {
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &decoderState)
        var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let spotter = ctcSpotter, let rescorer = vocabularyRescorer, let vocab = customVocabularyContext,
           let tokenTimings = result.tokenTimings, !tokenTimings.isEmpty {
            do {
                let spot = try await spotter.spotKeywordsWithLogProbs(audioSamples: samples, customVocabulary: vocab)
                if !spot.logProbs.isEmpty {
                    let output = rescorer.ctcTokenRescore(
                        transcript: text, tokenTimings: tokenTimings, logProbs: spot.logProbs,
                        frameDuration: spot.frameDuration, minSimilarity: 0.85
                    )
                    if output.wasModified {
                        text = output.text
                        log.info("Vocabulary: applied \(output.replacements.count) replacement(s)")
                    }
                }
            } catch {
                log.error("Vocabulary rescoring failed: \(error)")
            }
        }
        return text
    }

    /// Fix trailing commas in CTC config.json that cause JSON parsing failures.
    private func fixCtcConfigJson() {
        let configURL = CtcModels.defaultCacheDirectory(for: .ctc110m)
            .appendingPathComponent("config.json")
        guard var content = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        let original = content
        content = content.replacingOccurrences(
            of: #",\s*([}\]])"#,
            with: "$1",
            options: .regularExpression
        )
        if content != original {
            try? content.write(to: configURL, atomically: true, encoding: .utf8)
            log.info("Vocabulary: fixed trailing comma in CTC config.json")
        }
    }

    // MARK: - File Transcription

    private func loadAudioFromFile(url: URL) -> [Float]? {
        do {
            let sourceFile = try AVAudioFile(forReading: url)
            let sourceFormat = sourceFile.processingFormat
            let targetFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!

            let frameCount = AVAudioFrameCount(sourceFile.length)
            guard let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else { return nil }
            try sourceFile.read(into: sourceBuffer)

            if sourceFormat.sampleRate == 16000 && sourceFormat.channelCount == 1 {
                return Array(UnsafeBufferPointer(start: sourceBuffer.floatChannelData![0], count: Int(sourceBuffer.frameLength)))
            }

            guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
                log.error("Cannot create audio converter")
                return nil
            }
            let ratio = 16000.0 / sourceFormat.sampleRate
            let targetFrameCount = AVAudioFrameCount(Double(frameCount) * ratio)
            guard let targetBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: targetFrameCount) else { return nil }

            var error: NSError?
            converter.convert(to: targetBuffer, error: &error) { _, outStatus in
                outStatus.pointee = .haveData
                return sourceBuffer
            }
            if let error { log.error("Audio conversion failed: \(error)"); return nil }

            return Array(UnsafeBufferPointer(start: targetBuffer.floatChannelData![0], count: Int(targetBuffer.frameLength)))
        } catch {
            log.error("Failed to load audio file: \(error)")
            return nil
        }
    }

    /// Transcribe an audio file and return the result text (for AppIntents / Shortcuts).
    func transcribeFileAsync(url: URL, mode: TranscriptionMode) async throws -> String {
        guard let samples = loadAudioFromFile(url: url) else {
            throw TranscriptionError.fileLoadFailed
        }
        guard let asrManager else {
            throw TranscriptionError.modelNotLoaded
        }

        let result = try await transcribeSamples(samples, with: asrManager)
        let text = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw TranscriptionError.emptyResult
        }

        var finalText = text
        let trimmedPrompt = mode.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode.provider != .none, (mode.provider == .appleIntelligence || mode.model != nil), !trimmedPrompt.isEmpty {
            if let processed = try? await LLMService.postProcess(
                provider: mode.provider,
                model: mode.model,
                systemPrompt: trimmedPrompt,
                userMessage: text
            ) {
                finalText = processed
            }
        }

        let transcription = Transcription(
            text: text,
            postProcessedText: finalText != text ? finalText : nil,
            modeName: mode.name
        )
        transcriptionHistory.insert(transcription, at: 0)
        saveHistory()

        return finalText
    }

    enum TranscriptionError: LocalizedError {
        case fileLoadFailed, modelNotLoaded, emptyResult

        var errorDescription: String? {
            switch self {
            case .fileLoadFailed: return "Failed to load audio file"
            case .modelNotLoaded: return "Transcription model is not loaded"
            case .emptyResult: return "Transcription returned empty text"
            }
        }
    }

    func transcribeFile(url: URL, mode: TranscriptionMode, completion: @escaping () -> Void) {
        guard !isTranscribing, !isFileTranscribing, isModelLoaded else { return }
        guard let samples = loadAudioFromFile(url: url) else {
            log.error("Failed to load audio from file: \(url.path)")
            return
        }

        isFileTranscribing = true
        log.info("Transcribing file: \(url.lastPathComponent), \(samples.count) samples")

        Task {
            defer {
                isFileTranscribing = false
                completion()
            }

            do {
                guard let asrManager else { return }
                let result = try await transcribeSamples(samples, with: asrManager)
                let text = result.trimmingCharacters(in: .whitespacesAndNewlines)

                guard !text.isEmpty else {
                    log.warning("File transcription returned empty text")
                    return
                }

                var processedText: String?
                let trimmedPrompt = mode.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if mode.provider != .none, (mode.provider == .appleIntelligence || mode.model != nil), !trimmedPrompt.isEmpty {
                    do {
                        processedText = try await LLMService.postProcess(
                            provider: mode.provider,
                            model: mode.model,
                            systemPrompt: trimmedPrompt,
                            userMessage: text
                        )
                    } catch {
                        log.error("File transcription post-processing failed: \(error)")
                    }
                }

                let transcription = Transcription(
                    text: text,
                    postProcessedText: processedText,
                    modeName: mode.name
                )
                transcriptionHistory.insert(transcription, at: 0)
                saveHistory()
                log.info("File transcription complete: \(text.prefix(50))...")
            } catch {
                log.error("File transcription failed: \(error)")
            }
        }
    }

    // MARK: - Audio Caching

    var recordingsDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Dictascade/Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func audioFileURL(for transcription: Transcription) -> URL? {
        guard let fileName = transcription.audioFileName else { return nil }
        let url = recordingsDirectoryURL.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func saveAudioFile(samples: [Float], id: UUID?) -> String? {
        let fileName = "\((id ?? UUID()).uuidString).wav"
        let url = recordingsDirectoryURL.appendingPathComponent(fileName)

        let sampleRate: Double = 16000
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            log.error("Failed to create audio buffer for caching")
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        memcpy(buffer.floatChannelData![0], samples, samples.count * MemoryLayout<Float>.size)

        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            log.info("Audio cached: \(fileName)")
            return fileName
        } catch {
            log.error("Failed to cache audio: \(error)")
            return nil
        }
    }

    func loadAudioSamples(fileName: String) -> [Float]? {
        let url = recordingsDirectoryURL.appendingPathComponent(fileName)
        do {
            let file = try AVAudioFile(forReading: url)
            let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
                return nil
            }
            try file.read(into: buffer)
            return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        } catch {
            log.error("Failed to load audio: \(error)")
            return nil
        }
    }

    func cleanupOldRecordings() {
        let maxCached = 5
        let indicesWithAudio = transcriptionHistory.indices.filter { transcriptionHistory[$0].audioFileName != nil }

        guard indicesWithAudio.count > maxCached else { return }

        let toRemove = indicesWithAudio.suffix(from: maxCached)
        for i in toRemove {
            if let fileName = transcriptionHistory[i].audioFileName {
                let url = recordingsDirectoryURL.appendingPathComponent(fileName)
                try? FileManager.default.removeItem(at: url)
                log.info("Removed old audio: \(fileName)")
            }
            transcriptionHistory[i].audioFileName = nil
            if let recordingID = transcriptionHistory[i].recordingID {
                recordings.removeAll { $0.id == recordingID }
            }
        }
        saveHistory()
        saveRecordings()
    }

    func deleteTranscription(id: UUID) {
        guard let index = transcriptionHistory.firstIndex(where: { $0.id == id }) else { return }
        if let fileName = transcriptionHistory[index].audioFileName {
            let url = recordingsDirectoryURL.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: url)
        }
        if let recordingID = transcriptionHistory[index].recordingID {
            recordings.removeAll { $0.id == recordingID }
            saveRecordings()
        }
        transcriptionHistory.remove(at: index)
        saveHistory()
        log.info("Deleted transcription")
    }

    func reTranscribe(transcriptionID: UUID, withMode mode: TranscriptionMode) {
        guard !isTranscribing else { return }
        guard let index = transcriptionHistory.firstIndex(where: { $0.id == transcriptionID }),
              let audioFileName = transcriptionHistory[index].audioFileName,
              let samples = loadAudioSamples(fileName: audioFileName) else { return }

        reTranscribingID = transcriptionID

        Task {
            defer {
                reTranscribingID = nil
            }

            do {
                guard let asrManager else { return }
                let result = try await transcribeSamples(samples, with: asrManager)
                let text = result.trimmingCharacters(in: .whitespacesAndNewlines)

                guard !text.isEmpty else { return }

                var processedText: String?
                let trimmedPrompt = mode.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if mode.provider != .none, (mode.provider == .appleIntelligence || mode.model != nil), !trimmedPrompt.isEmpty {
                    do {
                        processedText = try await LLMService.postProcess(
                            provider: mode.provider,
                            model: mode.model,
                            systemPrompt: trimmedPrompt,
                            userMessage: text
                        )
                    } catch {
                        log.error("Re-transcription post-processing failed: \(error)")
                    }
                }

                // Deleted meanwhile (by hand or by Delete History After), or moved.
                guard let index = transcriptionHistory.firstIndex(where: { $0.id == transcriptionID }) else { return }
                transcriptionHistory[index].text = text
                transcriptionHistory[index].postProcessedText = processedText
                transcriptionHistory[index].modeName = mode.name
                if let recordingID = transcriptionHistory[index].recordingID,
                   let r = recordings.firstIndex(where: { $0.id == recordingID }) {
                    recordings[r].modeID = mode.id
                    recordings[r].modeName = mode.name
                    saveRecordings()
                }
                saveHistory()
                log.info("Re-transcribed with mode: \(mode.name)")
            } catch {
                log.error("Re-transcription failed: \(error)")
            }
        }
    }

    // MARK: - History Persistence

    private var historyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Dictascade", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }

    /// Writes the history and re-applies Delete History After (see AppState+HistoryRetention.swift).
    func saveHistory() {
        writeHistory()
        applyHistoryRetention()
    }

    func writeHistory() {
        do {
            let data = try JSONEncoder().encode(transcriptionHistory)
            try data.write(to: historyFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            log.info("History saved (\(self.transcriptionHistory.count) items)")
        } catch {
            log.error("Failed to save history: \(error)")
        }
    }

    private func loadHistory() {
        do {
            let data = try Data(contentsOf: historyFileURL)
            transcriptionHistory = try JSONDecoder().decode([Transcription].self, from: data)
            log.info("History loaded (\(self.transcriptionHistory.count) items)")
        } catch {
            log.debug("No history file found")
        }
    }

    // MARK: - Mode Persistence

    private var modesFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Dictascade", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("modes.json")
    }

    func saveModes() {
        saveModesLocal()
        modeSync.pushModes(modes)
    }

    private func saveModesLocal() {
        do {
            let data = try JSONEncoder().encode(modes)
            try data.write(to: modesFileURL)
            log.info("Modes saved (\(self.modes.count) items)")
        } catch {
            log.error("Failed to save modes: \(error)")
        }
    }

    private func loadModes() {
        do {
            let data = try Data(contentsOf: modesFileURL)
            modes = try JSONDecoder().decode([TranscriptionMode].self, from: data)
        } catch {
            log.debug("No modes file found")
        }
        if let savedID = UserDefaults.standard.string(forKey: "selectedModeID"),
           let uuid = UUID(uuidString: savedID),
           let index = modes.firstIndex(where: { $0.id == uuid }) {
            selectedModeIndex = index
        }
        log.info("Modes loaded (\(self.modes.count) items)")
    }
}
