import FluidAudio
import Foundation
import os

private let log = Logger(subsystem: "com.dictascade.app", category: "KeyboardASR")

/// Parakeet inside the keyboard extension, from the model files the app shares
/// through the App Group (the keyboard never downloads), plus vocabulary
/// rescoring when the app shared terms (same as the app).
actor KeyboardTranscriber {
    enum TranscriberError: LocalizedError {
        case noSharedModel
        var errorDescription: String? { "Open Dictascade once to share the model with the keyboard." }
    }

    private struct Vocabulary {
        let spotter: CtcKeywordSpotter
        let rescorer: VocabularyRescorer
        let context: CustomVocabularyContext
    }

    private var manager: AsrManager?
    private var loadTask: Task<AsrManager, Error>?
    private var vocabulary: Vocabulary?
    private var vocabularyText = ""

    /// The model the app shared (`ParakeetModel.rawValue`).
    static var sharedModel: (version: AsrModelVersion, name: String)? {
        switch AppGroup.defaults?.string(forKey: AppGroup.keyboardModelKey) {
        case "ultra": (.ultra, "Parakeet Ultra")
        case "v3": (.v3, "Parakeet TDT V3")
        default: nil
        }
    }

    /// The shared model's files are there (no loading).
    static var hasSharedModel: Bool {
        guard let shared = sharedModel,
              let directory = AppGroup.modelsDirectory(
                  folderName: AsrModels.defaultCacheDirectory(for: shared.version).lastPathComponent)
        else { return false }
        return AsrModels.modelsExist(at: directory, version: shared.version)
    }

    /// Parakeet and the vocabulary model, kept loaded for the next dictation.
    func load() async throws -> AsrManager {
        let manager = try await loadParakeet()
        await loadVocabulary()
        return manager
    }

    private func loadParakeet() async throws -> AsrManager {
        if let manager { return manager }
        if let loadTask { return try await loadTask.value }
        let task = Task<AsrManager, Error> {
            guard let shared = Self.sharedModel,
                  let directory = AppGroup.modelsDirectory(
                      folderName: AsrModels.defaultCacheDirectory(for: shared.version).lastPathComponent),
                  AsrModels.modelsExist(at: directory, version: shared.version)
            else { throw TranscriberError.noSharedModel }
            let start = Date()
            let models = try await AsrModels.load(from: directory, version: shared.version)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            log.notice("Loaded \(shared.name, privacy: .public) in \(String(format: "%.2f", Date().timeIntervalSince(start))) s, footprint \(MemoryFootprint.megabytes) MB")
            return manager
        }
        loadTask = task
        do {
            let manager = try await task.value
            self.manager = manager
            loadTask = nil
            return manager
        } catch {
            loadTask = nil
            throw error
        }
    }

    /// `sequential`: only one model in memory at a time and none afterwards —
    /// Parakeet for the transcript, then the vocabulary model for rescoring.
    func transcribe(_ samples: [Float], sequential: Bool) async throws -> String {
        if sequential { releaseVocabulary() }
        let manager = try await sequential ? loadParakeet() : load()
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result: ASRResult
        do {
            result = try await manager.transcribe(samples, decoderState: &decoderState)
        } catch {
            if sequential { await releaseParakeet() }
            throw error
        }
        var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if sequential {
            await releaseParakeet()
            await loadVocabulary()
        }
        defer { if sequential { releaseVocabulary() } }
        if let vocabulary, let tokenTimings = result.tokenTimings, !tokenTimings.isEmpty {
            do {
                let spot = try await vocabulary.spotter.spotKeywordsWithLogProbs(
                    audioSamples: samples, customVocabulary: vocabulary.context)
                if !spot.logProbs.isEmpty {
                    // 0.85 avoids partial span matches (as in the app).
                    let output = vocabulary.rescorer.ctcTokenRescore(
                        transcript: text, tokenTimings: tokenTimings, logProbs: spot.logProbs,
                        frameDuration: spot.frameDuration, minSimilarity: 0.85)
                    if output.wasModified {
                        text = output.text
                        log.notice("Vocabulary: \(output.replacements.count) replacement(s)")
                    }
                }
            } catch {
                log.error("Vocabulary rescoring failed: \(error.localizedDescription)")
            }
        }
        return text
    }

    /// Frees both models (the next transcription loads what it needs).
    func releaseAll() async {
        await releaseParakeet()
        releaseVocabulary()
    }

    private func releaseParakeet() async {
        // A load in flight finishes into `manager` and is released next time.
        guard let manager else { return }
        self.manager = nil
        await manager.cleanup()
        log.notice("Released Parakeet, footprint \(MemoryFootprint.megabytes) MB")
    }

    private func releaseVocabulary() {
        guard vocabulary != nil else { return }
        vocabulary = nil
        // Reloaded by the next `loadVocabulary()`.
        vocabularyText = ""
        log.notice("Released the vocabulary model, footprint \(MemoryFootprint.megabytes) MB")
    }

    /// (Re)builds the rescorer when the shared vocabulary changed; failures
    /// only disable rescoring.
    private func loadVocabulary() async {
        let text = AppGroup.defaults?.string(forKey: AppGroup.keyboardVocabularyKey) ?? ""
        guard text != vocabularyText else { return }
        vocabularyText = text
        vocabulary = nil
        let terms = VocabularyTerms.parse(text)
        guard !terms.isEmpty,
              let directory = AppGroup.modelsDirectory(
                  folderName: CtcModels.defaultCacheDirectory(for: .ctc110m).lastPathComponent),
              CtcModels.modelsExist(at: directory)
        else { return }
        do {
            let start = Date()
            let models = try await CtcModels.loadDirect(from: directory, variant: .ctc110m)
            let tokenizer = try await CtcTokenizer.load(from: directory)
            let tokenized = terms.compactMap { term -> CustomVocabularyTerm? in
                let ids = tokenizer.encode(term.text)
                guard !ids.isEmpty else { return nil }
                return CustomVocabularyTerm(text: term.text, weight: term.weight, aliases: term.aliases, ctcTokenIds: ids)
            }
            let context = CustomVocabularyContext(terms: tokenized, minSimilarity: 0.8)
            let spotter = CtcKeywordSpotter(models: models, blankId: models.vocabulary.count)
            let rescorer = try await VocabularyRescorer.create(
                spotter: spotter, vocabulary: context,
                config: VocabularyRescorer.Config(spotterRescueEnabled: false),
                ctcModelDirectory: directory)
            vocabulary = Vocabulary(spotter: spotter, rescorer: rescorer, context: context)
            log.notice("Vocabulary: \(tokenized.count) terms in \(String(format: "%.2f", Date().timeIntervalSince(start))) s, footprint \(MemoryFootprint.megabytes) MB")
        } catch {
            log.error("Vocabulary unavailable: \(error.localizedDescription)")
        }
    }
}

/// Physical footprint: what jetsam compares against the extension's limit.
enum MemoryFootprint {
    static var megabytes: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / 1_048_576)
    }

    /// Remaining before jetsam (iOS 13+), the best estimate of the limit.
    static var availableMegabytes: Int { Int(os_proc_available_memory() / 1_048_576) }
}
