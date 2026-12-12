import Foundation

public enum ImportField: String, CaseIterable, Sendable {
    case word, ipa, meaning = "meaning_zh", sentence = "sentence_en", translation = "sentence_zh"
    case sourceName = "source_name", sourceURL = "source_url", sourceVersion = "source_version"
    case licenseName = "license_name", licenseText = "license_text", licenseURL = "license_url"
    case attribution, entryID = "entry_id"
    public var maximumBytes: Int {
        switch self {
        case .word, .sourceVersion: 256
        case .ipa, .sourceName, .licenseName, .entryID: 1024
        case .sourceURL, .licenseURL: 4096
        case .meaning, .sentence, .translation, .attribution: 16384
        case .licenseText: 65536
        }
    }
    public var isSource: Bool {
        switch self { case .word, .ipa, .meaning, .sentence, .translation: false; default: true }
    }
}
public struct ImportIssue: Equatable, Sendable {
    public enum Code: String, Sendable { case columnCount, missingWord, unsupportedSpelling, fieldTooLong, controlCharacter, invalidURL, duplicate, conflictingDuplicate, spellingSuspect, spellingUnavailable }
    public let code: Code
    public let field: ImportField?
    public let detail: String
    public init(_ code: Code, field: ImportField? = nil, detail: String) { self.code = code; self.field = field; self.detail = detail }
}
public enum RowDisposition: String, Sendable { case eligible, needsConfirmation, duplicate, invalid, ignoredBlank }
public struct ImportCandidate: Equatable, Sendable {
    public let spelling: String
    public let comparisonKey: String
    /// Nonblank values; source defaults have already been applied. Text is not corrected.
    public let values: [ImportField: String]
    public let rightsStatus = "unverified"
    public let contentReviewStatus = "unverified"
}
public struct PreviewRow: Equatable, Sendable {
    public let recordNumber: Int
    public let startLine: Int
    public let rawFields: [String]
    public let candidate: ImportCandidate?
    public internal(set) var disposition: RowDisposition
    public internal(set) var issues: [ImportIssue]
    public internal(set) var relatedRecords: [Int]
    public let spellingAssessment: SpellingAssessment?
}
public struct DuplicateGroup: Equatable, Sendable {
    public let comparisonKey: String
    public let records: [Int]
    public let hasConflict: Bool
}
public struct PreviewCounts: Equatable, Sendable {
    public let eligible: Int, needsConfirmation: Int, duplicate: Int, invalid: Int, ignoredBlank: Int
}
/// File-only preview. It is not an approved database import and contains no database identity.
public struct ImportPreview: Sendable {
    public let formatVersion = 1
    public let originalBytes: Data
    public let originalSHA256: String
    public let candidatesSHA256: String
    public let rows: [PreviewRow]
    public let duplicateGroups: [DuplicateGroup]
    public let counts: PreviewCounts
    public let databaseChecked = false
}
public enum ImportPreparationError: Error, Equatable {
    case invalidSourceDefault(ImportField)
}
