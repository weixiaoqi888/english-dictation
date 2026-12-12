import XCTest
import Foundation
import DictationDomain
import DictationImport
@testable import DictationPersistence

@MainActor final class ImportStoreTests: XCTestCase {
    private func file(_ csv: String = "word,meaning_zh\napple,TEST_ONLY\nwindow,TEST_ONLY") async throws -> ImportPreview {
        try await ImportValidator.prepare(Data(csv.utf8))
    }
    private func request(_ store: LearningStore, id: String = "TEST_ONLY", csv: String = "word,meaning_zh\napple,TEST_ONLY\nwindow,TEST_ONLY") async throws -> DatabaseImportRequest {
        let preview = try await store.bindImportPreview(file(csv))
        let selected = Set(preview.filePreview.rows.filter { $0.candidate != nil && $0.disposition != .duplicate && preview.existingRecords[$0.recordNumber] == nil }.map(\.recordNumber))
        return try preview.review(requestID: id, selected: selected, acknowledged: selected)
    }
    private func snapshot(_ url: URL, tables: [String] = ["words","sources","word_content","sessions","session_items","answer_events","library_metadata","import_batches"]) throws -> String {
        let db = try SQLiteConnection(url, readOnly: true); defer { try? db.close() }
        return try db.readTransaction {
            try tables.map { table in
                table + ":" + (try db.rows("SELECT * FROM \(table) ORDER BY rowid").map { row in
                    row.fields.keys.sorted().map { key in
                        switch row.fields[key]! {
                        case .null: return key + "=NULL"
                        case .integer(let v): return key + "=INT:\(v)"
                        case .text(let v): return key + "=TEXT:\(v.utf8.count):\(v)"
                        }
                    }.joined(separator: "|")
                }).joined(separator: "\n")
            }.joined(separator: "\nTABLE\n")
        }
    }
    func testFreshMetadataAndReopen() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let identity = try await store.libraryIdentity()
        equal(identity.schemaVersion, 2); equal(identity.dataRevision, 0)
        equal(identity.libraryID.count, 32); XCTAssertNotEqual(identity.libraryID, identity.activationID)
        try await store.close()
        let reopened = try LearningStore(databaseURL: url)
        equal(try await reopened.libraryIdentity(), identity); try await reopened.close()
    }
    func testV1MigrationPreservesLearningDataAndIdentityIsStable() async throws {
        let url = try databaseURL(), plan = try MigrationRunner.productionPlan()
        let old = try LearningStore(databaseURL: url, migrations: Array(plan.prefix(1)))
        _ = try await old.addWord("apple"); _ = try await answer(old, correct: false)
        let session = try await old.activeSession()
        try await old.close()
        let before = try snapshot(url, tables: ["words","sources","word_content","sessions","session_items","answer_events"])
        let upgraded = try LearningStore(databaseURL: url)
        equal(try await upgraded.activeSession(), session)
        equal(try snapshot(url, tables: ["words","sources","word_content","sessions","session_items","answer_events"]), before)
        let identity = try await upgraded.libraryIdentity(); try await upgraded.close()
        let again = try LearningStore(databaseURL: url); equal(try await again.libraryIdentity(), identity); try await again.close()
        XCTAssertThrowsError(try LearningStore(databaseURL: url, migrations: Array(plan.prefix(1))))
    }
    func test002FailureRollsBackSchemaAndData() async throws {
        let url = try databaseURL(), plan = try MigrationRunner.productionPlan()
        let old = try LearningStore(databaseURL: url, migrations: Array(plan.prefix(1)))
        _ = try await old.addWord("apple"); try await old.close()
        let before = try snapshot(url, tables: ["words","schema_migrations"])
        let failed = [plan[0], Migration(version: 2, name: plan[1].name, sql: plan[1].sql + "INSERT INTO nonexistent VALUES(1);")]
        XCTAssertThrowsError(try LearningStore(databaseURL: url, migrations: failed))
        equal(try snapshot(url, tables: ["words","schema_migrations"]), before)
        let db = try SQLiteConnection(url, readOnly: true)
        equal(try db.scalar("PRAGMA user_version"), 1)
        equal(try db.scalar("SELECT count(*) FROM sqlite_schema WHERE name='library_metadata'"), 0); try db.close()
    }
    func testABCExistingRowsAndAllRelatedDataRemainUnchanged() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let source = SourceRecord(kind: "TEST_ONLY", name: "original")
        try await store.saveSource(source)
        let b = try await store.addWord("apple", sourceID: source.id).word
        let oldContent = try await store.appendContent(wordID: b.id, meaning: ContentField("original", sourceID: source.id))
        _ = try await answer(store, correct: false); try await finishQuestion(store)
        _ = try await answer(store, correct: true); try await finishQuestion(store) // B(1)
        let c = try await store.addWord("window").word
        let active = try await store.startOrResume()
        for _ in active.questions {
            let current = try await store.startOrResume(), q = try XCTUnwrap(current.currentQuestion)
            _ = try await store.submit(sessionID: current.id, position: q.position, submissionID: UUID().uuidString, rawInput: q.wordID == c.id ? q.spelling : "wrong")
            _ = try await store.advance(sessionID: current.id, expectedPosition: q.position)
        }
        _ = try await store.addWord("table") // A
        // Bring B back to streak 1, leaving the active session intact.
        let s = try await store.startOrResume()
        while let current = try await store.activeSession(), let q = current.currentQuestion {
            _ = try await store.submit(sessionID: current.id, position: q.position, submissionID: UUID().uuidString, rawInput: q.spelling)
            if q.wordID == b.id { break }
            _ = try await store.advance(sessionID: current.id, expectedPosition: q.position)
        }
        _ = s
        let aWord = try await store.addWord("desk").word
        equal(try await store.word(id: b.id).state, try LearningState(group: .b, streak: 1))
        equal(try await store.word(id: c.id).state.group, .c)
        equal(aWord.state.group, .a)
        // Exact old-row snapshots; exclude new rows via preserved IDs after import.
        let oldWords = try await store.allWords(), oldSession = try await store.activeSession()
        let oldHistory = try snapshot(url, tables: ["answer_events","session_items","sessions"])
        let oldSource = try await store.source(id: source.id)
        let preview = try await store.bindImportPreview(file("word,meaning_zh\nAPPLE,replace\nwindow,replace\ntable,replace\ndesk,replace\nriver,new"))
        equal(preview.existingRecords.count, 4); equal(preview.counts.duplicates, 4)
        XCTAssertThrowsError(try preview.review(requestID: "bad", selected: [2,6], acknowledged: [2,6]))
        let req = try preview.review(requestID: "ABC", selected: [6], acknowledged: [6])
        let result = try await store.confirmImport(req); equal(result.insertedCount, 1)
        for word in oldWords { equal(try await store.word(id: word.id), word) }
        equal(try await store.source(id: source.id), oldSource)
        equal(try await store.content(id: oldContent.id), oldContent)
        equal(try snapshot(url, tables: ["answer_events","session_items","sessions"]), oldHistory)
        equal(try await store.activeSession(), oldSession)
        equal(try await store.word(id: result.wordIDs[0]).state, try LearningState(group: .a))
        try await store.close()
    }
    func testAtomicFieldsSourcesAndReceiptReopen() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let req = try await request(store, csv: "word,ipa,meaning_zh,sentence_en,sentence_zh,source_name,source_version,license_text\napple,IPA,苹果,Example,翻译,Source,v1,License\nwindow,,,,仅翻译,Source,v1,License")
        let result = try await store.confirmImport(req)
        equal(result.insertedCount, 2)
        let db = try SQLiteConnection(url, readOnly: true)
        equal(try db.scalar("SELECT count(*) FROM sources WHERE rights_status='unverified' AND license_text='License' AND version='v1'"), 2)
        equal(try db.scalar("SELECT count(*) FROM word_content"), 2)
        equal(try db.scalar("SELECT count(*) FROM word_content WHERE sentence IS NULL AND translation='仅翻译'"), 1)
        equal(try db.scalar("SELECT count(*) FROM words WHERE group_code='A' AND b_correct_streak=0"), 2)
        equal(try db.scalar("SELECT count(*) FROM import_batches"), 1); try db.close(); try await store.close()
        let reopened = try LearningStore(databaseURL: url)
        equal(try await reopened.confirmImport(req), result)
        equal(try await reopened.importReceipt(requestID: req.requestID, confirmationSHA256: req.confirmationSHA256), result)
        try await reopened.close()
    }
    func testIdempotencyPrecedesRevisionAndConflictingIDRejected() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let req = try await request(store), conflicting = try await request(store, csv: "word\nriver")
        let result = try await store.confirmImport(req)
        _ = try await store.addWord("table")
        let before = try snapshot(url)
        equal(try await store.confirmImport(req), result)
        await fails { _ = try await store.confirmImport(conflicting) }
        equal(try snapshot(url), before); try await store.close()
    }
    func testPartialWriteFailuresRollbackAllTablesAndRevision() async throws {
        for point in [ImportWritePoint.afterSource(0), .afterWord(0), .afterContent(0), .afterSource(1), .afterWord(1), .afterContent(1), .afterBatch] {
            let url = try databaseURL(), store = try LearningStore(databaseURL: url)
            let req = try await request(store), before = try snapshot(url)
            await fails { _ = try await store.confirmImport(req) { if $0 == point { throw DatabaseError.invariantViolation("TEST_ONLY fault") } } }
            equal(try snapshot(url), before)
            equal(try await store.confirmImport(req).insertedCount, 2)
            try await store.close()
        }
    }
    func testPreviewExpiresAfterInsertSourceAndSessionChanges() async throws {
        for mode in 0..<4 {
            let url = try databaseURL(), store = try LearningStore(databaseURL: url)
            _ = try await store.addWord("table")
            let req = try await request(store)
            switch mode {
            case 0: _ = try await store.addWord("river")
            case 1: try await store.saveSource(SourceRecord(kind: "TEST_ONLY", name: "new"))
            case 2: _ = try await store.startOrResume()
            default: _ = try await answer(store, correct: false)
            }
            let before = try snapshot(url)
            do { _ = try await store.confirmImport(req); XCTFail("stale accepted") }
            catch { equal(error as? DatabaseImportError, .stalePreview) }
            equal(try snapshot(url), before); try await store.close()
        }
    }
    func testActivationChangeAndOtherLibraryRejectOldRequests() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let req = try await request(store)
        let other = try LearningStore(databaseURL: databaseURL())
        await fails { _ = try await other.confirmImport(req) }; try await other.close()
        let db = try SQLiteConnection(url)
        try db.execute("UPDATE library_metadata SET activation_id=lower(hex(randomblob(16)))"); try db.close()
        let before = try snapshot(url)
        do { _ = try await store.confirmImport(req); XCTFail("old activation accepted") }
        catch { equal(error as? DatabaseImportError, .wrongDatabase) }
        equal(try snapshot(url), before); try await store.close()
    }
    func testTwoConnectionsSameRequestOnlyOneBatch() async throws {
        let url = try databaseURL(), a = try LearningStore(databaseURL: url), b = try LearningStore(databaseURL: url)
        let req = try await request(a)
        async let first = a.confirmImport(req)
        async let second = b.confirmImport(req)
        let results = try await [first, second]
        equal(results[0], results[1]); equal(try await a.fetchLibraryStatistics().total, 2)
        let db = try SQLiteConnection(url, readOnly: true); equal(try db.scalar("SELECT count(*) FROM import_batches"), 1); try db.close()
        try await a.close(); try await b.close()
    }
    func testCompetingDifferentRequestsOneSucceedsOtherStale() async throws {
        let url = try databaseURL(), a = try LearningStore(databaseURL: url), b = try LearningStore(databaseURL: url)
        let ra = try await request(a, id: "a"), rb = try await request(b, id: "b")
        let ta = Task { try await a.confirmImport(ra) }, tb = Task { try await b.confirmImport(rb) }
        let results = await [ta.result, tb.result]
        equal(results.filter { if case .success = $0 { true } else { false } }.count, 1)
        for result in results { if case .failure(let error) = result { equal(error as? DatabaseImportError, .stalePreview) } }
        equal(try await a.fetchLibraryStatistics().total, 2); try await a.close(); try await b.close()
    }
    func testRevisionOverflowRollsBackWrite() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let db = try SQLiteConnection(url); try db.execute("UPDATE library_metadata SET data_revision=9223372036854775807"); try db.close()
        let before = try snapshot(url), req = try await request(store)
        await fails { _ = try await store.confirmImport(req) }
        equal(try snapshot(url), before); try await store.close()
    }
    func testDatabaseLockFailureDoesNotPartiallyImport() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let req = try await request(store), before = try snapshot(url)
        let blocker = try SQLiteConnection(url); try blocker.execute("BEGIN IMMEDIATE")
        await fails { _ = try await store.confirmImport(req) }
        try blocker.execute("ROLLBACK"); try blocker.close()
        equal(try snapshot(url), before); _ = try await store.confirmImport(req); try await store.close()
    }
    func testProcessExitBeforeAndAfterCommit() async throws {
        guard let executable = ProcessInfo.processInfo.environment["B1_PROBE"] else { throw DatabaseError.invalidLocation }
        func run(_ mode: String, url: URL, status: Int32) throws {
            let process = Process(); process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = [mode, url.path]; process.environment = ProcessInfo.processInfo.environment
            try process.run(); process.waitUntilExit(); equal(process.terminationStatus, status)
        }
        let uncommitted = try databaseURL(), seed = try LearningStore(databaseURL: uncommitted)
        try await seed.close(); let before = try snapshot(uncommitted)
        try run("import-uncommitted", url: uncommitted, status: 78)
        let reopened = try LearningStore(databaseURL: uncommitted)
        equal(try snapshot(uncommitted), before); try await reopened.close()
        let committed = try databaseURL()
        try run("import-commit", url: committed, status: 0)
        try run("import-receipt", url: committed, status: 0)
        try run("import-receipt", url: committed, status: 0)
    }
    func testAllDuplicatesEmptyAndInvalidRequestsDoNotWrite() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        _ = try await store.addWord("apple")
        let before = try snapshot(url), preview = try await store.bindImportPreview(file("word\nAPPLE\napple"))
        equal(preview.counts.duplicates, 2)
        XCTAssertThrowsError(try preview.review(requestID: "none", selected: [], acknowledged: []))
        XCTAssertThrowsError(try preview.review(requestID: "bad", selected: [2], acknowledged: [2]))
        let fresh = try await store.bindImportPreview(file("word\nriver"))
        for id in ["", "  ", String(repeating: "a", count: 257)] {
            XCTAssertThrowsError(try fresh.review(requestID: id, selected: [2], acknowledged: [2]))
        }
        equal(try snapshot(url), before); try await store.close()
    }
    func testSourceAndSelectionChangesConflictWithReusedRequestID() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let preview = try await store.bindImportPreview(file())
        let first = try preview.review(requestID: "same", selected: [2], acknowledged: [2])
        let different = try preview.review(requestID: "same", selected: [3], acknowledged: [3])
        let changedFile = try await request(store, id: "same", csv: "word,source_name\napple,Changed")
        _ = try await store.confirmImport(first)
        let before = try snapshot(url)
        for req in [different, changedFile] {
            do { _ = try await store.confirmImport(req); XCTFail("conflict accepted") }
            catch { equal(error as? DatabaseImportError, .requestConflict) }
        }
        equal(try snapshot(url), before); try await store.close()
    }
    func testRevisionCoversContentNextQuestionAndAllBusinessTriggers() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let source = SourceRecord(kind: "TEST_ONLY", name: "source")
        try await store.saveSource(source)
        let word = try await store.addWord("table").word
        let beforeContent = try await request(store)
        _ = try await store.appendContent(wordID: word.id, translation: ContentField("TEST_ONLY", sourceID: source.id))
        await fails { _ = try await store.confirmImport(beforeContent) }
        _ = try await answer(store, correct: true)
        let beforeAdvance = try await request(store)
        try await finishQuestion(store)
        await fails { _ = try await store.confirmImport(beforeAdvance) }
        let db = try SQLiteConnection(url)
        equal(try db.scalar("SELECT count(*) FROM sqlite_schema WHERE type='trigger' AND name LIKE 'revision_%'"), 24)
        let revision = try await store.libraryIdentity().dataRevision
        try db.execute("UPDATE sources SET name=name")
        let afterUpdate = try await store.libraryIdentity().dataRevision
        XCTAssertGreaterThan(afterUpdate, revision)
        let next = try await store.libraryIdentity().dataRevision
        try db.execute("BEGIN IMMEDIATE")
        try db.execute("INSERT INTO sources(id,kind,name,rights_status,retrieved_at) VALUES('temporary','TEST_ONLY','TEST_ONLY','unverified',0)")
        try db.execute("DELETE FROM sources WHERE id='temporary'")
        try db.execute("ROLLBACK")
        equal(try await store.libraryIdentity().dataRevision, next)
        try db.close(); try await store.close()
    }
    func testWordOnlyImportCreatesNoEmptyContentAndReimportIsDuplicate() async throws {
        let store = try LearningStore(databaseURL: databaseURL())
        let req = try await request(store, csv: "word\n Apple ")
        let result = try await store.confirmImport(req)
        equal(try await store.word(id: result.wordIDs[0]).spelling, "Apple")
        let preview = try await store.bindImportPreview(file("word\napple"))
        equal(preview.counts.duplicates, 1)
        let session = try await store.startOrResume()
        equal(session.questions[0].contentID, nil)
        try await store.close()
    }

}
