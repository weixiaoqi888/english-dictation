import XCTest
import Foundation
import Darwin
import DictationDomain
import DictationImport
@testable import DictationPersistence

@MainActor final class BackupTests: XCTestCase {
    private func seed(_ url: URL) async throws -> LearningStore {
        let store = try LearningStore(databaseURL: url)
        let file = try await ImportValidator.prepare(Data("word,meaning_zh,license_text,source_version\napple,TEST_ONLY,TEST_LICENSE,v1\nwindow,TEST_ONLY,TEST_LICENSE,v1".utf8))
        let preview = try await store.bindImportPreview(file)
        _ = try await store.confirmImport(preview.review(requestID: "TEST_ONLY_backup", selected: [2,3], acknowledged: [2,3]))
        _ = try await answer(store, correct: false)
        return store
    }
    private func logical(_ url: URL) throws -> String {
        let db = try SQLiteConnection(url, readOnly: true); defer { try? db.close() }
        return try db.readTransaction {
            try ["words","sources","word_content","pronunciation_checks","sessions","session_items","answer_events","schema_migrations","library_metadata","import_batches"].map { table in
                table + (try db.rows("SELECT * FROM \(table) ORDER BY rowid").map { row in
                    row.fields.keys.sorted().map { key in
                        switch row.fields[key]! {
                        case .null: return key + "=NULL"
                        case .integer(let v): return key + "=I\(v)"
                        case .text(let v): return key + "=T\(v.utf8.count):\(v)"
                        }
                    }.joined(separator: "|")
                }).joined(separator: "\n")
            }.joined(separator: "\nTABLE\n")
        }
    }
    private func hashes(_ url: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for suffix in ["", "-wal"] {
            let path = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: path.path) { result[suffix] = try BackupFiles.digestFile(path).sha256 }
        }
        return result
    }
    private func clone(_ package: URL) throws -> URL {
        let copy = package.deletingLastPathComponent().appendingPathComponent("TEST_COPY-\(UUID().uuidString).edbackup")
        try FileManager.default.copyItem(at: package, to: copy)
        return copy
    }
    // Deliberately edits only cloned test packages, never the original evidence or user files.
    private func reseal(_ package: URL) throws {
        let manifestURL = package.appendingPathComponent("manifest.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        let digest = try BackupFiles.digestFile(package.appendingPathComponent("learning.sqlite"))
        manifest["databaseSHA256"] = digest.sha256; manifest["databaseBytes"] = digest.bytes
        let bytes = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try bytes.write(to: manifestURL)
        let marker = BackupComplete(backupID: manifest["backupID"] as! String, manifestSHA256: BackupService.hash(bytes))
        try BackupService.encoded(marker).write(to: package.appendingPathComponent("COMPLETE"))
    }
    func testCompletePackagePreservesAllDataAndActiveSession() async throws {
        let url = try databaseURL(), store = try await seed(url)
        let before = try logical(url), originalHashes = try hashes(url)
        let package = try await store.createBackup(in: url.deletingLastPathComponent())
        equal(Set(try FileManager.default.contentsOfDirectory(atPath: package.path)), Set(["learning.sqlite","manifest.json","COMPLETE"]))
        let manifest = try BackupService.validate(at: package)
        equal(manifest.statistics.total, 2); equal(manifest.statistics.b, 1)
        equal(manifest.statistics.answers, 1); equal(manifest.statistics.sources, 2)
        equal(manifest.statistics.contents, 2); equal(manifest.statistics.importBatches, 1)
        equal(manifest.statistics.phase, "feedback")
        equal(try logical(package.appendingPathComponent("learning.sqlite")), before)
        equal(try hashes(url), originalHashes)
        try await store.close()
    }
    func testWALUncheckpointedDataIsIncluded() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL: url)
        let blocker = try SQLiteConnection(url)
        try blocker.execute("PRAGMA wal_autocheckpoint=0")
        _ = try await store.addWord("apple")
        XCTAssertGreaterThan(try Data(contentsOf: URL(fileURLWithPath: url.path + "-wal")).count, 32)
        let package = try await store.createBackup(in: url.deletingLastPathComponent())
        equal(try BackupService.validate(at: package).statistics.a, 1)
        let header = try Data(contentsOf: package.appendingPathComponent("learning.sqlite"))
        equal(header[18], 1); equal(header[19], 1)
        try blocker.close(); try await store.close()
    }
    func testStatisticsComeFromSnapshotNotChangedSource() async throws {
        let url = try databaseURL(), store = try await seed(url)
        let package = try await store.createBackup(in: url.deletingLastPathComponent(), backupID: UUID(), hooks: BackupHooks(point: { phase in
            if phase == .snapshotComplete {
                let writer = try SQLiteConnection(url)
                try writer.execute("INSERT INTO words(id,original_spelling,word_key,created_at,updated_at) VALUES('TEST_NEW','river','river',0,0)")
                try writer.close()
            }
        }))
        equal(try BackupService.validate(at: package).statistics.total, 2)
        equal(try await store.fetchLibraryStatistics().total, 3)
        try await store.close()
    }
    func testExistingDestinationNeverOverwritten() async throws {
        let url = try databaseURL(), store = try await seed(url), id = UUID()
        let package = try await store.createBackup(in: url.deletingLastPathComponent(), backupID: id)
        let before = try Data(contentsOf: package.appendingPathComponent("manifest.json"))
        await fails { _ = try await store.createBackup(in: url.deletingLastPathComponent(), backupID: id) }
        equal(try Data(contentsOf: package.appendingPathComponent("manifest.json")), before)
        _ = try BackupService.validate(at: package); try await store.close()
    }
    func testDestinationCreatedDuringPublicationWinsWithoutOverwrite() async throws {
        let url = try databaseURL(), store = try await seed(url), id = UUID(), parent = url.deletingLastPathComponent()
        let final = parent.appendingPathComponent("EnglishDictation-\(id.uuidString).edbackup")
        await fails {
            _ = try await store.createBackup(in: parent, backupID: id, hooks: BackupHooks(point: { phase in
                if phase == .beforePublish { try FileManager.default.createDirectory(at: final, withIntermediateDirectories: false); try BackupFiles.write(Data("KEEP".utf8), at: final.appendingPathComponent("owner.txt")) }
            }))
        }
        equal(try String(contentsOf: final.appendingPathComponent("owner.txt"), encoding: .utf8), "KEEP")
        try await store.close()
    }
    func testInjectedFailuresLeaveSourceUnchangedAndNoValidPartial() async throws {
        for phase in BackupPoint.allCases where phase != .afterPublish {
            let url = try databaseURL(), store = try await seed(url), parent = url.deletingLastPathComponent()
            let before = try logical(url), originalHashes = try hashes(url)
            await fails { _ = try await store.createBackup(in: parent, backupID: UUID(), hooks: BackupHooks(point: { if $0 == phase { throw BackupError.io(EIO) } })) }
            equal(try logical(url), before); equal(try hashes(url), originalHashes)
            for path in try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) where path.pathExtension == "partial" {
                XCTAssertThrowsError(try BackupService.validate(at: path))
            }
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: parent.path).contains { $0.hasSuffix(".edbackup") })
            try await store.close()
        }
    }
    func testSpaceAndPermissionFaultInjection() async throws {
        let url = try databaseURL(), store = try await seed(url), parent = url.deletingLastPathComponent()
        let before = try logical(url), originalHashes = try hashes(url)
        await fails { _ = try await store.createBackup(in: parent, backupID: UUID(), hooks: BackupHooks(available: 0)) }
        for error in [ENOSPC, EACCES, EROFS] {
            await fails { _ = try await store.createBackup(in: parent, backupID: UUID(), hooks: BackupHooks(point: { if $0 == .manifestWritten { throw BackupError.io(error) } })) }
        }
        equal(try logical(url), before); equal(try hashes(url), originalHashes)
        try await store.close()
    }
    func testReadOnlyDestinationPermissionFailure() async throws {
        let url = try databaseURL(), store = try await seed(url)
        let destination = url.deletingLastPathComponent().appendingPathComponent("TEST_ONLY_readonly")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        guard chmod(destination.path, 0o500) == 0 else { throw BackupError.io(errno) }
        // Only restore the permission of this newly-created isolated test directory.
        defer { _ = chmod(destination.path, 0o700) }
        await fails { _ = try await store.createBackup(in: destination) }
        equal(try await store.fetchLibraryStatistics().total, 2); try await store.close()
    }
    func testCorruptedDatabaseManifestAndCompleteRejected() async throws {
        let url = try databaseURL(), store = try await seed(url)
        let package = try await store.createBackup(in: url.deletingLastPathComponent())
        for name in ["learning.sqlite","manifest.json","COMPLETE"] {
            let copy = try clone(package)
            try Data("TEST_CORRUPTED".utf8).write(to: copy.appendingPathComponent(name))
            XCTAssertThrowsError(try BackupService.validate(at: copy))
        }
        try await store.close()
    }
    func testDatabaseValidationNotJustChecksums() async throws {
        let url = try databaseURL(), store = try await seed(url)
        let package = try await store.createBackup(in: url.deletingLastPathComponent())
        for sql in ["PRAGMA application_id=123", "PRAGMA user_version=999", "UPDATE words SET group_code='C',b_correct_streak=0", "PRAGMA foreign_keys=OFF; UPDATE words SET spelling_source_id='missing'", "DROP INDEX words_group"] {
            let copy = try clone(package), db = try SQLiteConnection(copy.appendingPathComponent("learning.sqlite"))
            try db.executeScript(sql); try db.close(); try reseal(copy)
            XCTAssertThrowsError(try BackupService.validate(at: copy), sql)
        }
        try await store.close()
    }
    func testManifestStatisticsMismatchRejectedEvenWithNewCompleteHash() async throws {
        let url = try databaseURL(), store = try await seed(url)
        let package = try await store.createBackup(in: url.deletingLastPathComponent()), copy = try clone(package)
        let path = copy.appendingPathComponent("manifest.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var stats = json["statistics"] as! [String: Any]; stats["total"] = 999; json["statistics"] = stats
        try JSONSerialization.data(withJSONObject: json).write(to: path); try reseal(copy)
        XCTAssertThrowsError(try BackupService.validate(at: copy)); try await store.close()
    }
    func testUnexpectedWALAndSymlinkRejected() async throws {
        let url = try databaseURL(), store = try await seed(url)
        let package = try await store.createBackup(in: url.deletingLastPathComponent()), copy = try clone(package)
        try BackupFiles.write(Data("TEST_WAL".utf8), at: copy.appendingPathComponent("learning.sqlite-wal"))
        XCTAssertThrowsError(try BackupService.validate(at: copy))
        let link = package.deletingLastPathComponent().appendingPathComponent("TEST_LINK.edbackup")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: package)
        XCTAssertThrowsError(try BackupService.validate(at: link))
        let directory = package.deletingLastPathComponent().appendingPathComponent("TEST_FILELINK.edbackup")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for name in ["learning.sqlite","manifest.json","COMPLETE"] { try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent(name), withDestinationURL: package.appendingPathComponent(name)) }
        XCTAssertThrowsError(try BackupService.validate(at: directory)); try await store.close()
    }
    func testMoveWholePackageToDifferentDirectoryAndValidateReadOnly() async throws {
        let url = try databaseURL(), store = try await seed(url)
        let package = try await store.createBackup(in: url.deletingLastPathComponent())
        let other = try databaseURL().deletingLastPathComponent().appendingPathComponent("MOVED.edbackup")
        try FileManager.default.copyItem(at: package, to: other)
        let before = try BackupFiles.digestFile(other.appendingPathComponent("learning.sqlite"))
        equal(try BackupService.validate(at: other), try BackupService.validate(at: package))
        equal(try BackupFiles.digestFile(other.appendingPathComponent("learning.sqlite")).sha256, before.sha256)
        try await store.close()
    }
    func testProcessExitAtEveryPublicationStage() async throws {
        guard let executable = ProcessInfo.processInfo.environment["B1_PROBE"] else { throw DatabaseError.invalidLocation }
        for phase in BackupPoint.allCases {
            let url = try databaseURL(), store = try await seed(url)
            try await store.close(); let before = try logical(url)
            let process = Process(); process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["backup-crash-" + phase.rawValue, url.path]; process.environment = ProcessInfo.processInfo.environment
            try process.run(); process.waitUntilExit(); equal(process.terminationStatus, 81)
            equal(try logical(url), before)
            let final = url.deletingLastPathComponent().appendingPathComponent("EnglishDictation-11111111-1111-4111-8111-111111111111.edbackup")
            if phase == .afterPublish { equal(try BackupService.validate(at: final).statistics.total, 2) }
            else { XCTAssertFalse(FileManager.default.fileExists(atPath: final.path)) }
            for item in try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil) where item.pathExtension == "partial" {
                XCTAssertThrowsError(try BackupService.validate(at: item))
            }
        }
    }
    func testHistoricalAnswerAndQuestionSnapshotTamperingRejected() async throws {
        let url = try databaseURL(), store = try await seed(url)
        let package = try await store.createBackup(in: url.deletingLastPathComponent())
        for sql in ["UPDATE answer_events SET correct=1", "UPDATE answer_events SET before_group='C'", "UPDATE session_items SET expected_key='tampered'"] {
            let copy = try clone(package), db = try SQLiteConnection(copy.appendingPathComponent("learning.sqlite"))
            try db.executeScript(sql); try db.close(); try reseal(copy)
            XCTAssertThrowsError(try BackupService.validate(at: copy))
        }
        try await store.close()
    }
    func testCorruptSourceFailsWithoutPublishingOrChangingSource() async throws {
        let url = try databaseURL(), store = try await seed(url), parent = url.deletingLastPathComponent()
        let writer = try SQLiteConnection(url)
        try writer.execute("UPDATE answer_events SET correct=1"); try writer.close()
        let before = try hashes(url)
        await fails { _ = try await store.createBackup(in: parent) }
        equal(try hashes(url), before)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: parent.path).contains { $0.hasSuffix(".edbackup") })
        try await store.close()
    }

}
