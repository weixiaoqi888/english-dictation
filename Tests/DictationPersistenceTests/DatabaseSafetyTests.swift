import XCTest
import Foundation
@testable import DictationPersistence
import DictationDomain

@MainActor final class DatabaseSafetyTests: XCTestCase {
    func testCorruptAndEmptyExistingDatabasesAreNotOverwritten() throws {
        for data in [Data("NOT A SQLITE DATABASE".utf8),Data()] {
            let url = try databaseURL()
            try data.write(to:url,options:.withoutOverwriting)
            XCTAssertThrowsError(try LearningStore(databaseURL:url))
            equal(try Data(contentsOf:url),data)
            XCTAssertFalse(FileManager.default.fileExists(atPath:url.path+"-wal"))
        }
    }
    func testUnknownVersionZeroDatabaseRejectedUnchanged() throws {
        let url = try databaseURL()
        try exclusivelyCreate(url)
        let db = try SQLiteConnection(url)
        try db.execute("CREATE TABLE unrelated(value TEXT)")
        try db.execute("INSERT INTO unrelated VALUES('keep me')")
        try db.close()
        let before = try Data(contentsOf:url)
        XCTAssertThrowsError(try LearningStore(databaseURL:url))
        equal(try Data(contentsOf:url),before)
    }
    func testFutureVersionRejectedWithoutWriting() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        _ = try await store.addWord("apple"); try await store.close()
        let db = try SQLiteConnection(url)
        try db.execute("PRAGMA user_version=999"); try db.close()
        let before = try Data(contentsOf:url)
        XCTAssertThrowsError(try LearningStore(databaseURL:url)) { error in
            XCTAssertEqual(error as? DatabaseError,.futureVersion(999))
        }
        equal(try Data(contentsOf:url),before)
    }
    func testSchemaTamperingRejected() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        try await store.close()
        let db = try SQLiteConnection(url)
        try db.execute("DROP INDEX one_unfinished_session"); try db.close()
        let before = try Data(contentsOf:url)
        XCTAssertThrowsError(try LearningStore(databaseURL:url))
        equal(try Data(contentsOf:url),before)
    }
    func testOrphanWALRejectedWithoutCreatingMainFile() throws {
        let url = try databaseURL(), wal = URL(fileURLWithPath:url.path+"-wal")
        try Data("orphan evidence".utf8).write(to:wal,options:.withoutOverwriting)
        XCTAssertThrowsError(try LearningStore(databaseURL:url))
        XCTAssertFalse(FileManager.default.fileExists(atPath:url.path))
        equal(try Data(contentsOf:wal),Data("orphan evidence".utf8))
    }
    func testMigrationFailureRollsBackAndRetainsSnapshot() async throws {
        let url = try databaseURL(), original = try LearningStore(databaseURL:url)
        let word = try await original.addWord("apple").word
        _ = try await answer(original,correct:false)
        let session = try await original.activeSession()
        try await original.close()
        let plan = try MigrationRunner.productionPlan() + [Migration(version:3,name:"TEST_ONLY_failure",sql:"ALTER TABLE words ADD COLUMN test_marker TEXT; INSERT INTO nonexistent_table VALUES(1);")]
        XCTAssertThrowsError(try LearningStore(databaseURL:url,migrations:plan))
        let reopened = try LearningStore(databaseURL:url)
        equal(try await reopened.schemaVersion(),2)
        equal(try await reopened.word(id:word.id).state,try LearningState(group:.b))
        equal(try await reopened.activeSession(),session)
        try await reopened.close()
        let db = try SQLiteConnection(url,readOnly:true)
        XCTAssertFalse(try db.rows("PRAGMA table_info(words)").contains { $0.optional("name") == "test_marker" })
        try db.checkIntegrity(); try db.close()
        let snapshots = try FileManager.default.contentsOfDirectory(at:url.deletingLastPathComponent(),includingPropertiesForKeys:nil).filter { $0.lastPathComponent.hasPrefix("pre-migration-v2-") && $0.pathExtension == "sqlite" }
        equal(snapshots.count,1)
        let snapshot = try LearningStore(databaseURL:snapshots[0])
        equal(try await snapshot.activeSession(),session)
        try await snapshot.close()
    }
    func testSuccessfulMigrationAndIdempotentReopen() async throws {
        let url = try databaseURL(), original = try LearningStore(databaseURL:url)
        _ = try await original.addWord("apple"); try await original.close()
        let plan = try MigrationRunner.productionPlan() + [Migration(version:3,name:"TEST_ONLY_success",sql:"CREATE TABLE test_metadata(value TEXT NOT NULL); INSERT INTO test_metadata VALUES('kept');")]
        let migrated = try LearningStore(databaseURL:url,migrations:plan)
        equal(try await migrated.schemaVersion(),3)
        equal(try await migrated.fetchLibraryStatistics().total,1)
        try await migrated.close()
        let reopened = try LearningStore(databaseURL:url,migrations:plan)
        equal(try await reopened.schemaVersion(),3); try await reopened.close()
        XCTAssertThrowsError(try LearningStore(databaseURL:url))
        let db = try SQLiteConnection(url,readOnly:true)
        equal(try db.scalar("SELECT count(*) FROM schema_migrations"),3)
        equal(try db.rows("SELECT value FROM test_metadata").first?.optional("value"),"kept")
        try db.close()
    }
    func testWALSnapshotIncludesCommittedDataAndNeverOverwritesDestination() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        _ = try await store.addWord("apple")
        let db = try SQLiteConnection(url)
        try db.execute("PRAGMA wal_autocheckpoint=0")
        _ = try await answer(store,correct:false)
        let session = try await store.activeSession()
        let destination = url.deletingLastPathComponent().appendingPathComponent("snapshot.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath:url.path+"-wal"))
        try DatabaseSnapshot.create(from:db,at:destination)
        // SQLite may retain a harmless -shm file. Prove independence by relocating only
        // the finalized main database, rather than asserting implementation-specific cleanup.
        let data = try Data(contentsOf:destination)
        equal(data[18],1); equal(data[19],1) // rollback-journal file format, no WAL dependency
        let detached = url.deletingLastPathComponent().appendingPathComponent("detached.sqlite")
        try data.write(to:detached,options:.withoutOverwriting)
        XCTAssertThrowsError(try DatabaseSnapshot.create(from:db,at:destination))
        let restored = try LearningStore(databaseURL:detached)
        equal(try await restored.activeSession(),session)
        equal(try await restored.fetchLibraryStatistics().b,1)
        try await restored.close(); try db.close(); try await store.close()
    }
    func testConstraintsRejectDuplicatesInvalidGroupsAndForeignKeys() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        let word = try await store.addWord("apple").word
        let session = try await store.startOrResume()
        let db = try SQLiteConnection(url)
        equal(try db.scalar("PRAGMA foreign_keys"),1)
        XCTAssertThrowsError(try db.execute("UPDATE words SET group_code='Mastered' WHERE id=?",[.text(word.id)]))
        XCTAssertThrowsError(try db.execute("UPDATE words SET b_correct_streak=1 WHERE id=?",[.text(word.id)]))
        XCTAssertThrowsError(try db.execute("INSERT INTO words(id,original_spelling,word_key,created_at,updated_at) VALUES('duplicate','Apple','apple',0,0)"))
        XCTAssertThrowsError(try db.execute("INSERT INTO words(id,original_spelling,word_key,created_at,updated_at,spelling_source_id) VALUES('badsource','window','window',0,0,'missing')"))
        XCTAssertThrowsError(try db.execute("INSERT INTO session_items(session_id,position,word_id,spelling_snapshot,expected_key,group_at_selection) VALUES(?,1,?,'apple','apple','A')",[.text(session.id),.text(word.id)]))
        XCTAssertThrowsError(try db.execute("INSERT INTO sessions(id,phase,item_count,current_position,rule_version,answer_version,created_at,updated_at) VALUES('second','answering',1,0,1,1,0,0)"))
        XCTAssertThrowsError(try db.execute("DELETE FROM words WHERE id=?",[.text(word.id)]))
        equal(try await store.fetchLibraryStatistics().total,1)
        try db.checkIntegrity(); try db.close(); try await store.close()
    }
    func testBusyWriteFailsWithoutPartialAnswer() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        _ = try await store.addWord("apple")
        let session = try await store.startOrResume()
        let blocker = try SQLiteConnection(url)
        try blocker.execute("BEGIN IMMEDIATE")
        await fails { _ = try await store.submit(sessionID:session.id,position:0,submissionID:"busy",rawInput:"apple") }
        try blocker.execute("ROLLBACK"); try blocker.close()
        equal(try await store.answerCount(),0)
        equal(try await store.session(id:session.id),session)
        _ = try await store.submit(sessionID:session.id,position:0,submissionID:"busy",rawInput:"apple")
        equal(try await store.answerCount(),1)
        try await store.close()
    }
    func testProcessExitRecoveryAndUncommittedRollback() throws {
        let url = try databaseURL()
        guard let executable = ProcessInfo.processInfo.environment["B1_PROBE"] else { throw DatabaseError.invalidLocation }
        func run(_ mode: String, expected: Int32) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath:executable)
            process.arguments = [mode,url.path]
            process.environment = ProcessInfo.processInfo.environment
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
            try process.run(); process.waitUntilExit()
            let output = String(decoding:pipe.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
            print("PROCESS_PROBE \(mode): \(output)")
            equal(process.terminationStatus,expected)
        }
        try run("seed-feedback",expected:0)
        try run("verify-feedback",expected:0)
        try run("crash-uncommitted",expected:77)
        try run("verify-feedback",expected:0)
    }
    func testInconsistentLearningDataRejectedWithoutChangingBytes() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        _ = try await store.addWord("apple"); try await store.close()
        let db = try SQLiteConnection(url)
        try db.execute("UPDATE words SET group_code='C'"); try db.close()
        let before = try Data(contentsOf:url)
        XCTAssertThrowsError(try LearningStore(databaseURL:url))
        equal(try Data(contentsOf:url),before)
    }

}
