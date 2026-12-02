import FluidAudio
import Foundation

/// The vocabulary text (one term per line, `word: alias, alias`, `#` comments),
/// shared by the app and the keyboard.
enum VocabularyTerms {
    static func parse(_ text: String) -> [CustomVocabularyTerm] {
        text.split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            .map { line in
                if let colon = line.firstIndex(of: ":") {
                    let word = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                    let aliases = String(line[line.index(after: colon)...])
                        .split(separator: ",")
                        .map { String($0).trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    return CustomVocabularyTerm(text: word, aliases: aliases.isEmpty ? nil : aliases)
                }
                return CustomVocabularyTerm(text: line)
            }
    }
}
