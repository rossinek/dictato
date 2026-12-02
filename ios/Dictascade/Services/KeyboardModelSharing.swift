import FluidAudio
import Foundation
import os

private let log = Logger(subsystem: "com.dictascade.app", category: "KeyboardModel")

/// The keyboard extension can't read the app's container, so the loaded
/// Parakeet model is cloned into the App Group (APFS clone: no extra space).
enum KeyboardModelSharing {
    static func share(_ model: ParakeetModel) async {
        await Task.detached(priority: .utility) {
            let source = AsrModels.defaultCacheDirectory(for: model.asrVersion)
            guard let destination = AppGroup.modelsDirectory(folderName: source.lastPathComponent) else {
                log.error("App Group container unavailable")
                return
            }
            let fileManager = FileManager.default
            do {
                if !AsrModels.modelsExist(at: destination, version: model.asrVersion) {
                    let start = Date()
                    try? fileManager.removeItem(at: destination)
                    try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fileManager.copyItem(at: source, to: destination)
                    log.notice("Shared \(model.title, privacy: .public) with the keyboard in \(String(format: "%.2f", Date().timeIntervalSince(start))) s")
                }
                AppGroup.defaults?.set(model.rawValue, forKey: AppGroup.keyboardModelKey)
            } catch {
                log.error("Sharing the model with the keyboard failed: \(error.localizedDescription)")
            }
        }.value
    }
}
