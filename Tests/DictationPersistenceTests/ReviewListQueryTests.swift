import XCTest
import Foundation
import Darwin
import DictationDomain
@testable import DictationPersistence

extension LearningStore {
    // Test-only access uses this actor's existing connection, never a new production path.
    fileprivate func reviewTestSQL(_ sql: String) throws { try db.execute(sql) }
    fileprivate func reviewTestDigest() throws -> String {
        try db.readTransaction {
            let names = try db.rows("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
            var output = try db.rows("SELECT * FROM sqlite_schema ORDER BY name").map { String(describing: $0.fields.sorted { $0.key < $1.key }) }
            for row in names {
                let name = try row.text("name")
                guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw DatabaseError.schemaMismatch }
                output += try db.rows("SELECT * FROM \(name) ORDER BY rowid").map { String(describing: $0.fields.sorted { $0.key < $1.key }) }
            }
            output.append(String(try db.scalar("PRAGMA user_version")))
            return BackupService.hash(Data(output.joined(separator: "\n").utf8))
        }
    }
    fileprivate func reviewTestPlan() throws -> [String] {
        try db.rows("EXPLAIN QUERY PLAN " + Self.bReviewSQL).map { try $0.text("detail") }
    }
}

@MainActor final class ReviewListQueryTests: XCTestCase {
    private func fresh() throws -> (URL, LearningStore) {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        var ancestor = root
        while ancestor.path != "/" {
            guard ancestor.standardizedFileURL.path == ancestor.resolvingSymlinksInPath().path else { throw DatabaseError.invalidLocation }
            ancestor.deleteLastPathComponent()
        }
        let url = try databaseURL()
        guard url.path.hasPrefix(root.path + "/") else { throw DatabaseError.invalidLocation }
        return (url, try LearningStore(databaseURL: url))
    }
    private func round(_ store: LearningStore, correct: Bool) async throws {
        _ = try await answer(store, correct: correct); try await finishQuestion(store)
    }
    func testEmptyBAndLibraryStatistics() async throws {
        let (_, s) = try fresh()
        equal(try await s.fetchBReviewSnapshot().statistics, LibraryStatistics(a: 0,b: 0,c: 0,total: 0))
        _ = try await s.addWord("apple")
        let r = try await s.fetchBReviewSnapshot(); XCTAssertTrue(r.rows.isEmpty); XCTAssertEqual(r.statistics.a, 1)
        try await s.close()
    }
    func testSingleWordUnfinishedErrorAndNoContent() async throws {
        let (_, s) = try fresh(); let word = try await s.addWord("apple").word
        _ = try await answer(s, correct: false)
        let r = try await s.fetchBReviewSnapshot()
        XCTAssertEqual(r.rows.count, 1); XCTAssertEqual(r.rows[0].wordID, word.id)
        XCTAssertEqual(r.rows[0].wrongCount, 1); XCTAssertEqual(r.rows[0].streak, 0)
        equal(try await s.activeSession()?.phase, .feedback)
        try await s.close()
    }
    func testCompleteMembershipAndABCCounts() async throws {
        let (_, s) = try fresh()
        for w in ["apple","window","queue","lead","record","read"] { _ = try await s.addWord(w) }
        var session = try await s.startOrResume()
        for index in 0..<6 {
            let q = try XCTUnwrap(session.currentQuestion)
            _ = try await s.submit(sessionID: session.id, position: index, submissionID: UUID().uuidString, rawInput: index < 2 ? q.spelling : "wrong answer")
            session = try await s.advance(sessionID: session.id, expectedPosition: index)
        }
        _ = try await s.addWord("untouched")
        let r = try await s.fetchBReviewSnapshot()
        XCTAssertEqual(r.statistics, LibraryStatistics(a: 1,b: 4,c: 2,total: 7))
        XCTAssertEqual(r.rows.count, 4); XCTAssertEqual(Set(r.rows.map(\.wordID)).count, 4)
        XCTAssertTrue(r.rows.allSatisfy { $0.wrongCount == 1 && $0.streak == 0 })
        equal(try await s.fetchLibraryStatistics(), r.statistics); try await s.close()
    }
    func testCTransitionReentryAndLifetimeErrors() async throws {
        let (_, s) = try fresh(); _ = try await s.addWord("apple")
        try await round(s, correct: false); try await round(s, correct: false)
        try await round(s, correct: true)
        var r = try await s.fetchBReviewSnapshot(); XCTAssertEqual(r.rows[0].streak, 1); XCTAssertEqual(r.rows[0].wrongCount, 2)
        try await round(s, correct: true)
        let empty = try await s.fetchBReviewSnapshot(); XCTAssertTrue(empty.rows.isEmpty)
        _ = try await answer(s, correct: false)
        r = try await s.fetchBReviewSnapshot(); XCTAssertEqual(r.rows[0].wrongCount, 3); XCTAssertEqual(r.rows[0].streak, 0)
        try await s.close()
    }
    func testUnansweredPositionsDoNotCount() async throws {
        let (_, s) = try fresh(); _ = try await s.addWord("apple"); _ = try await s.addWord("window")
        _ = try await answer(s, correct: false)
        let r = try await s.fetchBReviewSnapshot()
        XCTAssertEqual(r.rows.count, 1); XCTAssertEqual(r.rows[0].wrongCount, 1); XCTAssertEqual(r.statistics.a, 1)
        try await s.close()
    }
    func testContentRevisionsCannotMultiplyErrors() async throws {
        let (_, s) = try fresh(); let word = try await s.addWord("apple").word
        let source = SourceRecord(kind: "test", name: "Synthetic")
        try await s.saveSource(source)
        for _ in 0..<3 { _ = try await s.appendContent(wordID: word.id, sentence: ContentField("Synthetic sentence.", sourceID: source.id)) }
        try await round(s, correct: false)
        equal(try await s.fetchBReviewSnapshot().rows.first?.wrongCount, 1)
        try await s.close()
    }
    func testMissingErrorHistoryIsRejectedNotHidden() async throws {
        let (_, s) = try fresh(); _ = try await s.addWord("apple")
        // CHECK-valid but cross-row-invalid corruption, confined to this new fixture.
        try await s.reviewTestSQL("UPDATE words SET group_code='B',b_correct_streak=1")
        await fails { _ = try await s.fetchBReviewSnapshot() }
        try await s.close()
    }
    func testSchemaRejectsIllegalStreakAndHasNoArchiveFilter() async throws {
        let (_, s) = try fresh(); _ = try await s.addWord("apple"); try await round(s, correct: false)
        await fails { try await s.reviewTestSQL("UPDATE words SET b_correct_streak=2") }
        await fails { try await s.reviewTestSQL("SELECT archived FROM words") }
        equal(try await s.fetchBReviewSnapshot().rows.count, 1); try await s.close()
    }
    func testClosedConnectionFailsExplicitly() async throws {
        let (_, s) = try fresh(); try await s.close()
        do { _ = try await s.fetchBReviewSnapshot(); XCTFail("Expected closed") }
        catch { XCTAssertEqual(error as? DatabaseError, .closed) }
    }
    func testReadOnlyQueryPreservesAllTablesSchemaAndRevision() async throws {
        let (_, s) = try fresh(); _ = try await s.addWord("apple"); try await round(s, correct: false)
        let before = try await s.reviewTestDigest()
        for _ in 0..<10 { _ = try await s.fetchBReviewSnapshot() }
        equal(try await s.reviewTestDigest(), before); try await s.close()
    }
    func testBackupRestoreUsesRestoredHistory() async throws {
        let (url, s) = try fresh(); _ = try await s.addWord("apple"); try await round(s, correct: false)
        let before = try await s.fetchBReviewSnapshot()
        let backup = try await s.createBackup(in: url.deletingLastPathComponent())
        try await round(s, correct: false)
        equal(try await s.fetchBReviewSnapshot().rows[0].wrongCount, 2)
        try await s.close()
        _ = try RestoreCoordinator.restore(from: backup, to: url)
        let reopened = try LearningStore(databaseURL: url, allowCreation: false)
        equal(try await reopened.fetchBReviewSnapshot(), before); try await reopened.close()
    }
}

