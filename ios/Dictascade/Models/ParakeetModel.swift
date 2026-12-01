import FluidAudio
import Foundation

/// The Parakeet model used for every transcription (Settings → Transcription
/// Model). Unlike macOS, not chosen per mode.
enum ParakeetModel: String, CaseIterable, Identifiable {
    case v3
    case ultra

    static let defaultsKey = "parakeetModel"

    static var selected: ParakeetModel {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(ParakeetModel.init) ?? .ultra }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .v3: "Parakeet TDT V3"
        case .ultra: "Parakeet Ultra"
        }
    }

    var asrVersion: AsrModelVersion {
        switch self {
        case .v3: .v3
        case .ultra: .ultra
        }
    }
}
