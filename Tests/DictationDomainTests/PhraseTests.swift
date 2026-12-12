import Foundation
import XCTest
@testable import DictationDomain

final class PhraseTests: XCTestCase {
    func testLearningUnitGrammarAndOriginalSpelling() throws {
        for raw in ["apple", "don't", "self-control", "hold off", "net worth", "net  worth", "get out of the way", "the opposite is true", "don't hold-off"] {
            XCTAssertEqual(try WordIdentity.validateLearningUnit(raw).spelling, raw)
        }
        let value = try WordIdentity.validateLearningUnit("\t Net  Worth \n")
        XCTAssertEqual(value.spelling, "Net  Worth")
        XCTAssertEqual(value.key, "net worth")
        for raw in ["", " \t\n", "123", "café", "can’t", "keep track of...", "turn ... on its head", "net\tworth", "net\nworth", "net\rworth", "net\u{a0}worth", "net\u{2003}worth", "apple\n!", "apple\0", "-apple", "apple-", "a--b", "a''b", "a - b", "Ａpple"] {
            XCTAssertThrowsError(try WordIdentity.validateLearningUnit(raw), raw)
        }
        for scalar in 0...31 {
            let raw = "apple" + String(UnicodeScalar(scalar)!) + "worth"
            XCTAssertThrowsError(try WordIdentity.validateLearningUnit(raw), "control \(scalar)")
        }
        XCTAssertThrowsError(try WordIdentity.validate("two words"))
        XCTAssertEqual(try WordIdentity.validateLearningUnit(String(repeating: "a", count: 1000)).key.count, 1000)
    }

    func testVersionTwoStrictMatchingAndArbitraryWrongAnswers() throws {
        for raw in ["Net Worth", " net worth ", "net  worth", "\tNET   WORTH\n"] {
            XCTAssertTrue(try AnswerEvaluator.isCorrect(raw, expectedKey: "net worth", version: 2))
        }
        for raw in ["networth", "worth net", "net worths", "net\tworth", "net\u{a0}worth", "net\nworth", "net-worth", "中文", "123", "\0", "Ｎet worth"] {
            XCTAssertFalse(try AnswerEvaluator.isCorrect(raw, expectedKey: "net worth", version: 2))
        }
        XCTAssertFalse(try AnswerEvaluator.isCorrect("can’t", expectedKey: "can't", version: 2))
        XCTAssertFalse(try AnswerEvaluator.isCorrect("self control", expectedKey: "self-control", version: 2))
        XCTAssertFalse(try AnswerEvaluator.isCorrect("NET  WORTH", expectedKey: "net  worth", version: 2))
        for raw in ["", "\t\n", " \u{a0} "] {
            for version in [1, 2] { XCTAssertThrowsError(try AnswerEvaluator.isCorrect(raw, expectedKey: "apple", version: version)) }
        }
        XCTAssertThrowsError(try AnswerEvaluator.isCorrect("", expectedKey: "apple", version: 99)) {
            XCTAssertEqual($0 as? AnswerEvaluationError, .unsupportedVersion(99))
        }
        XCTAssertThrowsError(try AnswerEvaluator.validateSnapshot("net worth", version: 1))
        XCTAssertEqual(try AnswerEvaluator.validateSnapshot("Net  Worth", version: 2).key, "net worth")
        XCTAssertThrowsError(try AnswerEvaluator.validateSnapshot("apple", version: 99))
    }

    func testLegacyDifferentialAndUnicodeBoundary() throws {
        let alphabet = ["a", "B", "'", "-", " ", "\t", "\n", "\0", "K", "İ", "É", "\u{a0}"]
        for a in alphabet { for b in alphabet { for c in alphabet {
            let raw = a + b + c
            let legacy = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            XCTAssertEqual(WordIdentity.comparisonKey(raw), legacy)
            for expected in ["a", "b", "k", "a-b", "a'b", "a b", "é", ""] {
                if legacy.isEmpty { XCTAssertThrowsError(try AnswerEvaluator.isCorrect(raw, expectedKey: expected, version: 1)) }
                else { XCTAssertEqual(try AnswerEvaluator.isCorrect(raw, expectedKey: expected, version: 1), legacy == expected) }
            }
        } } }
        XCTAssertTrue(try AnswerEvaluator.isCorrect("K", expectedKey: "k", version: 1))
        XCTAssertFalse(try AnswerEvaluator.isCorrect("K", expectedKey: "k", version: 2))
        for word in ["Apple", "DON'T", "self-control", String(repeating: "Z", count: 300)] {
            XCTAssertEqual(try WordIdentity.validate(word).key, try WordIdentity.validateLearningUnit(word).key)
        }
        XCTAssertEqual(AnswerEvaluator.version, 1)
        XCTAssertEqual(WordIdentity.version, 1)
        XCTAssertEqual(AnswerEvaluator.supportedVersions, [1, 2])
    }

    func testIndependentLiteralSearch() {
        XCTAssertEqual(WordIdentity.searchKey("\t Net  WORTH \n"), "net worth")
        XCTAssertTrue(WordIdentity.matchesSearch("Net  Worth", query: "T  W"))
        XCTAssertTrue(WordIdentity.matchesSearch("Net Worth", query: " \t"))
        XCTAssertFalse(WordIdentity.matchesSearch("Net Worth", query: "n.*"))
        XCTAssertTrue(WordIdentity.matchesSearch("a.* B", query: ".*"))
        XCTAssertFalse(WordIdentity.matchesSearch("Net Worth", query: "net\tworth"))
        XCTAssertEqual(WordIdentity.searchKey("É K"), "É K")
        XCTAssertEqual(WordIdentity.comparisonKey("Net  Worth"), "net  worth")
    }
}