extension LearningStore {
    /// Bulk fixture: deterministic quota-valid selections, all answers wrong. No disabled constraints.
    fileprivate func reviewPerformanceSeed(words count: Int, events target: Int) throws {
        func spelling(_ index: Int) -> String {
            var n = index, suffix = ""
            repeat { suffix.append(Character(UnicodeScalar(97 + n % 26)!)); n /= 26 } while n > 0
            return "synthetic" + suffix
        }
        try db.transaction {
            for i in 0..<count {
                let text = spelling(i)
                try db.execute("INSERT INTO words(id,original_spelling,word_key,created_at,updated_at) VALUES(?,?,?,0,0)", [.text("w\(i)"),.text(text),.text(text)])
            }
            var a = 0, b: [Int] = [], cursor = 0, events = 0, round = 0
            while events < target {
                let bc = min(b.count, 9)
                let selectedB = (0..<bc).map { b[(cursor + $0) % b.count] }
                if !b.isEmpty { cursor = (cursor + bc) % b.count }
                let ac = min(count-a, 30-bc)
                let selectedA = Array(a..<(a+ac)); a += ac
                let selected = selectedB + selectedA
                guard !selected.isEmpty, events + selected.count <= target else { throw CoreError.invalidState }
                let sid = "round\(round)", time = Int64(round+1)
                try db.execute("INSERT INTO sessions(id,phase,item_count,current_position,rule_version,answer_version,created_at,updated_at,completed_at) VALUES(?,'completed',?,?,1,1,?,?,?)", [.text(sid),.integer(Int64(selected.count)),.integer(Int64(selected.count)),.integer(time),.integer(time),.integer(time)])
                for (position,index) in selected.enumerated() {
                    let group = position < bc ? "B" : "A", word = spelling(index)
                    try db.execute("INSERT INTO session_items(session_id,position,word_id,spelling_snapshot,expected_key,group_at_selection) VALUES(?,?,?,?,?,?)", [.text(sid),.integer(Int64(position)),.text("w\(index)"),.text(word),.text(word),.text(group)])
                    try db.execute("INSERT INTO answer_events(id,session_id,position,submission_id,raw_input,correct,answered_at,before_group,before_streak,after_group,after_streak) VALUES(?,?,?,?,'wrong answer',0,?,?,0,'B',0)", [.text("event\(events)"),.text(sid),.integer(Int64(position)),.text("submission\(events)"),.integer(time),.text(group)])
                    try db.execute("UPDATE words SET group_code='B',b_correct_streak=0,updated_at=? WHERE id=?", [.integer(time),.text("w\(index)")])
                    events += 1
                }
                b += selectedA; round += 1
            }
            guard a == count else { throw CoreError.invalidState }
        }
        try db.checkIntegrity()
        try Self.validateLearningData(db)
        try BackupValidation.checkHistory(db)
        guard try db.scalar("SELECT count(*) FROM words") == count,
              try db.scalar("SELECT count(*) FROM answer_events") == target else { throw CoreError.invalidState }
    }
}

