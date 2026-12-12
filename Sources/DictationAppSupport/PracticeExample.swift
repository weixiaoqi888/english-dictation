import Foundation

struct PracticeExample: Equatable, Sendable {
    let sentence: String
    let translation: String?
}

/// Flat Dictionary Services text has no sentence API. Accept only explicit example
/// blocks with a target match and a simple subject/verb structure; otherwise fall back.
enum DictionaryExampleExtractor {
    static func first(in text: String, target: String) -> PracticeExample? {
        let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        let pattern = "(?i)(?<![\\p{L}])" + NSRegularExpression.escapedPattern(for: target) + "(?![\\p{L}])"
        for piece in DictionaryReadingLayout.pieces(text) {
            let block = piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard block.hasPrefix("▸") else { continue }
            let body = String(block.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            let chinese = body.range(of: "[\\p{Han}]", options: .regularExpression)?.lowerBound
            let sentence = String(body[..<(chinese ?? body.endIndex)]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard sentence.count <= 500, sentence.range(of: pattern, options: .regularExpression) != nil,
                  !sentence.contains("/"), !sentence.contains("…"), !sentence.contains("..."),
                  !sentence.contains("["), !sentence.contains(":"),
                  sentence.range(of: "(?i)\\b(sb|sth|somebody|something|one's)\\b", options: .regularExpression) == nil,
                  !sentence.lowercased().hasPrefix("to "), hasClause(sentence) else { continue }
            var translation: String?
            if let chinese {
                let value = String(body[chinese...]).trimmingCharacters(in: .whitespacesAndNewlines)
                // Do not accidentally present a following English definition/label as a translation.
                if !value.isEmpty, value.range(of: "[A-Za-z①-⑳]", options: .regularExpression) == nil {
                    translation = value
                }
            }
            return PracticeExample(sentence: sentence, translation: translation)
        }
        return nil
    }

    private static func hasClause(_ sentence: String) -> Bool {
        let tagger = NSLinguisticTagger(tagSchemes: [.lexicalClass], options: 0)
        tagger.string = sentence
        var tags: [NSLinguisticTag] = []
        tagger.enumerateTags(in: NSRange(location: 0, length: (sentence as NSString).length),
                             scheme: .lexicalClass, options: [.omitWhitespace, .omitPunctuation]) { tag, _, _, _ in
            if let tag { tags.append(tag) }
        }
        guard tags.count >= 3, let verb = tags.firstIndex(of: .verb) else { return false }
        // Conservative clause check, not a grammar or semantic scoring system.
        return tags[..<verb].contains(.noun) || tags[..<verb].contains(.pronoun)
            || (sentence.hasSuffix("?") && tags.contains(.pronoun))
    }
}

/// One service's current session only; never persisted or shared between libraries.
final class PracticeExampleCache: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let session: String
        let position: Int
        let content: String?
    }
    struct Value: Sendable {
        let example: PracticeExample?
        var started = false
    }
    private let lock = NSLock()
    private var session: String?
    private var values: [Key: Value] = [:]
    func value(for key: Key) -> Value? { lock.withLock { values[key] } }
    func freeze(_ example: PracticeExample?, for key: Key) -> Value {
        lock.withLock {
            if session != key.session { values.removeAll(); session = key.session }
            if let value = values[key] { return value }
            let value = Value(example: example); values[key] = value; return value
        }
    }
    func markStarted(_ key: Key) { lock.withLock { values[key]?.started = true } }
    func clear() { lock.withLock { values.removeAll(); session = nil } }
}
