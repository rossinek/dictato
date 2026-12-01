import Foundation

struct Transcription: Identifiable, Codable {
    let id: UUID
    var text: String
    let date: Date
    var modeName: String?
    var postProcessedText: String?
    var audioFileName: String?
    /// Set when this is the transcription of a `Recording`.
    var recordingID: UUID?

    enum CodingKeys: String, CodingKey {
        case id, text, date, modeName, postProcessedText, audioFileName, recordingID
    }

    init(text: String, postProcessedText: String? = nil, modeName: String? = nil, audioFileName: String? = nil, recordingID: UUID? = nil, date: Date = Date()) {
        self.id = UUID()
        self.text = text
        self.date = date
        self.modeName = modeName
        self.postProcessedText = postProcessedText
        self.audioFileName = audioFileName
        self.recordingID = recordingID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        text = try container.decode(String.self, forKey: .text)
        date = try container.decode(Date.self, forKey: .date)
        modeName = try container.decodeIfPresent(String.self, forKey: .modeName)
        postProcessedText = try container.decodeIfPresent(String.self, forKey: .postProcessedText)
        audioFileName = try container.decodeIfPresent(String.self, forKey: .audioFileName)
        recordingID = try container.decodeIfPresent(UUID.self, forKey: .recordingID)
    }
}
