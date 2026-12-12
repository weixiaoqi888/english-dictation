import Foundation
import XCTest
import DictationDomain
import DictationImport
@testable import DictationPersistence

@MainActor final class PhraseCompatibilityTests: XCTestCase {
    private func read(_ url: URL, _ body: (SQLiteConnection) throws -> Void) throws {
        let db = try SQLiteConnection(url, readOnly: true)
        defer { try? db.close() }
        try body(db)
    }
    private func change(_ url: URL, _ sql: String) throws {
        let db = try SQLiteConnection(url)
        defer { try? db.close() }
        try db.execute(sql)
    }
    private func version(_ url: URL, _ id: String) throws -> Int64 {
        let db = try SQLiteConnection(url, readOnly: true)
        defer { try? db.close() }
        return try db.scalar("SELECT answer_version FROM sessions WHERE id=?", [.text(id)])
    }
    private func importCSV(_ store: LearningStore, _ csv: String, id: String = UUID().uuidString) async throws {
        let file = try await ImportValidator.prepare(Data(csv.utf8))
        let preview = try await store.bindImportPreview(file)
        let selected = Set(file.rows.filter { $0.candidate != nil && $0.disposition != .duplicate }.map(\.recordNumber))
        _ = try await store.confirmImport(preview.review(requestID: id, selected: selected, acknowledged: selected))
    }
    private func finish(_ store: LearningStore) async throws {
        while let session = try await store.activeSession() {
            if session.phase == .answering {
                let q = try XCTUnwrap(session.currentQuestion)
                _ = try await store.submit(sessionID: session.id, position: q.position, submissionID: UUID().uuidString, rawInput: q.spelling)
            }
            try await finishQuestion(store)
        }
    }
    func testLegacyAnsweringAndFeedbackImportPreservesFrozenSession() async throws {
        for feedback in [false, true] {
            let url = try databaseURL(), store = try LearningStore(databaseURL: url)
            try await importCSV(store, "word,meaning_zh\nk,测试旧释义\napple,测试苹果")
            let created = try await store.startOrResume()
            try await store.close()
            // Synthetic legacy fixture, created here; no historical database is copied.
            try change(url, "UPDATE sessions SET answer_version=1")
            let legacy = try LearningStore(databaseURL: url)
            if feedback { _ = try await answer(legacy, correct: false) }
            let frozen = try await legacy.startOrResume()
            try await importCSV(legacy, "word,meaning_zh\nNet  Worth,测试短语释义")
            equal(try await legacy.startOrResume(), frozen)
            equal(try version(url, created.id), 1)
            try await legacy.close()
            let reopened = try LearningStore(databaseURL: url)
            equal(try await reopened.startOrResume(), frozen)
            let backup = try await reopened.createBackup(in: url.deletingLastPathComponent())
            _ = try BackupService.validate(at: backup)
            let destination = try databaseURL()
            _ = try RestoreCoordinator.restore(from: backup, to: destination)
            let restored = try LearningStore(databaseURL: destination)
            equal(try await restored.startOrResume(), frozen)
            equal(try version(destination, created.id), 1)
            try await finish(restored)
            let next = try await restored.startOrResume()
            equal(try version(destination, next.id), 2)
            XCTAssertTrue(next.questions.contains { $0.expectedKey == "net worth" })
            try await restored.close(); try await reopened.close()
        }
    }
    func testMixedVersionReplayUsesSavedUnicodeSemanticsAndRawRetry() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        _ = try await store.addWord("k")
        _ = try await store.startOrResume()
        try await store.close()
        try change(url, "UPDATE sessions SET answer_version=1")
        let mixed = try LearningStore(databaseURL: url)
        let old = try await mixed.startOrResume()
        let v1 = try await mixed.submit(sessionID: old.id, position: 0, submissionID: "legacy", rawInput: "K")
        XCTAssertTrue(v1.correct)
        try await finishQuestion(mixed)
        try await importCSV(mixed, "word,meaning_zh\nNet  Worth,测试净值")
        let next = try await mixed.startOrResume()
        equal(try version(url, next.id), 2)
        while let session = try await mixed.activeSession() {
            let q = try XCTUnwrap(session.currentQuestion)
            let raw = q.expectedKey == "k" ? "K" : " NET   WORTH "
            let request = UUID().uuidString
            let record = try await mixed.submit(sessionID: session.id, position: q.position, submissionID: request, rawInput: raw)
            equal(record.correct, q.expectedKey != "k")
            equal(record.rawInput, raw)
            equal(try await mixed.submit(sessionID: session.id, position: q.position, submissionID: request, rawInput: raw), record)
            await fails { _ = try await mixed.submit(sessionID: session.id, position: q.position, submissionID: request, rawInput: raw + " ") }
            try await finishQuestion(mixed)
        }
        try read(url) { db in
            try LearningStore.validateLearningData(db)
            try BackupValidation.checkHistory(db)
            equal(try db.scalar("PRAGMA user_version"), 2)
            equal(try db.scalar("SELECT count(*) FROM sessions WHERE rule_version!=1"), 0)
            equal(try db.scalar("SELECT count(*) FROM import_batches WHERE rule_version!=1"), 0)
            equal(try db.scalar("SELECT count(*) FROM pragma_table_info('answer_events') WHERE name='normalized_answer'"), 0)
        }
        let backup = try await mixed.createBackup(in: url.deletingLastPathComponent())
        let hash = try BackupFiles.digestFile(backup.appendingPathComponent("learning.sqlite")).sha256
        _ = try BackupService.validate(at: backup)
        let destination = try databaseURL()
        _ = try RestoreCoordinator.restore(from: backup, to: destination)
        equal(try BackupFiles.digestFile(backup.appendingPathComponent("learning.sqlite")).sha256, hash)
        let restored = try LearningStore(databaseURL: destination)
        equal(try await restored.session(id: old.id).answers, [v1])
        try read(destination) { try BackupValidation.checkHistory($0) }
        try await restored.close(); try await mixed.close()
    }
    func testOldOnlyBackupAndLongDirectRecordRemainReadable() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let long = String(repeating: "a", count: 300)
        _ = try await store.addWord(long)
        _ = try await store.startOrResume()
        try await store.close()
        try change(url, "UPDATE sessions SET answer_version=1")
        let legacy = try LearningStore(databaseURL: url)
        _ = try await answer(legacy, correct: true)
        let frozen = try await legacy.activeSession()
        let backup = try await legacy.createBackup(in: url.deletingLastPathComponent())
        _ = try BackupService.validate(at: backup)
        let destination = try databaseURL()
        _ = try RestoreCoordinator.restore(from: backup, to: destination)
        let restored = try LearningStore(databaseURL: destination)
        equal(try await restored.activeSession(), frozen)
        equal(try await restored.allWords()[0].spelling, long)
        try await restored.close(); try await legacy.close()
    }
    func testDuplicatePhraseProtectsAllExistingBusinessData() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        try await importCSV(store, "word,meaning_zh,source_name\nNet  Worth,测试原释义,TEST_SOURCE")
        _ = try await answer(store, correct: false); try await finishQuestion(store)
        _ = try await answer(store, correct: true)
        let frozen = try await store.activeSession()
        let before = try RestoreCoordinator.logicalDigest(url)
        let original = try await store.allWords()[0]
        let duplicate = try await store.addWord(" NET WORTH ")
        equal(duplicate.word, original); XCTAssertFalse(duplicate.inserted)
        let file = try await ImportValidator.prepare(Data("word,meaning_zh,source_name\nnet worth,测试新释义,TEST_OTHER".utf8))
        let preview = try await store.bindImportPreview(file)
        XCTAssertThrowsError(try preview.review(requestID: "duplicate", selected: [2], acknowledged: [2]))
        equal(try RestoreCoordinator.logicalDigest(url), before)
        equal(try await store.activeSession(), frozen)
        equal(original.state, try LearningState(group: .b, streak: 1))
        try await store.close()
    }
    func testUnknownVersionsAndTamperedSnapshotsRejected() async throws {
        for sql in ["UPDATE sessions SET answer_version=99", "UPDATE sessions SET rule_version=99", "UPDATE session_items SET expected_key='bad'", "UPDATE sessions SET answer_version=1"] {
            let url = try databaseURL(), store = try LearningStore(databaseURL: url)
            _ = try await store.addWord("Net  Worth")
            _ = try await store.startOrResume()
            try await store.close()
            try change(url, sql)
            XCTAssertThrowsError(try LearningStore(databaseURL: url))
            try read(url) { db in XCTAssertThrowsError(try LearningStore.validateLearningData(db)) }
        }
    }
    func testTamperedCorrectFlagRejectedByHistoryReplay() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        _ = try await store.addWord("net worth")
        _ = try await answer(store, correct: true)
        try await store.close()
        try change(url, "UPDATE answer_events SET correct=0")
        try read(url) { db in XCTAssertThrowsError(try BackupValidation.checkHistory(db)) }
    }
    func testPhraseImportRollbackReceiptAndStoredMeaning() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let file = try await ImportValidator.prepare(Data("word,meaning_zh\nHold  Off,测试延后\nGet out of the way,测试让开".utf8))
        let preview = try await store.bindImportPreview(file)
        let request = try preview.review(requestID: "phrase-transaction", selected: [2,3], acknowledged: [2,3])
        let before = try RestoreCoordinator.logicalDigest(url)
        for point: ImportWritePoint in [.afterSource(0), .afterWord(0), .afterContent(0), .afterBatch] {
            await fails {
                _ = try await store.confirmImport(request) { current in
                    if current == point { throw CoreError.invalidState }
                }
            }
            equal(try RestoreCoordinator.logicalDigest(url), before)
        }
        let result = try await store.confirmImport(request)
        let after = try RestoreCoordinator.logicalDigest(url)
        equal(result.insertedCount, 2)
        equal(try await store.confirmImport(request), result)
        equal(try RestoreCoordinator.logicalDigest(url), after)
        try await store.close()
        let reopened = try LearningStore(databaseURL: url)
        equal(try await reopened.importReceipt(requestID: request.requestID, confirmationSHA256: request.confirmationSHA256), result)
        try read(url) { db in
            let row = try XCTUnwrap(db.rows("SELECT w.original_spelling,c.meaning FROM words w JOIN word_content c ON c.word_id=w.id WHERE w.word_key='hold off'").first)
            equal(try row.text("original_spelling"), "Hold  Off")
            equal(try row.text("meaning"), "测试延后")
            equal(try db.scalar("SELECT count(*) FROM pragma_foreign_key_check"), 0)
        }
        try await reopened.close()
    }

    func testPhraseTransitionAndWrongInputsPersistVerbatim() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let word = try await store.addWord("Net  Worth").word
        let cases: [(String, WordGroup, Int)] = [("net\tworth", .b, 0), ("NET WORTH", .b, 1), ("net   worth", .c, 0), ("中文", .b, 0), ("net\u{a0}worth", .b, 0)]
        for (raw, group, streak) in cases {
            let session = try await store.startOrResume()
            equal(session.questions.count, 1)
            let record = try await store.submit(sessionID: session.id, position: 0, submissionID: UUID().uuidString, rawInput: raw)
            equal(record.rawInput, raw)
            equal(try await store.word(id: word.id).state, try LearningState(group: group, streak: streak))
            try await finishQuestion(store)
        }
        let backup = try await store.createBackup(in: url.deletingLastPathComponent())
        equal(try BackupService.validate(at: backup).statistics.answers, 5)
        try await store.close()
    }
}
