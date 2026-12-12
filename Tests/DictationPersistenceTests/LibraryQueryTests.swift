import Foundation
import XCTest
import Darwin
import CSQLite
import DictationDomain
import DictationImport
@testable import DictationPersistence

private final class LibraryReadTrace {
    var statements: [String] = []
    var writer: OpaquePointer?
    var inserted = false
    var insertCode: Int32 = SQLITE_OK
}

extension LearningStore {
    fileprivate func auditedLibraryRead(writerURL: URL? = nil) throws -> (LibrarySnapshot, [String], Bool) {
        let trace = LibraryReadTrace()
        if let writerURL {
            guard sqlite3_open_v2(writerURL.path, &trace.writer, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw CoreError.invalidState }
        }
        defer { if let writer = trace.writer { sqlite3_close(writer) } }
        let context = Unmanaged.passUnretained(trace).toOpaque()
        sqlite3_trace_v2(db.handle, UInt32(SQLITE_TRACE_STMT), { _, context, _, sql in
            guard let context, let sql else { return 0 }
            let trace = Unmanaged<LibraryReadTrace>.fromOpaque(context).takeUnretainedValue()
            let text = String(cString: sql.assumingMemoryBound(to: CChar.self))
            trace.statements.append(text)
            if text.contains("count(*) AS total"), let writer = trace.writer, !trace.inserted {
                trace.insertCode = sqlite3_exec(writer, "INSERT INTO words(id,original_spelling,word_key,created_at,updated_at) VALUES('concurrent','new phrase','new phrase',0,0)", nil, nil, nil)
                trace.inserted = true
            }
            return 0
        }, context)
        // Any hidden business write or unrelated history/content read fails this call.
        sqlite3_set_authorizer(db.handle, { _, action, table, _, _, _ in
            if [SQLITE_INSERT, SQLITE_UPDATE, SQLITE_DELETE, SQLITE_CREATE_TABLE, SQLITE_DROP_TABLE].contains(action) { return SQLITE_DENY }
            if action == SQLITE_READ, let table,
               ["answer_events", "session_items", "word_content", "sources"].contains(String(cString: table)) { return SQLITE_DENY }
            return SQLITE_OK
        }, nil)
        defer { sqlite3_trace_v2(db.handle, 0, nil, nil); sqlite3_set_authorizer(db.handle, nil, nil) }
        let result = try fetchLibrarySnapshot()
        guard trace.insertCode == SQLITE_OK else { throw DatabaseError.sqlite(trace.insertCode, "Concurrent fixture write failed") }
        return (result, trace.statements, trace.inserted)
    }
    fileprivate func seedLibraryPerformance(_ count: Int) throws {
        try db.transaction {
            for n in 0..<count {
                var v = n, suffix = ""
                repeat { suffix = String(UnicodeScalar(97 + v % 26)!) + suffix; v /= 26 } while v > 0
                _ = try addWordInTransaction("Sample  " + suffix)
            }
        }
    }
}

