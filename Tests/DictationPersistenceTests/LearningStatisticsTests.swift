import XCTest
import Foundation
@testable import DictationPersistence

@MainActor final class LearningStatisticsTests: XCTestCase {
    private func eq<T: Equatable>(_ a: T, _ b: T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a, b, file: file, line: line)
    }
    private func fresh() throws -> (URL, LearningStore) {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        guard root.path == root.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let dir = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("learning.sqlite")
        return (url, try LearningStore(databaseURL: url))
    }
    private var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(secondsFromGMT: 0)!; return c }
    private var now: Date { utc.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))! }
    private func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded(.down)) }
    private func answer(_ store: LearningStore, at time: Int64, correct: Bool, complete: Int64?) async throws -> String {
        let s = try await store.startOrResume(), q = try XCTUnwrap(s.currentQuestion)
        _ = try await store.submit(sessionID: s.id, position: q.position, submissionID: UUID().uuidString, rawInput: correct ? q.spelling : "xyz")
        if complete != nil { _ = try await store.advance(sessionID: s.id, expectedPosition: q.position) }
        try await store.statisticsTestTimes(sessionID: s.id, answer: time, completion: complete)
        return s.id
    }
    func testAllFourRangesInclusiveStartsAndReadTimeCutoff() async throws {
        let (url, store) = try fresh(); _ = try await store.addWord("apple")
        let end = ms(now)
        let s7 = ms(try XCTUnwrap(LearningStatisticsRange.week.startDate(at: now, calendar: utc)))
        let s30 = ms(try XCTUnwrap(LearningStatisticsRange.month.startDate(at: now, calendar: utc)))
        let s90 = ms(try XCTUnwrap(LearningStatisticsRange.quarter.startDate(at: now, calendar: utc)))
        let times = [s90 - 30 * 86400000, s90 - 1, s90, s30 - 1, s30, s7 - 1, s7, end, end + 1]
        for (i, time) in times.enumerated() { _ = try await answer(store, at: time, correct: i % 2 == 0, complete: time) }
        let before = try RestoreCoordinator.logicalDigest(url)
        for (range, expected) in [(LearningStatisticsRange.week, Int64(2)), (.month,4), (.quarter,6), (.all,8)] {
            let result = try await store.fetchLearningStatistics(range: range, now: now, calendar: utc)
            eq(result.answers, expected); eq(result.correct, expected / 2); eq(result.incorrect, expected / 2)
            eq(result.completedSessions, expected); eq(result.accuracy, 0.5)
        }
        eq(try RestoreCoordinator.logicalDigest(url), before)
        try await store.close()
    }
    func testUnfinishedAnswersCountAndCompletionUsesOwnTimestamp() async throws {
        let (_, store) = try fresh(); _ = try await store.addWord("apple")
        let start = ms(try XCTUnwrap(LearningStatisticsRange.week.startDate(at: now, calendar: utc)))
        _ = try await answer(store, at: start - 1, correct: true, complete: ms(now))
        _ = try await answer(store, at: ms(now), correct: false, complete: nil)
        let result = try await store.fetchLearningStatistics(range: .week, now: now, calendar: utc)
        eq(result.answers, 1); eq(result.correct, 0); eq(result.incorrect, 1); eq(result.completedSessions, 1)
        eq(result.accuracy, 0)
        try await store.close()
    }
    func testEmptyAndClosedStoreAreDistinct() async throws {
        let (_, store) = try fresh()
        let result = try await store.fetchLearningStatistics(range: .all, now: now, calendar: utc)
        eq(result.answers, 0); eq(result.completedSessions, 0); XCTAssertNil(result.accuracy)
        try await store.close()
        do { _ = try await store.fetchLearningStatistics(range: .all); XCTFail("Closed store must throw, not report zero") } catch {}
    }
    func testCalendarDaysSurviveDSTAndYearBoundary() throws {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        for (month, day, expectedHours) in [(3,10,143), (11,3,145)] {
            let end = try XCTUnwrap(c.date(from: DateComponents(year: 2026, month: month, day: day)))
            let start = try XCTUnwrap(LearningStatisticsRange.week.startDate(at: end, calendar: c))
            eq(Int(end.timeIntervalSince(start) / 3600), expectedHours)
            eq(c.component(.hour, from: start), 0)
        }
        let end = try XCTUnwrap(c.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 12)))
        let start = try XCTUnwrap(LearningStatisticsRange.week.startDate(at: end, calendar: c))
        eq(c.dateComponents([.year,.month,.day], from: start), DateComponents(year: 2026, month: 12, day: 27))
        XCTAssertNil(try LearningStatisticsRange.all.startDate(at: end, calendar: c))
    }
    func testRestoreReplacesStatisticsRatherThanCombiningHistories() async throws {
        let (source, store) = try fresh(); _ = try await store.addWord("apple")
        _ = try await answer(store, at: ms(now), correct: false, complete: ms(now))
        let backup = try await store.createBackup(in: source.deletingLastPathComponent()); try await store.close()
        let (target, old) = try fresh(); _ = try await old.addWord("window")
        for _ in 0..<3 { _ = try await answer(old, at: ms(now), correct: true, complete: ms(now)) }
        try await old.close(); _ = try RestoreCoordinator.restore(from: backup, to: target)
        let restored = try LearningStore(databaseURL: target)
        let result = try await restored.fetchLearningStatistics(range: .all, now: now, calendar: utc)
        eq(result.answers, 1); eq(result.correct, 0); eq(result.completedSessions, 1)
        try await restored.close()
    }
    func testRepeatedReadsAndReopenDoNotAddCounts() async throws {
        let (url, store) = try fresh(); _ = try await store.addWord("apple")
        _ = try await answer(store, at: ms(now), correct: true, complete: nil)
        let first = try await store.fetchLearningStatistics(range: .all, now: now, calendar: utc)
        for _ in 0..<3 { eq(try await store.fetchLearningStatistics(range: .all, now: now, calendar: utc), first) }
        try await store.close(); let reopened = try LearningStore(databaseURL: url)
        eq(try await reopened.fetchLearningStatistics(range: .all, now: now, calendar: utc), first)
        try await reopened.close()
    }
}
extension LearningStore {
    fileprivate func statisticsTestTimes(sessionID: String, answer: Int64, completion: Int64?) throws {
        try db.transaction {
            try db.execute("UPDATE answer_events SET answered_at=? WHERE session_id=?", [.integer(answer), .text(sessionID)])
            try db.execute("UPDATE sessions SET created_at=?, updated_at=?, completed_at=? WHERE id=?", [.integer(answer), .integer(completion ?? answer), completion.map(SQLValue.integer) ?? .null, .text(sessionID)])
        }
    }
}
