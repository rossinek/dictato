import Foundation

/// Shared with the keyboard extension: the Parakeet model files and which one.
enum AppGroup {
    static let identifier = "group.com.dictascade.app"

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }

    static var defaults: UserDefaults? { UserDefaults(suiteName: identifier) }

    /// `ParakeetModel.rawValue` of the model shared with the keyboard.
    static let keyboardModelKey = "keyboardParakeetModel"

    /// `<group>/FluidAudio/Models/<model folder>`, same layout as the app's.
    static func modelsDirectory(folderName: String) -> URL? {
        containerURL?.appendingPathComponent("FluidAudio/Models", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }
}