@MainActor final class LibraryQueryTests: XCTestCase {
    private func raw(_ url: URL, _ sql: String) throws {
        let db = try SQLiteConnection(url); defer { try? db.close() }; try db.execute(sql)
    }
    private func importCSV(_ store: LearningStore, _ data: Data) async throws {
        let file = try await ImportValidator.prepare(data)
        let preview = try await store.bindImportPreview(file)
        let selected = Set(file.rows.compactMap { $0.candidate == nil ? nil : $0.recordNumber })
        _ = try await store.confirmImport(preview.review(requestID: UUID().uuidString, selected: selected, acknowledged: selected))
    }
    func testEmptyAndSingleCompleteStableSnapshot() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let empty = try await store.fetchLibrarySnapshot()
        equal(empty.statistics, LibraryStatistics(a: 0,b: 0,c: 0,total: 0)); XCTAssertTrue(empty.words.isEmpty)
        equal(empty.identity, try await store.libraryIdentity())
        let word = try await store.addWord("Net  Worth").word
        let one = try await store.fetchLibrarySnapshot()
        equal(one.words, [word]); equal(one.words[0].spelling, "Net  Worth"); equal(one.words[0].key, "net worth")
        equal(one.statistics.total, 1); equal(try await store.fetchLibrarySnapshot(), one)
        try await store.close()
    }
    func testMixedABCAndBStreakReadOnlyIncludingContentAndHistory() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        try await importCSV(store, Data("word,meaning_zh,source_name\nNet  Worth,测试保留,TEST_SOURCE\nApple,测试苹果,TEST_SOURCE".utf8))
        for round in 0..<2 {
            let s = try await store.startOrResume()
            while let current = try await store.activeSession(), let q = current.currentQuestion {
                let correct = q.expectedKey == "apple" || round == 1
                _ = try await store.submit(sessionID:s.id,position:q.position,submissionID:UUID().uuidString,rawInput:correct ? q.spelling : "incorrect")
                try await finishQuestion(store)
            }
        }
        _ = try await store.addWord("Hold Off")
        let before = try RestoreCoordinator.logicalDigest(url), revision = try await store.libraryIdentity().dataRevision
        let snapshot = try await store.fetchLibrarySnapshot()
        equal(snapshot.statistics, LibraryStatistics(a:1,b:1,c:1,total:3))
        equal(snapshot.words.first { $0.key == "net worth" }?.state, try LearningState(group:.b,streak:1))
        for _ in 0..<5 { equal(try await store.fetchLibrarySnapshot(), snapshot) }
        equal(try RestoreCoordinator.logicalDigest(url), before)
        equal(try await store.libraryIdentity().dataRevision, revision)
        let encoded = try WordCSVEncoder.encode(snapshot.words)
        equal(String(decoding:encoded.data,as:UTF8.self), "word\nApple\nHold Off\nNet  Worth\n")
        let preview = try await store.bindImportPreview(ImportValidator.prepare(encoded.data))
        equal(preview.counts.duplicates, 3)
        for record in [2,3,4] { XCTAssertThrowsError(try preview.review(requestID:"duplicate",selected:[record],acknowledged:[record])) }
        equal(try RestoreCoordinator.logicalDigest(url), before)
        let destination = try LearningStore(databaseURL: databaseURL())
        try await importCSV(destination, encoded.data)
        let copied = try await destination.fetchLibrarySnapshot()
        equal(copied.wordsMatching().map(\.spelling), snapshot.wordsMatching().map(\.spelling))
        equal(copied.wordsMatching().map(\.key), snapshot.wordsMatching().map(\.key))
        equal(copied.statistics.a, 3)
        try await destination.close(); try await store.close()
    }
    func testSearchAndAlphabetProjectionDoNotChangeCompleteExport() async throws {
        let store = try LearningStore(databaseURL: databaseURL())
        for spelling in ["zebra", "Net  Worth", "Apple", "networth"] { _ = try await store.addWord(spelling) }
        let snapshot = try await store.fetchLibrarySnapshot()
        equal(snapshot.wordsMatching(" NET   W ").map(\.spelling), ["Net  Worth"])
        equal(snapshot.wordsMatching("\t\n").map(\.key), ["apple","net worth","networth","zebra"])
        XCTAssertTrue(snapshot.wordsMatching("net.*").isEmpty)
        XCTAssertTrue(snapshot.wordsMatching("net\tworth").isEmpty)
        equal(try WordCSVEncoder.encode(snapshot.words).recordCount, 4)
        try await store.close()
    }
    func testQueriesDuringV1AndV2AnsweringAndFeedbackPreserveSessions() async throws {
        for version in [1,2] {
            let url = try databaseURL(), initial = try LearningStore(databaseURL: url)
            _ = try await initial.addWord("Apple"); _ = try await initial.startOrResume(); try await initial.close()
            if version == 1 { try raw(url,"UPDATE sessions SET answer_version=1") }
            let store = try LearningStore(databaseURL:url)
            for feedback in [false,true] {
                if feedback { _ = try await answer(store,correct:false) }
                let session = try await store.activeSession(), before = try RestoreCoordinator.logicalDigest(url)
                let snapshot = try await store.fetchLibrarySnapshot()
                equal(snapshot.words.count, 1); equal(try await store.activeSession(), session)
                equal(try RestoreCoordinator.logicalDigest(url), before)
            }
            try await store.close()
        }
    }
    func testOneReadTransactionAndNoUnrelatedReadsOrWrites() async throws {
        let store = try LearningStore(databaseURL:databaseURL())
        _ = try await store.addWord("apple")
        let (snapshot, statements, _) = try await store.auditedLibraryRead()
        equal(snapshot.words.count, 1)
        equal(statements.filter { $0 == "BEGIN DEFERRED" }.count, 1)
        equal(statements.filter { $0 == "COMMIT" }.count, 1)
        equal(statements.first, "BEGIN DEFERRED"); equal(statements.last,"COMMIT")
        XCTAssertTrue(statements.contains { $0.contains("library_metadata") })
        XCTAssertTrue(statements.contains { $0.contains("count(*) AS total") })
        XCTAssertTrue(statements.contains { $0.contains("SELECT * FROM words") })
        try await store.close()
    }
    func testConcurrentCommitCannotMixRevisionStatisticsAndRows() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        _ = try await store.addWord("apple")
        let before = try await store.fetchLibrarySnapshot()
        let (during, _, inserted) = try await store.auditedLibraryRead(writerURL:url)
        XCTAssertTrue(inserted); equal(during, before)
        let after = try await store.fetchLibrarySnapshot()
        equal(after.words.count, 2); equal(after.statistics.total, 2)
        XCTAssertGreaterThan(after.identity.dataRevision, before.identity.dataRevision)
        try await store.close()
    }
    func testUncommittedWriterDoesNotLeakIntoRead() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        _ = try await store.addWord("apple")
        let before = try await store.fetchLibrarySnapshot()
        let writer = try SQLiteConnection(url)
        try writer.execute("BEGIN IMMEDIATE")
        try writer.execute("INSERT INTO words(id,original_spelling,word_key,created_at,updated_at) VALUES('pending','pending phrase','pending phrase',0,0)")
        equal(try await store.fetchLibrarySnapshot(), before)
        try writer.execute("ROLLBACK"); try writer.close(); try await store.close()
    }
    func testClosedReadFailureAndMissingDatabaseDoNotBecomeEmpty() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        try await store.close()
        await fails { _ = try await store.fetchLibrarySnapshot() }
        let missing = try databaseURL()
        XCTAssertThrowsError(try LearningStore(databaseURL:missing,allowCreation:false))
        XCTAssertFalse(FileManager.default.fileExists(atPath:missing.path))
        let otherURL = try databaseURL(), other = try LearningStore(databaseURL:otherURL)
        try raw(otherURL,"ALTER TABLE library_metadata RENAME TO broken_metadata")
        await fails { _ = try await other.fetchLibrarySnapshot() }
        try await other.close()
    }
    func testCorruptStateAndSavedKeyAreRejectedWithoutRepair() async throws {
        for sql in ["UPDATE words SET word_key='wrong'", "PRAGMA ignore_check_constraints=ON; UPDATE words SET b_correct_streak=2"] {
            let url = try databaseURL(), store = try LearningStore(databaseURL:url)
            _ = try await store.addWord("apple")
            let db = try SQLiteConnection(url); try db.executeScript(sql); try db.close()
            let before = try RestoreCoordinator.logicalDigest(url)
            await fails { _ = try await store.fetchLibrarySnapshot() }
            equal(try RestoreCoordinator.logicalDigest(url), before)
            try await store.close()
        }
    }
    func testSnapshotRejectsDuplicateIDsKeysAndMismatchedStatistics() throws {
        let identity = LibraryIdentity(libraryID:"test",activationID:"active",schemaVersion:2,dataRevision:0)
        let a = try WordRecord(id:"a",spelling:"Apple",key:"apple",state:LearningState(group:.a))
        let duplicateID = try WordRecord(id:"a",spelling:"pear",key:"pear",state:LearningState(group:.a))
        let duplicateKey = WordRecord(id:"b",spelling:"APPLE",key:"apple",state:a.state)
        for words in [[a,a],[a,duplicateID],[a,duplicateKey]] {
            XCTAssertThrowsError(try LibrarySnapshot(identity:identity,statistics:LibraryStatistics(a:2,b:0,c:0,total:2),words:words))
        }
        XCTAssertThrowsError(try LibrarySnapshot(identity:identity,statistics:LibraryStatistics(a:0,b:1,c:0,total:1),words:[a]))
        XCTAssertThrowsError(try LibrarySnapshot(identity:identity,statistics:LibraryStatistics(a:Int.max,b:1,c:0,total:0),words:[]))
    }
    func testLongHistoricalRecordQueryAndExportAreComplete() async throws {
        let store = try LearningStore(databaseURL:databaseURL())
        let spelling = String(repeating:"a",count:300)
        _ = try await store.addWord(spelling)
        let snapshot = try await store.fetchLibrarySnapshot(), result = try WordCSVEncoder.encode(snapshot.words)
        equal(snapshot.words[0].spelling,spelling)
        equal(result.data,Data(("word\n"+spelling+"\n").utf8)); XCTAssertFalse(result.isWithinImportLimits)
        try await store.close()
    }
    func testPerformanceAtOneAndTenThousandCompleteUnits() async throws {
        let evidence = URL(fileURLWithPath:try XCTUnwrap(ProcessInfo.processInfo.environment["B36B1_EVIDENCE"]))
        var measurements: [[String:Any]] = []
        for count in [1000,10000] {
            let url = try databaseURL(), seed = try LearningStore(databaseURL:url)
            try await seed.seedLibraryPerformance(count); try await seed.close()
            let store = try LearningStore(databaseURL:url,allowCreation:false)
            var queries: [Double] = [], encodes: [Double] = [], bytes = 0
            var usage = rusage(); getrusage(RUSAGE_SELF,&usage); let beforeRSS = usage.ru_maxrss
            let before = try RestoreCoordinator.logicalDigest(url)
            for _ in 0..<6 {
                var start = ContinuousClock.now
                let snapshot = try await store.fetchLibrarySnapshot()
                var duration = start.duration(to:.now).components
                queries.append(Double(duration.seconds)*1000+Double(duration.attoseconds)/1e15)
                start = .now
                let exported = try WordCSVEncoder.encode(snapshot.words)
                duration = start.duration(to:.now).components
                encodes.append(Double(duration.seconds)*1000+Double(duration.attoseconds)/1e15)
                equal(snapshot.words.count,count); equal(snapshot.statistics.total,count)
                equal(exported.recordCount,count); equal(try CSVParser.parse(exported.data).count,count+1)
                XCTAssertTrue(exported.isWithinImportLimits); bytes = exported.data.count
            }
            equal(try RestoreCoordinator.logicalDigest(url),before)
            getrusage(RUSAGE_SELF,&usage)
            measurements.append(["records":count,"bytes":bytes,"queryMilliseconds":queries,"encodeMilliseconds":encodes,"processPeakRSSBeforeBytes":beforeRSS,"processPeakRSSAfterBytes":usage.ru_maxrss,"firstRun":"First query after reopening; OS cache not cleared; database open validation excluded","repeats":5])
            try await store.close()
        }
        let result: [String:Any] = ["os":ProcessInfo.processInfo.operatingSystemVersionString,"processors":ProcessInfo.processInfo.processorCount,"measurements":measurements,"memoryCaveat":"Process high-water mark, not operation allocations; other tests can affect it","actorRisk":"Full synchronous read/validation holds store actor and existing database gate; no UI performance claim"]
        try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:evidence.appendingPathComponent("library-performance.json"),options:.withoutOverwriting)
    }
}
