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
    /// When the transcript of a recording entered History (`date` is the
    /// recording's start). Delete History After counts from here; nil for entries
    /// made before this was added and for transcribed files (`date` is used).
    var addedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, text, date, modeName, postProcessedText, audioFileName, recordingID, addedAt
    }

    /// Start of the Delete History After clock.
    var retentionStart: Date { addedAt ?? date }

    init(text: String, postProcessedText: String? = nil, modeName: String? = nil, audioFileName: String? = nil, recordingID: UUID? = nil, date: Date = Date(), addedAt: Date? = nil) {
        self.id = UUID()
        self.text = text
        self.date = date
        self.modeName = modeName
        self.postProcessedText = postProcessedText
        self.audioFileName = audioFileName
        self.recordingID = recordingID
        self.addedAt = addedAt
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
        addedAt = try container.decodeIfPresent(Date.self, forKey: .addedAt)
    }
}
