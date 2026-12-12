import Foundation
import XCTest
@testable import DictationImport

@MainActor final class PhraseImportTests: XCTestCase {
    func testPhraseDuplicatesConflictAndMeaningPreserved() async throws {
        let csv = "word,meaning_zh\nNet  Worth,测试原释义\nnet worth,测试原释义\nNET WORTH,测试另一释义\nnetworth,测试独立\nself-control,测试连字符\nself control,测试空格"
        let preview = try await ImportValidator.prepare(Data(csv.utf8))
        XCTAssertEqual(preview.counts.invalid, 0)
        XCTAssertEqual(preview.duplicateGroups.count, 1)
        XCTAssertTrue(preview.duplicateGroups[0].hasConflict)
        XCTAssertEqual(preview.rows[0].candidate?.spelling, "Net  Worth")
        XCTAssertEqual(preview.rows[0].candidate?.comparisonKey, "net worth")
        XCTAssertEqual(preview.rows[0].candidate?.values[.meaning], "测试原释义")
        XCTAssertThrowsError(try PreviewSelection.review(preview, selected: [2,3], acknowledged: [2,3]))
        XCTAssertEqual(try PreviewSelection.review(preview, selected: [2,5,6,7], acknowledged: [2,5,6,7]).candidates.count, 4)
    }
    func testPhraseRawByteLimitBeforeTrimAndNoTruncation() async throws {
        let exact = "a " + String(repeating: "b", count: 254)
        let valid = try await ImportValidator.prepare(Data(("word,meaning_zh\n" + exact + ",测试释义").utf8))
        XCTAssertEqual(valid.rows[0].candidate?.spelling, exact)
        for raw in [exact + "b", " " + exact, exact + " "] {
            let invalid = try await ImportValidator.prepare(Data(("word\n" + raw).utf8))
            XCTAssertEqual(invalid.counts.invalid, 1)
            XCTAssertTrue(invalid.rows[0].issues.contains { $0.code == .fieldTooLong })
        }
    }
    func testInternalWhitespaceAndPunctuationRemainInvalidCSV() async throws {
        for raw in ["net\tworth", "net\nworth", "net\r\nworth", "net\u{a0}worth", "can’t", "keep track of...", "turn ... on its head", "a\0b"] {
            let preview = try await ImportValidator.prepare(Data(("word\n\"" + raw + "\"").utf8))
            XCTAssertEqual(preview.counts.invalid, 1, raw)
        }
        do {
            _ = try await ImportValidator.prepare(Data("word\n\"net\rworth\"".utf8))
            XCTFail("Bare CR must be rejected by CSV parser")
        } catch let error as CSVFailure { XCTAssertEqual(error.code, .bareCR) }
        let preview = try await ImportValidator.prepare(Data("word\nNet  Worth\nnet worth\nNET WORTH".utf8))
        XCTAssertEqual(preview.counts.duplicate, 2)
        XCTAssertFalse(preview.duplicateGroups[0].hasConflict)
    }
}
