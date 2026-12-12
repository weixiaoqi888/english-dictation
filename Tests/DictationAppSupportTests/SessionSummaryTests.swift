import XCTest
import Foundation
import DictationDomain
import DictationPersistence
@testable import DictationAppSupport

final class SessionSummaryTests: XCTestCase {
    private func snapshot(_ n: Int = 6, correct: Int = 4, id: String = "round") throws -> SessionSnapshot {
        let state = try LearningState(group: .a)
        return SessionSnapshot(id: id, answerVersion: 1, phase: .completed, currentPosition: n,
            questions: (0..<n).map { Question(position: $0, wordID: "w\($0)", spelling: "sample", expectedKey: "sample", groupAtSelection: .a, contentID: nil) },
            answers: (0..<n).map { AnswerRecord(id: "e\($0)", sessionID: id, submissionID: "s\($0)", rawInput: "synthetic", position: $0, correct: $0 < correct, before: state, after: state, answeredAt: 0) })
    }
    private func changed(_ s: SessionSnapshot, phase: SessionPhase? = nil, position: Int? = nil,
                         questions: [Question]? = nil, answers: [AnswerRecord]? = nil) -> SessionSnapshot {
        SessionSnapshot(id: s.id, answerVersion: s.answerVersion, phase: phase ?? s.phase, currentPosition: position ?? s.currentPosition,
                        questions: questions ?? s.questions, answers: answers ?? s.answers)
    }
    private func answer(_ a: AnswerRecord, id: String? = nil, session: String? = nil, submission: String? = nil, position: Int? = nil) -> AnswerRecord {
        AnswerRecord(id: id ?? a.id, sessionID: session ?? a.sessionID, submissionID: submission ?? a.submissionID,
                     rawInput: a.rawInput, position: position ?? a.position, correct: a.correct, before: a.before, after: a.after, answeredAt: a.answeredAt)
    }
    private func rejects(_ s: SessionSnapshot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try SessionResultSummary.make(from: s), file: file, line: line) {
            XCTAssertEqual($0 as? SessionSummaryError, .invalidSnapshot, file: file, line: line)
        }
    }
    func testThirtySixteenAndExpectedPercentage() throws {
        let r = try SessionResultSummary.make(from: snapshot(30, correct: 16))
        XCTAssertEqual(r.total, 30); XCTAssertEqual(r.correct, 16); XCTAssertEqual(r.incorrect, 14)
        XCTAssertEqual(r.ratio, 16.0 / 30.0)
        XCTAssertEqual((r.ratio * 1000).rounded() / 10, 53.3)
    }
    func testSixFourAndExpectedPercentage() throws {
        let r = try SessionResultSummary.make(from: snapshot())
        XCTAssertEqual(r.total, 6); XCTAssertEqual(r.correct, 4); XCTAssertEqual(r.incorrect, 2)
        XCTAssertEqual(r.ratio, 4.0 / 6.0); XCTAssertEqual((r.ratio * 1000).rounded() / 10, 66.7)
    }
    func testAllCorrectWrongAndSingleQuestions() throws {
        for n in [1,6,30] { for c in [0,n] {
            let r = try SessionResultSummary.make(from: snapshot(n, correct: c))
            XCTAssertEqual(r.correct, c); XCTAssertEqual(r.incorrect, n-c); XCTAssertEqual(r.ratio, c == 0 ? 0 : 1)
        } }
    }
    func testRoundsIndependentAndRepeatedProjectionStable() throws {
        let a = try snapshot(), b = try snapshot(30, correct: 1, id: "other")
        let first = try SessionResultSummary.make(from: a)
        XCTAssertEqual(try SessionResultSummary.make(from: b).correct, 1)
        for _ in 0..<20 { XCTAssertEqual(try SessionResultSummary.make(from: a), first) }
    }
    func testEmptyAndTooManyQuestions() throws { rejects(try snapshot(0)); rejects(try snapshot(31)) }
    func testNonCompletedPhases() throws {
        let s = try snapshot(); rejects(changed(s, phase: .answering)); rejects(changed(s, phase: .feedback))
    }
    func testWrongCurrentPosition() throws {
        let s = try snapshot(); for p in [-1,0,5,7] { rejects(changed(s, position: p)) }
    }
    func testMissingAndExtraAnswers() throws {
        let s = try snapshot(); rejects(changed(s, answers: Array(s.answers.dropLast())))
        rejects(changed(s, answers: s.answers + [s.answers[0]]))
    }
    func testDuplicateAndOutOfRangeAnswerPositions() throws {
        let s = try snapshot()
        for p in [-1,1,6] { var a = s.answers; a[0] = answer(a[0], position: p); rejects(changed(s, answers: a)) }
    }
    func testCrossRoundAnswers() throws {
        let s = try snapshot(); var a = s.answers; a[0] = answer(a[0], session: "other"); rejects(changed(s, answers: a))
    }
    func testDuplicateEventAndSubmissionIDs() throws {
        let s = try snapshot(); var a = s.answers
        a[0] = answer(a[0], id: a[1].id); rejects(changed(s, answers: a))
        a = s.answers; a[0] = answer(a[0], submission: a[1].submissionID); rejects(changed(s, answers: a))
    }
    func testInvalidQuestionPositionsAndDuplicateWords() throws {
        let s = try snapshot()
        for p in [-1,1,6] { var q = s.questions
            q[0] = Question(position: p, wordID: "w0", spelling: "sample", expectedKey: "sample", groupAtSelection: .a, contentID: nil)
            rejects(changed(s, questions: q))
        }
        var q = s.questions
        q[0] = Question(position: 0, wordID: q[1].wordID, spelling: "sample", expectedKey: "sample", groupAtSelection: .a, contentID: nil)
        rejects(changed(s, questions: q))
    }
    func testUnorderedCompleteSnapshotUsesPositionsNotArrayOrder() throws {
        let s = try snapshot()
        XCTAssertEqual(try SessionResultSummary.make(from: changed(s, questions: s.questions.reversed(), answers: s.answers.reversed())), try SessionResultSummary.make(from: s))
    }
    @MainActor func testRealTransactionsFeedbackAndCompletedReopen() async throws {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        var ancestor = root
        while ancestor.path != "/" {
            XCTAssertEqual(ancestor.standardizedFileURL.path, ancestor.resolvingSymlinksInPath().path)
            ancestor.deleteLastPathComponent()
        }
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("summary.sqlite")
        let store = try LearningStore(databaseURL: url)
        for word in ["apple","window","read","lead","record","queue"] { _ = try await store.addWord(word) }
        var s = try await store.startOrResume()
        let id = s.id
        for index in 0..<6 {
            let q = try XCTUnwrap(s.currentQuestion)
            _ = try await store.submit(sessionID: id, position: index, submissionID: UUID().uuidString, rawInput: index < 4 ? q.spelling : "wrong answer")
            let feedback = try await store.session(id: id)
            rejects(feedback)
            s = try await store.advance(sessionID: id, expectedPosition: index)
        }
        let result = try SessionResultSummary.make(from: s)
        XCTAssertEqual(result.correct, 4); XCTAssertEqual(result.incorrect, 2)
        let count = try await store.answerCount(); XCTAssertEqual(count, 6)
        try await store.close()
        let reopened = try LearningStore(databaseURL: url, allowCreation: false)
        let saved = try await reopened.session(id: id)
        XCTAssertEqual(try SessionResultSummary.make(from: saved), result)
        let active = try await reopened.activeSession(); XCTAssertNil(active)
        let next = try await reopened.startOrResume(); XCTAssertNotEqual(next.id, id)
        let after = try await reopened.answerCount(); XCTAssertEqual(after, 6)
        try await reopened.close()
    }
}
