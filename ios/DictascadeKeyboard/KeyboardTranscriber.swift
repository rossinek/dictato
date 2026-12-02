import FluidAudio
import Foundation
import os

private let log = Logger(subsystem: "com.dictascade.app", category: "KeyboardASR")

/// Parakeet inside the keyboard extension, from the model files the app shares
/// through the App Group (the keyboard never downloads).
actor KeyboardTranscriber {
    enum TranscriberError: LocalizedError {
        case noSharedModel
        var errorDescription: String? { "Open Dictascade once to share the model with the keyboard." }
    }

    private var manager: AsrManager?
    private var loadTask: Task<AsrManager, Error>?

    var isLoaded: Bool { manager != nil }

    /// The model the app shared (`ParakeetModel.rawValue`).
    static var sharedModel: (version: AsrModelVersion, name: String)? {
        switch AppGroup.defaults?.string(forKey: AppGroup.keyboardModelKey) {
        case "ultra": (.ultra, "Parakeet Ultra")
        case "v3": (.v3, "Parakeet TDT V3")
        default: nil
        }
    }

    func load() async throws -> AsrManager {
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

    func transcribe(_ samples: [Float]) async throws -> String {
        let manager = try await load()
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &decoderState)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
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
