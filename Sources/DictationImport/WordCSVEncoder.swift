import Foundation
import DictationDomain

public enum WordCSVEncodingError: Error, Equatable, Sendable {
    case invalidRecord(String), duplicateID(String), duplicateKey(String)
}

/// These diagnostics do not prevent export and never remove or shorten a record.
public enum WordCSVImportLimit: Equatable, Sendable {
    case wordFieldTooLong(wordID: String, bytes: Int)
    case parserFieldTooLong(wordID: String, bytes: Int)
    case fileTooLarge(bytes: Int)
    case tooManyRecords(count: Int)
    case edgeWhitespaceWouldBeTrimmed(wordID: String)
}

public struct WordCSVExport: Sendable, Equatable {
    public let data: Data
    public let recordCount: Int
    public let importLimits: [WordCSVImportLimit]
    /// Format/size compatibility only; import still requires preview and confirmation.
    /// CSV never restores content, IDs, states, sources or learning history.
    public var isWithinImportLimits: Bool { importLimits.isEmpty }
}

public enum WordCSVEncoder {
    /// Supply the complete snapshot's words, not its filtered display projection.
    /// Validates identity without modifying saved spelling/key; all A/B/C states included.
    public static func encode(_ words: [WordRecord]) throws -> WordCSVExport {
        var ids = Set<String>(), keys = Set<String>()
        var data = Data("word\n".utf8)
        var limits: [WordCSVImportLimit] = []
        let ordered = words.sorted { $0.key == $1.key ? $0.id < $1.id : $0.key < $1.key }
        for word in ordered {
            guard !word.id.isEmpty,
                  let identity = try? WordIdentity.validateLearningUnit(word.spelling),
                  identity.key == word.key else { throw WordCSVEncodingError.invalidRecord(word.id) }
            guard ids.insert(word.id).inserted else { throw WordCSVEncodingError.duplicateID(word.id) }
            guard keys.insert(word.key).inserted else { throw WordCSVEncodingError.duplicateKey(word.key) }
            let bytes = word.spelling.utf8.count
            if bytes > ImportField.word.maximumBytes { limits.append(.wordFieldTooLong(wordID: word.id, bytes: bytes)) }
            if bytes > CSVParser.maximumFieldBytes { limits.append(.parserFieldTooLong(wordID: word.id, bytes: bytes)) }
            if identity.spelling != word.spelling { limits.append(.edgeWhitespaceWouldBeTrimmed(wordID: word.id)) }
            data.append(contentsOf: escapedField(word.spelling).utf8)
            data.append(10)
        }
        if words.count > CSVParser.maximumRecords { limits.append(.tooManyRecords(count: words.count)) }
        if data.count > CSVParser.maximumFileBytes { limits.append(.fileTooLarge(bytes: data.count)) }
        return WordCSVExport(data: data, recordCount: words.count, importLimits: limits)
    }

    /// Generic CSV escaping, deliberately separate from learning-unit validation.
    static func escapedField(_ value: String) -> String {
        guard value.utf8.contains(where: { [44, 34, 10, 13].contains($0) }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
