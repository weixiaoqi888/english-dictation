import XCTest
import Foundation
@testable import DictationImport

private struct ClearChecker: SpellingChecking {
    func assess(_ spelling: String) async -> SpellingAssessment { .noIssueDetected }
}
private struct SuspectChecker: SpellingChecking {
    func assess(_ spelling: String) async -> SpellingAssessment { .suspect(reason: "TEST_ONLY unknown word") }
}
@MainActor final class ImportTests: XCTestCase {
    private func preview(_ text: String) async throws -> ImportPreview {
        try await ImportValidator.prepare(Data(text.utf8), checker: ClearChecker())
    }
    private func parseFailure(_ data: Data, _ code: CSVFailure.Code) {
        XCTAssertThrowsError(try CSVParser.parse(data)) { XCTAssertEqual(($0 as? CSVFailure)?.code, code) }
    }
    func testBOMUTF8CRLFAndChinese() async throws {
        let result = try await preview("\u{feff}word,meaning_zh\r\napple,苹果\r\n")
        XCTAssertEqual(result.counts.eligible, 1)
        XCTAssertEqual(result.rows[0].candidate?.values[.meaning], "苹果")
        XCTAssertEqual(result.rows[0].startLine, 2)
        XCTAssertFalse(result.databaseChecked)
    }
    func testQuotedCommaNewlineEscapedQuoteAndLineNumbers() async throws {
        let result = try await preview("word,sentence_en\napple,\"He said, \"\"apple\"\".\nNext line.\"\nwindow,\"\"\n")
        XCTAssertEqual(result.rows[0].candidate?.values[.sentence], "He said, \"apple\".\nNext line.")
        XCTAssertEqual(result.rows[1].startLine, 4)
        XCTAssertNil(result.rows[1].candidate?.values[.sentence])
    }
    func testTrailingEmptyColumnsAndNoFinalNewline() async throws {
        let result = try await preview("word,ipa,meaning_zh\napple,,")
        XCTAssertEqual(result.rows[0].rawFields, ["apple", "", ""])
        XCTAssertEqual(result.counts.eligible, 1)
    }
    func testStructuralQuoteErrorsAndBareCR() {
        for text in ["word\n\"apple", "word\nap\"ple", "word\n\"apple\"x", "word\n\"apple\" "] {
            parseFailure(Data(text.utf8), .malformedQuotes)
        }
        parseFailure(Data("word\rapple".utf8), .bareCR)
        parseFailure(Data("word\n\"app\rle\"".utf8), .bareCR)
    }
    func testInvalidEncodingAndFileLimit() {
        parseFailure(Data([0xff, 0xfe, 0x61, 0]), .invalidUTF8)
        parseFailure(Data([0xc3, 0x28]), .invalidUTF8)
        parseFailure(Data(repeating: 65, count: CSVParser.maximumFileBytes + 1), .fileTooLarge)
    }
    func testFieldAndRecordParserBoundaries() throws {
        XCTAssertEqual(try CSVParser.parse(Data(("word\n" + String(repeating: "a", count: 65536)).utf8)).count, 2)
        parseFailure(Data(("word\n" + String(repeating: "a", count: 65537)).utf8), .fieldTooLarge)
        let text = "word\n" + String(repeating: "a\n", count: 100000)
        XCTAssertEqual(try CSVParser.parse(Data(text.utf8)).count, 100001)
        parseFailure(Data((text + "a\n").utf8), .tooManyRecords)
    }
    func testHeaderErrors() async {
        for (text, code) in [("", CSVFailure.Code.missingHeader), ("ipa\nx", .missingHeader), ("word, word\na,b", .duplicateHeader), ("word,typo\na,b", .unknownHeader)] {
            do { _ = try await preview(text); XCTFail("Expected header error") }
            catch { XCTAssertEqual((error as? CSVFailure)?.code, code) }
        }
    }
    func testRowErrorsAndBlankAccounting() async throws {
        let result = try await preview("word,meaning_zh\n\n,\n,meaning\napple,ok,extra\nwindow,窗户\n")
        XCTAssertEqual(result.counts.ignoredBlank, 2)
        XCTAssertEqual(result.counts.invalid, 2)
        XCTAssertEqual(result.counts.eligible, 1)
        XCTAssertTrue(result.rows[2].issues.contains { $0.code == .missingWord })
        XCTAssertTrue(result.rows[3].issues.contains { $0.code == .columnCount })
    }
    func testSupportedFormatDoesNotCertifySpelling() async throws {
        let result = try await ImportValidator.prepare(Data("word\nappple\ndon't\nwell-known\ncafé\ncan’t\ntwo words\n".utf8))
        XCTAssertEqual(result.counts.needsConfirmation, 4)
        XCTAssertEqual(result.counts.invalid, 2)
        XCTAssertEqual(result.rows[0].candidate?.spelling, "appple")
    }
    func testEveryFieldLengthBoundaryInUTF8Bytes() async throws {
        for field in ImportField.allCases {
            let limit = field.maximumBytes
            let exact: String
            if field == .sourceURL || field == .licenseURL { exact = "https://example.test/" + String(repeating: "a", count: limit - "https://example.test/".utf8.count) }
            else { exact = String(repeating: "a", count: limit) }
            XCTAssertEqual(exact.utf8.count, limit)
            let header = field == .word ? "word" : "word,\(field.rawValue)"
            let prefix = field == .word ? "" : "apple,"
            let valid = try await preview(header + "\n" + prefix + exact)
            XCTAssertEqual(valid.counts.eligible, 1, field.rawValue)
            if limit < 65536 {
                let invalid = try await preview(header + "\n" + prefix + exact + "a")
                XCTAssertEqual(invalid.counts.invalid, 1, field.rawValue)
                XCTAssertTrue(invalid.rows[0].issues.contains { $0.code == .fieldTooLong })
            }
        }
        let unicode = try await preview("word,ipa\napple," + String(repeating: "中", count: 342))
        XCTAssertEqual(unicode.counts.invalid, 1)
    }
    func testControlsRejectedAndTextPreserved() async throws {
        let result = try await preview("word,meaning_zh\napple,\"  苹果\t\r\n说明  \"\nwindow,\u{0}\n\u{000B},\n")
        XCTAssertEqual(result.rows[0].candidate?.values[.meaning], "  苹果\t\r\n说明  ")
        XCTAssertEqual(result.counts.invalid, 2)
    }
    func testURLValidationNeverFetches() async throws {
        for value in ["https://example.test/path", "http://example.test"] {
            let result = try await preview("word,source_url\napple,\(value)")
            XCTAssertEqual(result.counts.eligible, 1)
        }
        for value in ["file:///tmp/a", "https://user:pass@example.test", "relative", "https://", "https://exa mple.test"] {
            let result = try await preview("word,license_url\napple,\(value)")
            XCTAssertEqual(result.counts.invalid, 1, value)
        }
    }
    func testDefaultsOverridesUnknownSourceAndLicensePreservation() async throws {
        let result = try await ImportValidator.prepare(Data("word,source_name,license_text\napple,Row Source,\"  Original license\ntext  \"\nwindow,,\n".utf8), sourceDefaults: [.sourceName: "Batch Source", .sourceVersion: "v1"], checker: ClearChecker())
        XCTAssertEqual(result.rows[0].candidate?.values[.sourceName], "Row Source")
        XCTAssertEqual(result.rows[1].candidate?.values[.sourceName], "Batch Source")
        XCTAssertEqual(result.rows[0].candidate?.values[.licenseText], "  Original license\ntext  ")
        XCTAssertEqual(result.rows[0].candidate?.rightsStatus, "unverified")
        let unknown = try await preview("word\napple")
        XCTAssertEqual(unknown.rows[0].candidate?.values[.sourceName], "用户提供，原始来源未知")
    }
    func testInvalidDefaultsRejected() async {
        for defaults: [ImportField: String] in [[.word: "apple"], [.sourceURL: "file:///a"], [.sourceName: "\u{0}"], [.sourceName: String(repeating: " ", count: 1025)]] {
            do { _ = try await ImportValidator.prepare(Data("word\napple".utf8), sourceDefaults: defaults); XCTFail("Invalid defaults accepted") }
            catch { XCTAssertTrue(error is ImportPreparationError) }
        }
    }
    func testAllOptionalCombinations() async throws {
        for mask in 0..<16 {
            let values = (0..<4).map { mask & (1 << $0) == 0 ? "" : "TEST_ONLY" }
            let result = try await preview("word,ipa,meaning_zh,sentence_en,sentence_zh\napple," + values.joined(separator: ","))
            XCTAssertEqual(result.counts.eligible, 1)
            XCTAssertEqual(result.rows[0].candidate?.values.count, 2 + mask.nonzeroBitCount)
        }
    }
    func testCaseAndWhitespaceDuplicateKeepsFirstSpelling() async throws {
        let result = try await preview("word,meaning_zh\n Apple ,苹果\napple,苹果\nAPPLE,苹果\nwindow,窗户")
        XCTAssertEqual(result.counts.eligible, 2)
        XCTAssertEqual(result.counts.duplicate, 2)
        XCTAssertEqual(result.rows[0].candidate?.spelling, "Apple")
        XCTAssertEqual(result.rows[1].relatedRecords, [2])
        XCTAssertEqual(result.duplicateGroups[0].records, [2, 3, 4])
    }
    func testConflictingContentAndSourcesRequireChoice() async throws {
        let result = try await preview("word,meaning_zh,source_name\napple,苹果,one\nApple,苹果,two\nAPPLE,水果,one")
        XCTAssertEqual(result.counts.needsConfirmation, 3)
        XCTAssertEqual(result.counts.duplicate, 0)
        XCTAssertTrue(result.rows.allSatisfy { $0.issues.contains { $0.code == .conflictingDuplicate } })
        XCTAssertThrowsError(try PreviewSelection.review(result, selected: [2, 3], acknowledged: [2, 3]))
        XCTAssertEqual(try PreviewSelection.review(result, selected: [3], acknowledged: [3]).candidates[0].spelling, "Apple")
    }
    func testUnavailableAndSuspectCanBeManuallySelectedUnchanged() async throws {
        for checker: any SpellingChecking in [UnavailableSpellingChecker(), SuspectChecker()] {
            let result = try await ImportValidator.prepare(Data("word\nappple".utf8), checker: checker)
            XCTAssertThrowsError(try PreviewSelection.review(result, selected: [2], acknowledged: []))
            let selection = try PreviewSelection.review(result, selected: [2], acknowledged: [2])
            XCTAssertEqual(selection.candidates[0].spelling, "appple")
        }
    }
    func testSelectionRejectsInvalidDuplicateAndUnknownRows() async throws {
        let result = try await preview("word\napple\nAPPLE\ntwo words\n123")
        XCTAssertEqual(try PreviewSelection.review(result, selected: [4], acknowledged: []).candidates[0].spelling, "two words")
        for id in [3, 5, 999] { XCTAssertThrowsError(try PreviewSelection.review(result, selected: [id], acknowledged: [])) }
        XCTAssertThrowsError(try PreviewSelection.review(result, selected: [2], acknowledged: [3]))
        XCTAssertTrue(try PreviewSelection.review(result, selected: [], acknowledged: []).candidates.isEmpty)
    }
    func testDigestsBindRawBytesCandidatesAndChoices() async throws {
        let first = try await preview("word\napple\nwindow")
        let same = try await preview("word\napple\nwindow")
        let rawChange = try await preview("word\r\napple\r\nwindow")
        XCTAssertEqual(first.candidatesSHA256, same.candidatesSHA256)
        XCTAssertEqual(first.candidatesSHA256, rawChange.candidatesSHA256)
        XCTAssertNotEqual(first.originalSHA256, rawChange.originalSHA256)
        XCTAssertEqual(first.originalBytes, Data("word\napple\nwindow".utf8))
        let a = try PreviewSelection.review(first, selected: [2], acknowledged: [])
        let b = try PreviewSelection.review(first, selected: [3], acknowledged: [])
        XCTAssertNotEqual(a.selectionSHA256, b.selectionSHA256)
        XCTAssertEqual(a.selectionSHA256, try PreviewSelection.review(same, selected: [2], acknowledged: []).selectionSHA256)
    }
    func testManyDuplicatesUseLinearRelationshipStorage() async throws {
        let result = try await preview("word\n" + String(repeating: "apple\n", count: 10000))
        XCTAssertEqual(result.counts.eligible, 1)
        XCTAssertEqual(result.counts.duplicate, 9999)
        XCTAssertEqual(result.duplicateGroups.count, 1)
        XCTAssertEqual(result.duplicateGroups[0].records.count, 10000)
        XCTAssertEqual(result.rows.reduce(0) { $0 + $1.relatedRecords.count }, 10000)
    }

}
