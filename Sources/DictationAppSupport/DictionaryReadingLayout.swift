import Foundation

// Presentation boundaries only. Every UTF-16 range covers original text exactly once.
public struct DictionaryReadingPiece: Identifiable, Sendable, Equatable {
    public let id: Int
    public let text: String
    public let style: String
}

public enum DictionaryReadingLayout {
    public static func pieces(_ raw: String) -> [DictionaryReadingPiece] {
        guard !raw.isEmpty else { return [] }
        let source = raw as NSString
        var boundaries: [Int: String] = [0: "entry"]
        // Do not split English/Chinese sentences, punctuation, phonetics or inferred senses.
        let patterns: [(String, String)] = [
            (#"[①-⑳㉑-㉟㊱-㊿]"#, "number"),
            (#"▸"#, "example"),
            (#"(?<!\S)[A-Z]\. (?:transitive verb|intransitive verb|reflexive verb|verb|noun|adjective|adverb|preposition|conjunction|pronoun|determiner|interjection)\b"#, "section"),
            (#"(?<!\S)PHRASAL VERBS\b"#, "section")
        ]
        for (pattern, style) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: raw, range: NSRange(location: 0, length: source.length)) {
                if match.range.location > 0 { boundaries[match.range.location] = style }
            }
        }
        // Existing line endings remain in their original slice; never normalize them.
        if let regex = try? NSRegularExpression(pattern: #"\r\n|[\n\r\u2028\u2029]"#) {
            for match in regex.matches(in: raw, range: NSRange(location: 0, length: source.length)) {
                let end = NSMaxRange(match.range)
                if end < source.length && boundaries[end] == nil { boundaries[end] = "plain" }
            }
        }
        let offsets = boundaries.keys.sorted()
        let result = offsets.enumerated().map { index, start in
            let end = index + 1 < offsets.count ? offsets[index + 1] : source.length
            return DictionaryReadingPiece(id: start, text: source.substring(with: NSRange(location: start, length: end-start)),
                                style: boundaries[start] ?? "plain")
        }
        // Byte equality, not whitespace-stripped equality; fail closed to the original block.
        guard Array(result.map(\.text).joined().utf8) == Array(raw.utf8) else {
            return [DictionaryReadingPiece(id: 0, text: raw, style: "plain")]
        }
        return result
    }

}