extension ReviewListQueryTests {
    func testPerformanceScalesWithValidatedBulkFixtures() async throws {
        guard ProcessInfo.processInfo.environment["B35_PERFORMANCE"] == "1" else {
            throw XCTSkip("Performance fixtures run separately with explicit B35_PERFORMANCE=1")
        }
        let evidence = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B35_EVIDENCE"]))
        var results: [[String: Any]] = []
        for (n, events) in [(6,6),(1000,10000),(10000,100000)] {
            let (url, s) = try fresh()
            let seedStart = ContinuousClock.now
            try await s.reviewPerformanceSeed(words: n, events: events)
            let seedDuration = seedStart.duration(to: .now)
            let plan = try await s.reviewTestPlan()
            try await s.close()
            let reopened = try LearningStore(databaseURL: url, allowCreation: false)
            var times: [Double] = []
            var usageBefore = rusage(); getrusage(RUSAGE_SELF, &usageBefore)
            for _ in 0..<6 {
                let start = ContinuousClock.now
                let value = try await reopened.fetchBReviewSnapshot()
                let d = start.duration(to: .now).components
                times.append(Double(d.seconds)*1000 + Double(d.attoseconds)/1e15)
                XCTAssertEqual(value.rows.count, n); XCTAssertEqual(value.statistics.b, n)
                XCTAssertEqual(value.rows.reduce(Int64(0)) { $0 + $1.wrongCount }, Int64(events))
                XCTAssertTrue(value.rows.allSatisfy { $0.streak == 0 })
            }
            let followStart = ContinuousClock.now
            let actualEvents = try await reopened.answerCount()
            let follow = followStart.duration(to: .now).components
            XCTAssertEqual(actualEvents, events)
            var usageAfter = rusage(); getrusage(RUSAGE_SELF, &usageAfter)
            results.append(["words":n,"events":events,"bRows":n,"seedAndValidation":String(describing:seedDuration),
                "firstAfterReopenMs":times[0],"warmMs":Array(times.dropFirst()),"plan":plan,
                "followingActorReadMs":Double(follow.seconds)*1000+Double(follow.attoseconds)/1e15,
                "peakRSSBeforeBytes":usageBefore.ru_maxrss,"peakRSSAfterBytes":usageAfter.ru_maxrss,
                "database":url.path])
            try await reopened.close()
            print("B35_PERF words=\(n) events=\(events) firstMs=\(times[0]) warmMs=\(Array(times.dropFirst()))")
        }
        let destination = evidence.appendingPathComponent("performance.json")
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw DatabaseError.existingDestination }
        try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted,.sortedKeys]).write(to: destination, options: .withoutOverwriting)
    }
}
