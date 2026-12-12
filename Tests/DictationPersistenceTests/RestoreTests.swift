import XCTest
import Foundation
import Darwin
import CSQLite
import DictationImport
@testable import DictationPersistence

@MainActor final class RestoreTests: XCTestCase {
    private func fixture(active: Bool = false) async throws -> (URL, URL) {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let csv = try await ImportValidator.prepare(Data("word,ipa,meaning_zh,sentence_en,sentence_zh,source_name,license_text\napple,/TEST/,测试,TEST_ONLY sentence,测试译文,TEST_SOURCE,TEST_LICENSE\nwindow,,测试,,,TEST_SOURCE,TEST_LICENSE".utf8))
        let preview = try await store.bindImportPreview(csv)
        _ = try await store.confirmImport(preview.review(requestID: "TEST_ONLY_restore", selected: [2,3], acknowledged: [2,3]))
        _ = try await answer(store, correct: false)
        if !active {
            try await finishQuestion(store)
            _ = try await answer(store, correct: true)
            try await finishQuestion(store)
            _ = try await store.addWord("untouched")
        }
        let package = try await store.createBackup(in: url.deletingLastPathComponent())
        try await store.close()
        return (url, package)
    }
    private func oldStore() async throws -> (URL, LearningStore) {
        let (url, _) = try await fixture()
        let store = try LearningStore(databaseURL: url)
        _ = try await store.addWord("oldword")
        return (url, store)
    }
    private func probe(_ mode: String, _ url: URL) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_PROBE"]))
        process.arguments = [mode, url.path]
        process.standardOutput = Pipe(); process.standardError = Pipe()
        try process.run(); return process
    }
    private func setBackup(_ backup: URL, _ database: URL) throws {
        try BackupFiles.write(Data(backup.path.utf8), at: database.deletingLastPathComponent().appendingPathComponent("restore-backup-path.txt"))
    }
    private func digest(_ url: URL) throws -> String { try RestoreCoordinator.logicalDigest(url) }
    private func comparable(_ url: URL) throws -> String {
        // Compare every column in every table; activation is the single allowed difference.
        let db = try SQLiteConnection(url, readOnly: true); defer { try? db.close() }
        let tables = try db.rows("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
        var values: [[String]] = []
        for table in tables {
            let name = try table.text("name")
            let rows = try db.rows("SELECT * FROM \(name)")
            let data = try rows.map { row -> String in
                let fields = row.fields.keys.sorted().filter { !(name == "library_metadata" && $0 == "activation_id") }.map { key -> [String] in
                    switch row.fields[key]! {
                    case .null: return [key,"NULL"]
                    case .integer(let value): return [key,"INTEGER",String(value)]
                    case .text(let value): return [key,"TEXT",value]
                    }
                }
                return String(decoding: try BackupService.encoded(fields), as: UTF8.self)
            }.sorted()
            values.append([name] + data)
        }
        return BackupService.hash(try BackupService.encoded(values))
    }
    func testSuccessReplacesAllDataAndInvalidatesConnectionsAndPreviews() async throws {
        let (_, backup) = try await fixture(active: true)
        let (url, old) = try await oldStore(), other = try LearningStore(databaseURL: url)
        let before = try digest(url)
        let file = try await ImportValidator.prepare(Data("word\nnewword".utf8))
        let preview = try await old.bindImportPreview(file)
        let request = try preview.review(requestID: "stale", selected: [2], acknowledged: [2])
        let result = try RestoreCoordinator.restore(from: backup, to: url)
        equal(try digest(try XCTUnwrap(result.protectionBackup).appendingPathComponent("learning.sqlite")), before)
        equal(try comparable(url), try comparable(backup.appendingPathComponent("learning.sqlite")))
        XCTAssertGreaterThan(result.retainedBytes, 0)
        await fails { _ = try await old.addWord("blocked") }
        await fails { _ = try await other.allWords() }
        let reopened = try LearningStore(databaseURL: url)
        equal(try await reopened.activeSession()?.phase.rawValue, "feedback")
        await fails { _ = try await reopened.confirmImport(request) }
        try await reopened.close()
    }
    func testCurrentActiveSessionRefusesReplacement() async throws {
        let (_, backup) = try await fixture(), (url, _) = try await fixture(active: true)
        let before = try digest(url)
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url)) { equal($0 as? RestoreError, .activeSession) }
        equal(try digest(url), before)
        let reopened = try LearningStore(databaseURL: url); equal(try await reopened.activeSession()?.phase.rawValue, "feedback"); try await reopened.close()
    }
    func testFreshMacRestoreDoesNotCreateEmptyPlaceholder() async throws {
        let (_, backup) = try await fixture(active: true), url = try databaseURL()
        let result = try RestoreCoordinator.restore(from: backup, to: url)
        XCTAssertNil(result.protectionBackup)
        equal(try comparable(url), try comparable(backup.appendingPathComponent("learning.sqlite")))
        let store = try LearningStore(databaseURL: url); equal(try await store.activeSession()?.answers.count, 1); try await store.close()
    }
    func testPreflightFailureLeavesDatabaseAndWALBytesUnchanged() async throws {
        let (url, store) = try await oldStore()
        let wal = URL(fileURLWithPath: url.path + "-wal")
        let before = try BackupFiles.digestFile(url).sha256, walBefore = try BackupFiles.digestFile(wal).sha256
        let invalid = url.deletingLastPathComponent().appendingPathComponent("invalid.edbackup")
        try RestoreFiles.makeDirectory(invalid)
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: invalid, to: url))
        equal(try BackupFiles.digestFile(url).sha256, before); equal(try BackupFiles.digestFile(wal).sha256, walBefore)
        _ = try await store.addWord("stillusable"); try await store.close()
    }
    func testErrorsAtEveryPredecisionBoundaryRollBackAllTables() async throws {
        let (_, backup) = try await fixture(active: true)
        let points: [RestorePoint] = [.R0,.candidateReady,.R1,.R2,.oldQuiesced,.auxiliaryRetired,.R3,.R4,.oldMoved,.R4done,.R5,.candidateInstalled,.R5done,.R6]
        for point in points {
            let (url, store) = try await oldStore(), before = try digest(url)
            XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(point: { if $0 == point { throw BackupError.io(EIO) } })))
            let opened = try LearningStore(databaseURL: url)
            equal(try digest(url), before)
            try await opened.close(); try await store.close()
        }
    }
    func testProcessExitEveryStageAndRollbackActionRestartsSafely() async throws {
        let (_, backup) = try await fixture(active: true)
        let points: [RestorePoint] = [.R0,.candidateReady,.R1,.R2,.oldQuiesced,.auxiliaryRetired,.R3,.R4,.oldMoved,.R4done,.R5,.candidateInstalled,.R5done,.R6,.R7,.R7done,.RB,.candidateRetired,.oldRestored,.RBdone]
        for point in points {
            let (url, store) = try await oldStore(); let before = try digest(url); try await store.close()
            try setBackup(backup, url)
            let process = try probe("restore-crash-" + point.rawValue, url)
            process.waitUntilExit(); equal(process.terminationStatus, 83)
            let reopened = try LearningStore(databaseURL: url)
            if [.R7,.R7done].contains(point) { equal(try comparable(url), try comparable(backup.appendingPathComponent("learning.sqlite"))) }
            else { equal(try digest(url), before) }
            try await reopened.close()
            if process.terminationStatus == 83 { print("RESTORE_CRASH_EXIT_REACHED \(point.rawValue)") }
        }
    }
    func testCompletionDecisionNeverRollsBackLaterLearning() async throws {
        let (_, backup) = try await fixture(), (url, _) = try await oldStore()
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(point: { if $0 == .R7 { throw BackupError.io(EIO) } })))
        let reopened = try LearningStore(databaseURL: url)
        _ = try await reopened.addWord("afterrestore")
        let after = try digest(url); try await reopened.close()
        let twice = try LearningStore(databaseURL: url); equal(try digest(url), after); try await twice.close()
    }
    func testSpaceAndInjectedPermissionFailuresPreserveOldLibrary() async throws {
        let (_, backup) = try await fixture()
        for code: Int32 in [ENOSPC,EACCES,EROFS] {
            let (url, _) = try await oldStore(), before = try digest(url)
            XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(point: { if $0 == .candidateInstalled { throw BackupError.io(code) } })))
            let reopened = try LearningStore(databaseURL: url); equal(try digest(url), before); try await reopened.close()
        }
        let (url, _) = try await oldStore(), before = try digest(url)
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(available: 0)))
        equal(try digest(url), before)
    }
    func testRealDirectoryPermissionFailureDoesNotSwitch() async throws {
        let (_, backup) = try await fixture(), (url, store) = try await oldStore()
        try await store.close(); let before = try digest(url), parent = url.deletingLastPathComponent()
        guard chmod(parent.path, 0o500) == 0 else { throw BackupError.io(errno) }
        defer { chmod(parent.path, 0o700) }
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url))
        equal(try digest(url), before)
    }
    func testOtherProcessLeasePreventsSwitch() async throws {
        let (_, backup) = try await fixture(), (url, store) = try await oldStore()
        try await store.close(); let before = try digest(url)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_PROBE"]))
        process.arguments = ["hold-connection",url.path]; process.standardInput = input; process.standardOutput = output
        try process.run()
        let ready = output.fileHandleForReading.availableData
        XCTAssertTrue(String(decoding: ready, as: UTF8.self).contains("LEASE_READY"))
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url)) { equal($0 as? RestoreError, .busy) }
        equal(try digest(url), before)
        try input.fileHandleForWriting.write(contentsOf: Data("continue\n".utf8)); process.waitUntilExit(); equal(process.terminationStatus, 0)
        _ = try RestoreCoordinator.restore(from: backup, to: url)
    }
    func testNewProcessCannotOpenDuringMaintenance() async throws {
        let (_, backup) = try await fixture(), (url, _) = try await oldStore()
        let executable = try XCTUnwrap(ProcessInfo.processInfo.environment["B1_PROBE"])
        _ = try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(point: { point in
            guard point == .R5 else { return }
            let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = ["try-open",url.path]
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 85 else { throw RestoreError.uncertainState }
        }))
    }
    func testMissingInitializedDatabaseNeverCreatesEmptyLibrary() async throws {
        let (url, store) = try await oldStore(); try await store.close()
        try RestoreFiles.move(url, url.deletingLastPathComponent().appendingPathComponent("TEST_RETAINED.sqlite"))
        XCTAssertThrowsError(try LearningStore(databaseURL: url))
        XCTAssertFalse(RestoreFiles.exists(url))
    }
    func testRollbackFailureBlocksWritesAndRetainsEvidence() async throws {
        let (_, backup) = try await fixture(), (url, _) = try await oldStore()
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(point: {
            if $0 == .R6 || $0 == .RB { throw BackupError.io(ENOSPC) }
        })))
        let before = try BackupFiles.digestFile(url).sha256
        XCTAssertThrowsError(try LearningStore(databaseURL: url))
        equal(try BackupFiles.digestFile(url).sha256, before)
        equal(try RestoreCoordinator.operations(url).last?.phase, .RF)
    }
    func testWALReaderBusyAbortsBeforeMovingOldDatabase() async throws {
        let (_, backup) = try await fixture(), (url, store) = try await oldStore()
        let reader = try SQLiteConnection(url)
        try reader.execute("BEGIN DEFERRED"); _ = try reader.scalar("SELECT count(*) FROM words")
        _ = try await store.addWord("walcommitted")
        let before = try digest(url)
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url))
        equal(try digest(url), before)
        try reader.execute("ROLLBACK"); try reader.close()
        let reopened = try LearningStore(databaseURL: url); equal(try digest(url), before); try await reopened.close()
    }
    func testJournalTamperFailsClosedWithoutCreatingDatabase() async throws {
        let (_, backup) = try await fixture(), (url, store) = try await oldStore(); try await store.close()
        try setBackup(backup, url)
        let process = try probe("restore-crash-oldMoved", url); process.waitUntilExit(); equal(process.terminationStatus, 83)
        let journal = try XCTUnwrap(RestoreCoordinator.operations(url).first)
        try Data("BROKEN_TEST_ONLY".utf8).write(to: journal.directory.appendingPathComponent("0000.json"))
        XCTAssertThrowsError(try LearningStore(databaseURL: url)); XCTAssertFalse(RestoreFiles.exists(url))
    }
    func testFreshRestoreInterruptedDoesNotAutoInitialize() async throws {
        let (_, backup) = try await fixture(), url = try databaseURL()
        try setBackup(backup, url)
        let process = try probe("restore-crash-candidateInstalled", url); process.waitUntilExit(); equal(process.terminationStatus, 83)
        XCTAssertThrowsError(try LearningStore(databaseURL: url)); XCTAssertFalse(RestoreFiles.exists(url))
        // An explicit new restore is allowed; an ordinary startup must never initialize an empty DB.
        _ = try RestoreCoordinator.restore(from: backup, to: url)
        equal(try comparable(url), try comparable(backup.appendingPathComponent("learning.sqlite")))
    }
    func testJournalPublicationCrashMatrixIncludesCompletionDecision() async throws {
        let (_, backup) = try await fixture(active: true)
        let phases: [RestorePoint] = [.R0,.R1,.R2,.oldQuiesced,.R3,.R4,.R4done,.R5,.R5done,.R6,.R7,.R7done,.RB,.RBdone]
        for phase in phases {
            for prefix in ["temp-","published-"] {
                let (url, old) = try await oldStore(), before = try digest(url); try await old.close()
                try setBackup(backup, url)
                let process = try probe("restore-crash-" + prefix + phase.rawValue, url)
                process.waitUntilExit(); equal(process.terminationStatus, 83)
                if phase == .R0 && prefix == "temp-" {
                    XCTAssertThrowsError(try LearningStore(databaseURL: url))
                    equal(try digest(url), before)
                } else {
                    let opened = try LearningStore(databaseURL: url)
                    let keepNew = phase == .R7done || (phase == .R7 && prefix == "published-")
                    if keepNew { equal(try comparable(url), try comparable(backup.appendingPathComponent("learning.sqlite"))) }
                    else { equal(try digest(url), before) }
                    try await opened.close()
                }
                if process.terminationStatus == 83 { print("RESTORE_JOURNAL_EXIT_REACHED \(prefix)\(phase.rawValue)") }
            }
        }
    }
    func testPublishedDecisionErrorUsesDiskNotStaleMemory() async throws {
        let (_, backup) = try await fixture(), (url, _) = try await oldStore()
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(journalPublication: { phase, published in
            if phase == .R7 && published { throw BackupError.io(EIO) }
        })))
        let store = try LearningStore(databaseURL: url)
        equal(try comparable(url), try comparable(backup.appendingPathComponent("learning.sqlite")))
        _ = try await store.addWord("newlearning")
        let after = try digest(url); try await store.close()
        let reopen = try LearningStore(databaseURL: url); equal(try digest(url), after); try await reopen.close()
    }
    func testProtectionBackupFailuresNeverSwitchOldDatabase() async throws {
        let (_, backup) = try await fixture()
        for point in BackupPoint.allCases {
            let (url, _) = try await oldStore(), before = try digest(url)
            let hooks = RestoreHooks(protection: BackupHooks(point: { if $0 == point { throw BackupError.io(ENOSPC) } }))
            XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url, hooks: hooks))
            let store = try LearningStore(databaseURL: url); equal(try digest(url), before); try await store.close()
            XCTAssertFalse(try RestoreCoordinator.operations(url).contains { $0.records.contains { $0.phase == "R4" } })
        }
    }
    func testFallbackUsesVerifiedProtectionWithoutConsumingIt() async throws {
        let (_, backup) = try await fixture(), (url, _) = try await oldStore(), before = try digest(url)
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(point: { phase in
            if phase == .R6 {
                guard let operation = try RestoreCoordinator.operations(url).first?.directory.deletingLastPathComponent() else { throw RestoreError.uncertainState }
                try RestoreFiles.move(operation.appendingPathComponent("retired-old.sqlite"), operation.appendingPathComponent("TEST_RETAINED_OLD.sqlite"))
                throw BackupError.io(EIO)
            }
        })))
        let store = try LearningStore(databaseURL: url); equal(try digest(url), before); try await store.close()
        let journal = try XCTUnwrap(RestoreCoordinator.operations(url).first)
        _ = try BackupService.validate(at: journal.directory.deletingLastPathComponent().appendingPathComponent(try XCTUnwrap(journal.context.protectionName)))
    }
    func testUnidentifiedInstalledFileBlocksRollbackWithoutOverwrite() async throws {
        let (_, backup) = try await fixture(), (url, _) = try await oldStore()
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(point: { phase in
            if phase == .R6 {
                let db = try SQLiteConnection(url)
                try db.execute("UPDATE library_metadata SET data_revision=data_revision+1")
                try db.close()
            }
        })))
        let bytes = try BackupFiles.digestFile(url).sha256
        XCTAssertThrowsError(try LearningStore(databaseURL: url)); equal(try BackupFiles.digestFile(url).sha256, bytes)
        equal(try RestoreCoordinator.operations(url).last?.phase, .RF)
    }
    func testConnectionCloseFailurePreventsMaintenanceSwitch() async throws {
        let (_, backup) = try await fixture(), (url, store) = try await oldStore(), before = try digest(url)
        let db = await store.db
        var statement: OpaquePointer?
        equal(sqlite3_prepare_v2(db.handle, "SELECT * FROM words", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url))
        equal(try digest(url), before)
    }
    func testRFProcessExitKeepsFailureSceneBlocked() async throws {
        let (_, backup) = try await fixture(), (url, store) = try await oldStore(); try await store.close()
        try setBackup(backup, url)
        let process = try probe("restore-crash-RF", url); process.waitUntilExit(); equal(process.terminationStatus, 83)
        equal(try RestoreCoordinator.operations(url).first?.phase, .RF)
        let sha = try BackupFiles.digestFile(url).sha256
        XCTAssertThrowsError(try LearningStore(databaseURL: url)); equal(try BackupFiles.digestFile(url).sha256, sha)
    }
    func testCompletedRestoreEvidencePreventsMissingFileReinitialization() async throws {
        let (_, backup) = try await fixture(), url = try databaseURL()
        _ = try RestoreCoordinator.restore(from: backup, to: url)
        try RestoreFiles.move(url, url.deletingLastPathComponent().appendingPathComponent("TEST_RETAINED.sqlite"))
        let state = DatabaseAccessCoordinator.stateURL(url)
        try RestoreFiles.move(state, url.deletingLastPathComponent().appendingPathComponent("TEST_RETAINED_STATE.json"))
        XCTAssertThrowsError(try LearningStore(databaseURL: url)); XCTAssertFalse(RestoreFiles.exists(url))
    }

    func testConcurrentFirstCreationAcrossProcessesRejectsSecondInitializer() async throws {
        let url = try databaseURL(), process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_PROBE"]))
        process.arguments = ["hold-initialization", url.path]
        process.standardInput = input; process.standardOutput = output; process.standardError = Pipe()
        try process.run()
        defer { try? input.fileHandleForWriting.close() }
        XCTAssertTrue(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).contains("INITIALIZATION_READY"))
        XCTAssertThrowsError(try LearningStore(databaseURL: url)) { equal($0 as? RestoreError, .busy) }
        XCTAssertFalse(RestoreFiles.exists(url))
        XCTAssertFalse(RestoreFiles.exists(DatabaseAccessCoordinator.stateURL(url)))
        try input.fileHandleForWriting.write(contentsOf: Data("continue\n".utf8))
        process.waitUntilExit(); equal(process.terminationStatus, 0)
        let store = try LearningStore(databaseURL: url)
        equal(try await store.allWords().count, 0)
        let state = try XCTUnwrap(StoreState.read(at: DatabaseAccessCoordinator.stateURL(url)))
        XCTAssertTrue(state.initialized)
        equal(state.activationID, try StoreState.current(await store.db).activationID)
        try await store.close()
    }

    func testConcurrentFirstCreationWithinProcessSharesOneIdentity() async throws {
        let url = try databaseURL()
        let tasks = (0..<8).map { _ in Task.detached { try LearningStore(databaseURL: url) } }
        var stores: [LearningStore] = []
        for task in tasks { stores.append(try await task.value) }
        var identities = Set<String>()
        for (index, store) in stores.enumerated() {
            let db = await store.db
            identities.insert(try XCTUnwrap(StoreState.current(db).activationID))
            _ = try await store.addWord(["one", "two", "three", "four", "five", "six", "seven", "eight"][index])
        }
        equal(identities.count, 1)
        equal(try await stores[0].allWords().count, 8)
        for store in stores { try await store.close() }
    }

    func testConcurrentMaintenanceTasksSerializeWholeReplacement() async throws {
        let (_, backup) = try await fixture(), (url, store) = try await oldStore()
        try await store.close()
        let firstEntered = DispatchSemaphore(value: 0), releaseFirst = DispatchSemaphore(value: 0)
        let secondRequested = DispatchSemaphore(value: 0), secondEntered = DispatchSemaphore(value: 0)
        let first = Task.detached {
            try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(point: { phase in
                if phase == .R0 {
                    firstEntered.signal()
                    guard releaseFirst.wait(timeout: .now() + 10) == .success else { throw RestoreError.busy }
                }
            }))
        }
        defer { releaseFirst.signal() }
        equal(await Self.waitForSignal(firstEntered), true)
        let second = Task.detached {
            secondRequested.signal()
            return try RestoreCoordinator.restore(from: backup, to: url, hooks: RestoreHooks(point: { phase in
                if phase == .R0 { secondEntered.signal() }
            }))
        }
        equal(await Self.waitForSignal(secondRequested), true)
        equal(await Self.waitForSignal(secondEntered, seconds: 0.2), false)
        releaseFirst.signal()
        let firstResult = try await first.value, secondResult = try await second.value
        equal(await Self.waitForSignal(secondEntered), true)
        XCTAssertNotEqual(firstResult.activationID, secondResult.activationID)
        let journals = try RestoreCoordinator.operations(url)
        equal(journals.count, 2); XCTAssertTrue(journals.allSatisfy { $0.phase == .R7done })
        let protection = try XCTUnwrap(secondResult.protectionBackup)
        equal(try BackupService.validate(at: protection).activationID, firstResult.activationID)
        equal(try comparable(url), try comparable(backup.appendingPathComponent("learning.sqlite")))
        let reopened = try LearningStore(databaseURL: url)
        equal(try StoreState.current(await reopened.db).activationID, secondResult.activationID)
        try await reopened.close()
    }

    nonisolated private static func waitForSignal(_ semaphore: DispatchSemaphore, seconds: Double = 10) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + seconds) == .success)
            }
        }
    }
    private func sceneBytes(_ url: URL) throws -> [String: Data] {
        let parent = url.deletingLastPathComponent()
        let files = try XCTUnwrap(FileManager.default.enumerator(at: parent, includingPropertiesForKeys: [.isRegularFileKey]))
        var result: [String: Data] = [:]
        for case let file as URL in files {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
               !file.lastPathComponent.hasSuffix(".access.lock") {
                result[file.path] = try Data(contentsOf: file)
            }
        }
        return result
    }
    private func newJournal(_ url: URL, hadOld: Bool) throws -> RestoreJournal {
        let root = DatabaseAccessCoordinator.recoveryURL(url)
        if !RestoreFiles.exists(root) { try RestoreFiles.makeDirectory(root) }
        let id = UUID().uuidString, operation = root.appendingPathComponent(id + ".work")
        try RestoreFiles.makeDirectory(operation)
        let directory = operation.appendingPathComponent("journal")
        try RestoreFiles.makeDirectory(directory)
        return RestoreJournal(directory: directory, context: RestoreContext(operationID: id, databaseName: url.lastPathComponent,
            hadOld: hadOld, oldState: nil, newActivation: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()))
    }
    func testEmptyAndMalformedJournalsBlockOpenAndRestoreWithoutChangingScene() async throws {
        let (_, backup) = try await fixture()
        for existing in [false, true] {
            for malformed in [false, true] {
                let url: URL
                if existing { let (oldURL, store) = try await oldStore(); try await store.close(); url = oldURL }
                else { url = try databaseURL() }
                let journal = try newJournal(url, hadOld: existing)
                if malformed { try BackupFiles.write(Data("BROKEN_TEST_ONLY".utf8), at: journal.directory.appendingPathComponent("0000.json")) }
                let before = try sceneBytes(url)
                XCTAssertThrowsError(try LearningStore(databaseURL: url))
                XCTAssertThrowsError(try RestoreCoordinator.restore(from: backup, to: url))
                equal(try sceneBytes(url), before); equal(RestoreFiles.exists(url), existing)
            }
        }
    }
    func testIllegalJournalTransitionsCannotMasqueradeAsCompleted() async throws {
        let cases: [[RestorePoint]] = [[.R7done], [.R0, .R7done], [.R0, .RBdone]]
        for phases in cases {
            let (url, store) = try await oldStore(); try await store.close()
            var journal = try newJournal(url, hadOld: true)
            for phase in phases { try journal.append(phase) }
            let before = try sceneBytes(url)
            XCTAssertThrowsError(try LearningStore(databaseURL: url))
            equal(try sceneBytes(url), before)
        }
    }
    func testMultiplePendingJournalsRefuseRecoveryWithoutCreatingDatabase() throws {
        let url = try databaseURL()
        for _ in 0..<2 { var journal = try newJournal(url, hadOld: false); try journal.append(.R0) }
        let before = try sceneBytes(url)
        XCTAssertThrowsError(try LearningStore(databaseURL: url))
        equal(try sceneBytes(url), before); XCTAssertFalse(RestoreFiles.exists(url))
    }
    func testUncertainStoreStateNeverInitializesMissingDatabase() throws {
        for content in ["BROKEN_TEST_ONLY", "{\"formatVersion\":1,\"initialized\":false}", "{\"formatVersion\":2,\"initialized\":true}"] {
            let url = try databaseURL()
            try BackupFiles.write(Data(content.utf8), at: DatabaseAccessCoordinator.stateURL(url))
            let before = try sceneBytes(url)
            XCTAssertThrowsError(try LearningStore(databaseURL: url))
            equal(try sceneBytes(url), before); XCTAssertFalse(RestoreFiles.exists(url))
        }
    }
}
