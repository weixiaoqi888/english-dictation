import Foundation
import XCTest
import DictationDomain
@testable import DictationImport

@MainActor final class WordCSVEncoderTests: XCTestCase {
    private func word(_ spelling: String, id: String? = nil, group: WordGroup = .a) throws -> WordRecord {
        let identity = try WordIdentity.validateLearningUnit(spelling)
        return try WordRecord(id: id ?? identity.key, spelling: spelling, key: identity.key, state: LearningState(group: group))
    }
    private func letters(_ n: Int) -> String {
        var n = n, s = ""
        repeat { s = String(UnicodeScalar(97 + n % 26)!) + s; n /= 26 } while n > 0
        return s
    }
    func testEmptyAndSingleExactBytes() throws {
        let empty = try WordCSVEncoder.encode([])
        XCTAssertEqual(empty.data, Data([119,111,114,100,10]))
        XCTAssertEqual(empty.recordCount, 0); XCTAssertTrue(empty.isWithinImportLimits)
        XCTAssertEqual(try WordCSVEncoder.encode([word("Apple")]).data, Data("word\nApple\n".utf8))
    }
    func testAllGroupsOriginalSpellingStableOrderAndNoExtraFields() throws {
        let words = try [word("Net  Worth", group: .b), word("don't", group: .c), word("Apple"), word("self-control", group: .c)]
        let result = try WordCSVEncoder.encode(words)
        XCTAssertEqual(result.data, Data("word\nApple\ndon't\nNet  Worth\nself-control\n".utf8))
        XCTAssertEqual(result.recordCount, 4)
        XCTAssertEqual(try WordCSVEncoder.encode(words.reversed()), result)
        XCTAssertFalse(result.data.starts(with: [0xef,0xbb,0xbf]))
        XCTAssertFalse(result.data.contains(13)); XCTAssertEqual(result.data.last, 10)
        let rows = try CSVParser.parse(result.data)
        XCTAssertTrue(rows.allSatisfy { $0.fields.count == 1 })
    }
    func testGenericEscapingIsSeparateFromTargetGrammar() throws {
        for (input, expected) in [("a,b", "\"a,b\""), ("a\"b", "\"a\"\"b\""), ("a\nb", "\"a\nb\""), ("a\r\nb", "\"a\r\nb\""), ("中文", "中文"), ("", "")] {
            XCTAssertEqual(WordCSVEncoder.escapedField(input), expected)
            let rows = try CSVParser.parse(Data(("word\n" + expected + "\n").utf8))
            XCTAssertEqual(rows.last?.fields, [input])
        }
        XCTAssertEqual(WordCSVEncoder.escapedField("a\rb"), "\"a\rb\"")
        for bad in ["a,b", "a\"b", "a\nb", "中文", "123", "can’t"] {
            let record = try WordRecord(id: "bad", spelling: bad, key: bad, state: LearningState(group: .a))
            XCTAssertThrowsError(try WordCSVEncoder.encode([record]))
        }
    }
    func testInvalidIdentityAndDuplicatesFailWithoutSilentlyDroppingRows() throws {
        let a = try word("Apple", id: "same")
        XCTAssertThrowsError(try WordCSVEncoder.encode([a, word("Pear", id: "same")]))
        XCTAssertThrowsError(try WordCSVEncoder.encode([a, word("APPLE", id: "other")]))
        let wrongKey = WordRecord(id: "bad", spelling: a.spelling, key: "pear", state: a.state)
        XCTAssertThrowsError(try WordCSVEncoder.encode([wrongKey]))
        XCTAssertThrowsError(try WordCSVEncoder.encode([word("apple", id: "")]))
    }
    func testWithinLimitsReimportPreservesSpellingAndKeys() async throws {
        let words = try [word("Net  Worth"), word("don't"), word("self-control"), word(String(repeating: "a", count: 256))]
        let result = try WordCSVEncoder.encode(words)
        XCTAssertTrue(result.isWithinImportLimits)
        let preview = try await ImportValidator.prepare(result.data)
        XCTAssertEqual(preview.counts.invalid, 0)
        let candidates = preview.rows.compactMap(\.candidate)
        XCTAssertEqual(candidates.map(\.spelling), words.sorted { $0.key < $1.key }.map(\.spelling))
        XCTAssertEqual(candidates.map(\.comparisonKey), words.sorted { $0.key < $1.key }.map(\.key))
    }
    func testHistoricalLongRecordsExportWholeWithFieldDiagnostics() async throws {
        for length in [256,257,300,65536,65537] {
            let spelling = String(repeating: "a", count: length)
            let result = try WordCSVEncoder.encode([word(spelling, id: "long")])
            XCTAssertEqual(result.data, Data(("word\n" + spelling + "\n").utf8))
            XCTAssertEqual(result.recordCount, 1)
            XCTAssertEqual(result.importLimits.contains(.wordFieldTooLong(wordID: "long", bytes: length)), length > 256)
            XCTAssertEqual(result.importLimits.contains(.parserFieldTooLong(wordID: "long", bytes: length)), length > 65536)
            if length <= 65536 {
                XCTAssertEqual(try CSVParser.parse(result.data)[1].fields[0], spelling)
                let preview = try await ImportValidator.prepare(result.data)
                XCTAssertEqual(preview.counts.invalid, length > 256 ? 1 : 0)
            } else { XCTAssertThrowsError(try CSVParser.parse(result.data)) }
        }
    }
    func testRecordLimitDiagnosticDoesNotOmitRecords() throws {
        let words = try (0...100000).map { try word("sample " + letters($0)) }
        let atLimit = try WordCSVEncoder.encode(Array(words.dropLast()))
        XCTAssertTrue(atLimit.isWithinImportLimits)
        XCTAssertEqual(try CSVParser.parse(atLimit.data).count, 100001)
        let over = try WordCSVEncoder.encode(words)
        XCTAssertEqual(over.recordCount, 100001)
        XCTAssertEqual(over.data.filter { $0 == 10 }.count, 100002)
        XCTAssertEqual(over.importLimits, [.tooManyRecords(count: 100001)])
        XCTAssertThrowsError(try CSVParser.parse(over.data))
    }
    func testFileLimitDiagnosticDoesNotOmitOrTruncate() throws {
        let words = try (0..<42000).map { n in
            let suffix = letters(n)
            return try word(String(repeating: "a", count: 255 - suffix.count) + " " + suffix)
        }
        let result = try WordCSVEncoder.encode(words)
        XCTAssertEqual(result.recordCount, 42000)
        XCTAssertEqual(result.data.count, 5 + 42000 * 257)
        XCTAssertEqual(result.importLimits, [.fileTooLarge(bytes: result.data.count)])
        XCTAssertThrowsError(try CSVParser.parse(result.data))
        XCTAssertEqual(result.data.filter { $0 == 10 }.count, 42001)
    }
    func testSavedEdgeWhitespaceIsPreservedAndDiagnosed() throws {
        let result = try WordCSVEncoder.encode([word(" Apple ")])
        XCTAssertEqual(result.data, Data("word\n Apple \n".utf8))
        XCTAssertEqual(result.importLimits, [.edgeWhitespaceWouldBeTrimmed(wordID: "apple")])
    }
}
