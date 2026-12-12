import XCTest
import Foundation
import Darwin
import DictationDomain
import DictationImport
@testable import DictationPersistence

@MainActor final class B2EndToEndTests: XCTestCase {
    private enum Failure { case none, importing, backup, restore }
    private typealias Snapshot = [String: [String]]

    // Independent test oracle: every application table, row, column and SQL value type.
    // Sorting removes physical row-order differences; only the explicit activation exception is allowed.
    private func snapshot(_ url: URL, normalizeActivation: Bool = false) throws -> Snapshot {
        let db = try SQLiteConnection(url, readOnly: true)
        defer { try? db.close() }
        return try db.readTransaction {
            var result: Snapshot = [:]
            for table in try db.rows("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name") {
                let name = try table.text("name")
                guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw DatabaseError.schemaMismatch }
                result[name] = try db.rows("SELECT * FROM \(name)").map { row in
                    let fields: [[String]] = row.fields.keys.sorted().map { key in
                        if normalizeActivation && name == "library_metadata" && key == "activation_id" {
                            return [key, "text", "TEST_NORMALIZED_ACTIVATION"]
                        }
                        switch row.fields[key]! {
                        case .null: return [key, "null"]
                        case .integer(let value): return [key, "integer", String(value)]
                        case .text(let value): return [key, "text", value]
                        }
                    }
                    return String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
                }.sorted()
            }
            return result
        }
    }

    private func preview(_ csv: String, named name: String, at url: URL) async throws -> ImportPreview {
        let path = url.deletingLastPathComponent().appendingPathComponent(name + ".csv")
        try Data(csv.utf8).write(to: path, options: .withoutOverwriting)
        return try await ImportValidator.prepare(Data(contentsOf: path))
    }

    private func completeSession(_ store: LearningStore, wrong: Set<String> = []) async throws {
        _ = try await store.startOrResume()
        while let session = try await store.activeSession(), let question = session.currentQuestion {
            if session.phase == .answering {
                _ = try await store.submit(sessionID: session.id, position: question.position,
                    submissionID: UUID().uuidString, rawInput: wrong.contains(question.expectedKey) ? "wrong-answer" : question.spelling)
            }
            _ = try await store.advance(sessionID: session.id, expectedPosition: question.position)
        }
    }

    private func hashes(_ url: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for suffix in ["", "-wal"] {
            let file = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: file.path) { result[suffix] = try BackupFiles.digestFile(file).sha256 }
        }
        return result
    }

    private func exercise(_ failure: Failure, backupPhase: SessionPhase = .feedback) async throws {
        let url = try databaseURL(), parent = url.deletingLastPathComponent()
        let store = try LearningStore(databaseURL: url)
        let source = SourceRecord(kind: "TEST_ONLY", name: "E2E original source", version: "TEST_v1",
            licenseName: "TEST_LICENSE", licenseText: "TEST_ONLY rights", attribution: "TEST_AUTHOR")
        try await store.saveSource(source)
        let apple = try await store.addWord("apple", sourceID: source.id).word
        let content = try await store.appendContent(wordID: apple.id,
            ipa: ContentField("TEST_IPA", sourceID: source.id), meaning: ContentField("原有释义", sourceID: source.id),
            sentence: ContentField("TEST_ONLY original sentence", sourceID: source.id), translation: ContentField("原有译文", sourceID: source.id))
        try await completeSession(store, wrong: ["apple"]) // A -> B(0)
        equal(try await store.word(id: apple.id).state, try LearningState(group: .b, streak: 0))
        let window = try await store.addWord("window", sourceID: source.id).word
        try await completeSession(store) // apple B(0) -> B(1), window A -> C
        let desk = try await store.addWord("desk", sourceID: source.id).word
        equal(try await store.word(id: apple.id).state, try LearningState(group: .b, streak: 1))
        equal(try await store.word(id: window.id).state.group, .c)
        equal(desk.state.group, .a)
        // No public pronunciation-record writer exists. Seed an UNVERIFIED fixture only;
        // this does not invoke TTS or claim a voice was manually verified.
        let fixtureDB = await store.db
        try fixtureDB.execute("""
            INSERT INTO pronunciation_checks(id,word_id,content_id,voice_identifier,os_version,target_text,ipa_target,notes)
            VALUES('TEST_E2E_CHECK',?,?,'TEST_NO_VOICE','TEST_NO_OS','apple','TEST_IPA','TEST_ONLY unverified')
            """, [.text(apple.id), .text(content.id)])
        let oldRows = try snapshot(url)
        let csv = """
        word,ipa,meaning_zh,sentence_en,sentence_zh,source_name,source_version,license_text
        APPLE,,不得覆盖原词,,,TEST_CSV,TEST_v2,TEST_LICENSE
        window,,不得覆盖原词,,,TEST_CSV,TEST_v2,TEST_LICENSE
        desk,,不得覆盖原词,,,TEST_CSV,TEST_v2,TEST_LICENSE
        river,TEST_IPA,河流,TEST sentence,测试译文,TEST_CSV,TEST_v2,TEST_LICENSE
        river,TEST_IPA,河流,TEST sentence,测试译文,TEST_CSV,TEST_v2,TEST_LICENSE
        mountain,,山,"TEST comma, and
        newline",测试译文,TEST_CSV,TEST_v2,TEST_LICENSE
        bad123,,无效词,,,TEST_CSV,TEST_v2,TEST_LICENSE
        forest,,人工不选,,,TEST_CSV,TEST_v2,TEST_LICENSE
        """
        let file = try await preview(csv, named: "TEST_ONLY_import", at: url)
        equal(file.counts.duplicate, 1); equal(file.counts.invalid, 1)
        equal(try snapshot(url), oldRows) // Parsing and preview are read-only for business data.
        let bound = try await store.bindImportPreview(file)
        equal(bound.existingRecords, [2: apple.id, 3: window.id, 4: desk.id])
        equal(bound.counts.duplicates, 4)
        XCTAssertThrowsError(try bound.review(requestID: "TEST_BAD_SELECTION", selected: [2, 5], acknowledged: [2, 5]))
        let request = try bound.review(requestID: "TEST_E2E_IMPORT", selected: [5, 7], acknowledged: [5, 7])
        if failure == .importing {
            do {
                _ = try await store.confirmImport(request, fault: { if $0 == .afterBatch { throw BackupError.io(EIO) } })
                XCTFail("Injected import must fail")
            } catch { equal(error as? BackupError, .io(EIO)) }
            equal(try snapshot(url), oldRows)
            equal(try await store.importReceipt(requestID: request.requestID, confirmationSHA256: request.confirmationSHA256), nil)
        }
        let imported = try await store.confirmImport(request)
        equal(imported.insertedCount, 2)
        let afterImport = try snapshot(url)
        equal(try await store.confirmImport(request), imported) // Retry receipt, no second insertion.
        equal(try snapshot(url), afterImport)
        for (table, rows) in oldRows where table != "library_metadata" {
            let actual = try XCTUnwrap(afterImport[table])
            for row in rows { XCTAssertTrue(actual.contains(row), "Existing row changed in \(table)") }
        }
        for table in ["sessions", "session_items", "answer_events", "pronunciation_checks", "schema_migrations"] {
            equal(afterImport[table], oldRows[table])
        }
        equal(try await store.content(id: content.id), content)
        equal(try await store.source(id: source.id), source)
        for id in imported.wordIDs { equal(try await store.word(id: id).state, try LearningState(group: .a)) }
        let words = try await store.allWords()
        equal(Set(words.map(\.key)), Set(["apple", "window", "desk", "river", "mountain"]))
        let river = try XCTUnwrap(words.first { $0.key == "river" })
        try await completeSession(store, wrong: ["window", "river"])
        equal(try await store.word(id: apple.id).state.group, .c) // B(1) -> C
        equal(try await store.word(id: window.id).state, try LearningState(group: .b)) // C -> B(0)
        equal(try await store.word(id: desk.id).state.group, .c) // A -> C
        equal(try await store.word(id: river.id).state, try LearningState(group: .b)) // A -> B(0)
        _ = try await answer(store, correct: true)
        if backupPhase == .answering { try await finishQuestion(store) }
        let backupSessionValue = try await store.activeSession()
        let backupSession = try XCTUnwrap(backupSessionValue)
        equal(backupSession.phase, backupPhase)
        equal(backupSession.answers.count, 1)
        let backupRows = try snapshot(url), normalizedBackupRows = try snapshot(url, normalizeActivation: true)
        equal(Set(backupRows.keys), Set(["words", "word_content", "sources", "pronunciation_checks", "sessions", "session_items", "answer_events", "schema_migrations", "library_metadata", "import_batches"]))
        for (table, rows) in backupRows { XCTAssertFalse(rows.isEmpty, "Empty fixture table: \(table)") }
        let beforeBackupBytes = try hashes(url)
        if failure == .backup {
            let id = UUID()
            do {
                _ = try await store.createBackup(in: parent, backupID: id, hooks: BackupHooks(point: {
                    if $0 == .beforePublish { throw BackupError.io(ENOSPC) }
                }))
                XCTFail("Injected backup must fail")
            } catch { equal(error as? BackupError, .io(ENOSPC)) }
            equal(try snapshot(url), backupRows); equal(try hashes(url), beforeBackupBytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent("EnglishDictation-\(id.uuidString).edbackup").path))
            let partials = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil).filter { $0.pathExtension == "partial" }
            XCTAssertFalse(partials.isEmpty)
            for partial in partials { XCTAssertThrowsError(try BackupService.validate(at: partial)) }
        }
        let package = try await store.createBackup(in: parent)
        let manifest = try BackupService.validate(at: package)
        equal(try snapshot(package.appendingPathComponent("learning.sqlite")), backupRows)
        equal(try hashes(url), beforeBackupBytes)
        equal(manifest.statistics.activeSessionID, backupSession.id)
        equal(manifest.statistics.phase, backupPhase.rawValue)
        let packageBytes = try BackupFiles.digestFile(package.appendingPathComponent("learning.sqlite")).sha256

        // Later committed history, content versions, sources and import receipts must disappear on restore.
        try await completeSession(store)
        let laterSource = SourceRecord(kind: "TEST_ONLY", name: "E2E later source", version: "TEST_v3")
        try await store.saveSource(laterSource)
        _ = try await store.appendContent(wordID: apple.id, meaning: ContentField("备份之后的释义", sourceID: laterSource.id))
        let laterFile = try await preview("word,meaning_zh\nforest,备份之后的导入", named: "TEST_ONLY_later", at: url)
        let laterPreview = try await store.bindImportPreview(laterFile)
        _ = try await store.confirmImport(laterPreview.review(requestID: "TEST_LATER_IMPORT", selected: [2], acknowledged: [2]))
        let staleFile = try await preview("word\nocean", named: "TEST_ONLY_stale", at: url)
        let stalePreview = try await store.bindImportPreview(staleFile)
        let staleRequest = try stalePreview.review(requestID: "TEST_STALE_AFTER_RESTORE", selected: [2], acknowledged: [2])
        equal(staleRequest.identity, try await store.libraryIdentity()) // Valid immediately before restoration.
        equal(try await store.activeSession(), nil) // Restore requires current session to be completed.
        let beforeRestore = try snapshot(url)
        XCTAssertNotEqual(beforeRestore, backupRows)
        if failure == .restore {
            XCTAssertThrowsError(try RestoreCoordinator.restore(from: package, to: url, hooks: RestoreHooks(point: {
                if $0 == .candidateInstalled { throw BackupError.io(EIO) }
            }))) { equal($0 as? BackupError, .io(EIO)) }
            let reopened = try LearningStore(databaseURL: url)
            equal(try snapshot(url), beforeRestore)
            let journal = try XCTUnwrap(RestoreCoordinator.operations(url).first)
            equal(journal.phase, .RBdone)
            let protectionName = try XCTUnwrap(journal.context.protectionName)
            let protection = journal.directory.deletingLastPathComponent().appendingPathComponent(protectionName)
            _ = try BackupService.validate(at: protection)
            equal(try snapshot(protection.appendingPathComponent("learning.sqlite")), beforeRestore)
            try await reopened.close()
        }
        let restored = try RestoreCoordinator.restore(from: package, to: url)
        let protection = try XCTUnwrap(restored.protectionBackup)
        _ = try BackupService.validate(at: protection)
        equal(try snapshot(protection.appendingPathComponent("learning.sqlite")), beforeRestore)
        await fails { _ = try await store.allWords() } // Old managed connection stays closed.
        let reopened = try LearningStore(databaseURL: url)
        let identity = try await reopened.libraryIdentity()
        equal(identity.libraryID, manifest.libraryID)
        XCTAssertNotEqual(identity.activationID, manifest.activationID)
        equal(identity.activationID, restored.activationID)
        equal(identity.dataRevision, manifest.dataRevision)
        equal(try snapshot(url, normalizeActivation: true), normalizedBackupRows)
        equal(try await reopened.activeSession(), backupSession)
        equal(try await reopened.source(id: source.id), source)
        equal(try await reopened.content(id: content.id), content)
        do { _ = try await reopened.confirmImport(staleRequest); XCTFail("Old preview accepted") }
        catch { equal(error as? DatabaseImportError, .wrongDatabase) }
        equal(try snapshot(url, normalizeActivation: true), normalizedBackupRows)

        // Resume feedback without re-submission, or answer the pending question, then continue learning.
        if backupPhase == .feedback { try await finishQuestion(reopened) }
        let resumedValue = try await reopened.activeSession()
        let resumed = try XCTUnwrap(resumedValue), question = try XCTUnwrap(resumed.currentQuestion)
        let beforeWord = try await reopened.word(id: question.wordID)
        let response = try await reopened.submit(sessionID: resumed.id, position: question.position,
            submissionID: "TEST_AFTER_RESTORE", rawInput: "wrong-answer")
        equal(response.before, beforeWord.state); equal(response.after, try LearningState(group: .b))
        equal(try await reopened.word(id: question.wordID).state, response.after)
        equal(try await reopened.activeSession()?.answers.count, backupSession.answers.count + 1)
        try await completeSession(reopened)
        let fresh = try await reopened.bindImportPreview(staleFile)
        equal(try await reopened.confirmImport(fresh.review(requestID: "TEST_FRESH_AFTER_RESTORE", selected: [2], acknowledged: [2])).insertedCount, 1)
        let finalRows = try snapshot(url)
        try await reopened.close()
        let again = try LearningStore(databaseURL: url)
        equal(try snapshot(url), finalRows)
        try await again.close()
        equal(try BackupFiles.digestFile(package.appendingPathComponent("learning.sqlite")).sha256, packageBytes)
        equal(try snapshot(package.appendingPathComponent("learning.sqlite")), backupRows)
        print("B2_E2E_PASS phase=\(backupPhase.rawValue) failure=\(failure) tables=\(backupRows.count) root=\(parent.path)")
    }

    func testFullChainRestoresFeedbackAndContinuesLearning() async throws { try await exercise(.none) }
    func testFullChainRestoresPendingQuestionAndContinuesLearning() async throws { try await exercise(.none, backupPhase: .answering) }
    func testFullChainRetriesAfterAtomicImportRollback() async throws { try await exercise(.importing) }
    func testFullChainRetriesAfterBackupPublicationFailure() async throws { try await exercise(.backup) }
    func testFullChainRetriesAfterInstalledCandidateRollback() async throws { try await exercise(.restore) }
}
