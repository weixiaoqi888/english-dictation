import XCTest
import SwiftUI
import DictationDomain
import DictationImport
@testable import DictationPersistence
@testable import DictationAppSupport

@MainActor final class LibraryBackupTests: XCTestCase {
    private func eq<T: Equatable>(_ a: T, _ b: T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a, b, file: file, line: line)
    }
    private func folder() throws -> URL {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        guard root.path == root.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let url = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func fixture(active: Bool = false, feedback: Bool = false, version: Int = 2) async throws -> (URL, StartupService) {
        let dir = try folder(), url = dir.appendingPathComponent("learning.sqlite")
        let store = try LearningStore(databaseURL: url)
        let csv = try await ImportValidator.prepare(Data("word,meaning_zh,sentence_en,source_name\napple,苹果,This is an apple.,Synthetic\nwindow,窗户,,Synthetic\n".utf8))
        let preview = try await store.bindImportPreview(csv)
        _ = try await store.confirmImport(preview.review(requestID: UUID().uuidString, selected: [2,3], acknowledged: [2,3]))
        if active {
            let s = try await store.startOrResume()
            try await store.backupTestVersion(version)
            if feedback { _ = try await store.submit(sessionID: s.id, position: 0, submissionID: UUID().uuidString, rawInput: "xyz") }
        }
        try await store.close()
        let service = StartupService(databaseURL: url)
        guard case .ready = await service.inspect() else { throw CoreError.invalidState }
        return (dir, service)
    }
    private func settle(_ model: LibraryBackupModel) async {
        for _ in 0..<5000 {
            if !model.busy { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Backup UI did not settle")
    }
    private func comparable(_ url: URL) throws -> String {
        let db = try SQLiteConnection(url, readOnly: true); defer { try? db.close() }
        let tables = try db.rows("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
        var values: [[String]] = []
        for table in tables {
            let name = try table.text("name")
            let rows = try db.rows("SELECT * FROM \(name)")
            let strings = try rows.map { row -> String in
                let fields = row.fields.keys.sorted().filter { !(name == "library_metadata" && $0 == "activation_id") }.map { key -> [String] in
                    switch row.fields[key]! {
                    case .null: return [key,"NULL"]
                    case .integer(let x): return [key,"INTEGER",String(x)]
                    case .text(let x): return [key,"TEXT",x]
                    }
                }
                return String(decoding: try BackupService.encoded(fields), as: UTF8.self)
            }.sorted()
            values.append([name] + strings)
        }
        return BackupService.hash(try BackupService.encoded(values))
    }
    func testFullBackupAndRestorePreserveAllTablesAndFourSessionStates() async throws {
        for version in [1,2] { for feedback in [false,true] {
            let (source, service) = try await fixture(active: true, feedback: feedback, version: version)
            let before = try comparable(source.appendingPathComponent("learning.sqlite"))
            let backup = try await service.createFullBackup(in: source)
            eq(try comparable(backup.appendingPathComponent("learning.sqlite")), before)
            eq(try comparable(source.appendingPathComponent("learning.sqlite")), before)
            let (target, other) = try await fixture()
            let original = try comparable(target.appendingPathComponent("learning.sqlite"))
            let selected = try await other.prepareFullRestore(from: backup)
            let result = try await other.restoreFullBackup(selected)
            let protection = try XCTUnwrap(result.protectionBackup)
            eq(try comparable(protection.appendingPathComponent("learning.sqlite")), original)
            guard case .ready(_, let active) = await other.inspect() else { XCTFail(); return }
            XCTAssertTrue(active)
            eq(try comparable(target.appendingPathComponent("learning.sqlite")), before)
            let resumed = try await other.startPractice()
            eq(resumed.answerVersion, version); eq(resumed.phase, feedback ? .feedback : .answering)
            eq(resumed.answers.count, feedback ? 1 : 0)
            try await other.close(); try await service.close()
        } }
    }
    func testActiveTargetRefusesRestoreButStillAllowsBackup() async throws {
        let (source, service) = try await fixture(), (target, other) = try await fixture(active: true)
        let backup = try await service.createFullBackup(in: source)
        let before = try comparable(target.appendingPathComponent("learning.sqlite"))
        do { _ = try await other.prepareFullRestore(from: backup); XCTFail() }
        catch { eq(error as? RestoreError, .activeSession) }
        _ = try await other.createFullBackup(in: target)
        eq(try comparable(target.appendingPathComponent("learning.sqlite")), before)
        try await service.close(); try await other.close()
    }
    func testChangedBackupAfterConfirmationRefusedWithoutChangingTarget() async throws {
        let (source, service) = try await fixture(), (target, other) = try await fixture()
        let backup = try await service.createFullBackup(in: source)
        let selected = try await other.prepareFullRestore(from: backup)
        let before = try comparable(target.appendingPathComponent("learning.sqlite"))
        try Data("invalid".utf8).write(to: backup.appendingPathComponent("COMPLETE"))
        do { _ = try await other.restoreFullBackup(selected); XCTFail() } catch {}
        eq(try comparable(target.appendingPathComponent("learning.sqlite")), before)
        guard case .ready = await other.inspect() else { XCTFail(); return }
        try await service.close(); try await other.close()
    }
    func testChangedCurrentLibraryAfterConfirmationRefused() async throws {
        let (source, service) = try await fixture(), (target, other) = try await fixture()
        let backup = try await service.createFullBackup(in: source), selected = try await other.prepareFullRestore(from: backup)
        _ = try await other.startPractice()
        let before = try comparable(target.appendingPathComponent("learning.sqlite"))
        do { _ = try await other.restoreFullBackup(selected); XCTFail() } catch {}
        eq(try comparable(target.appendingPathComponent("learning.sqlite")), before)
        try await service.close(); try await other.close()
    }
    func testPanelCancelAndRestoreCancelDoNotMutateData() async throws {
        let (dir, service) = try await fixture(), model = LibraryBackupModel(service: service)
        let backup = try await service.createFullBackup(in: dir)
        let before = try comparable(dir.appendingPathComponent("learning.sqlite"))
        model.open(); let id = try XCTUnwrap(model.beginSelection())
        XCTAssertNil(model.beginSelection()); model.receiveSelection(nil, kind: .backupFolder, id: id)
        XCTAssertFalse(model.busy); XCTAssertTrue(model.message.isEmpty)
        let id2 = try XCTUnwrap(model.beginSelection())
        model.receiveSelection(backup, kind: .restorePackage, id: id2); await settle(model)
        XCTAssertNotNil(model.preview); model.cancelRestore(); model.confirmRestore()
        XCTAssertFalse(model.busy); XCTAssertNil(model.preview)
        eq(try comparable(dir.appendingPathComponent("learning.sqlite")), before)
        model.dismiss(); try await service.close()
    }
    func testRepeatedConfirmationAndLeaveWhileBusyDoNotRepeatRestore() async throws {
        let (source, service) = try await fixture(active: true), (_, other) = try await fixture()
        let backup = try await service.createFullBackup(in: source), model = LibraryBackupModel(service: other)
        model.open(); let id = try XCTUnwrap(model.beginSelection())
        model.receiveSelection(backup, kind: .restorePackage, id: id); await settle(model)
        XCTAssertNotNil(model.preview)
        model.confirmRestore(); XCTAssertTrue(model.busy)
        model.confirmRestore(); model.dismiss(); model.leave()
        XCTAssertTrue(model.isPresented)
        await settle(model)
        XCTAssertNotNil(model.protectionBackup); XCTAssertTrue(model.message.hasPrefix("恢复完成"))
        let protection = model.protectionBackup
        model.confirmRestore(); XCTAssertFalse(model.busy); eq(model.protectionBackup, protection)
        model.dismiss(); try await service.close(); try await other.close()
    }
    func testInvalidBackupReportsFailureAndUIRemainsUsable() async throws {
        let (dir, service) = try await fixture(), model = LibraryBackupModel(service: service)
        model.open(); let id = try XCTUnwrap(model.beginSelection())
        model.receiveSelection(dir.appendingPathComponent("missing.edbackup"), kind: .restorePackage, id: id)
        await settle(model); XCTAssertNil(model.preview); XCTAssertFalse(model.message.isEmpty)
        model.dismiss(); XCTAssertFalse(model.isPresented)
        _ = try await service.fetchLibrarySnapshot(); try await service.close()
    }
    func testBackupUIWritesUniquePackagesAndRejectsStalePanelCallback() async throws {
        let (dir, service) = try await fixture(), model = LibraryBackupModel(service: service)
        model.open(); let id = try XCTUnwrap(model.beginSelection())
        model.receiveSelection(dir, kind: .backupFolder, id: UUID()); XCTAssertTrue(model.busy)
        model.receiveSelection(dir, kind: .backupFolder, id: id); await settle(model)
        let first = try XCTUnwrap(model.savedBackup)
        let id2 = try XCTUnwrap(model.beginSelection())
        model.receiveSelection(dir, kind: .backupFolder, id: id2); await settle(model)
        let second = try XCTUnwrap(model.savedBackup); XCTAssertNotEqual(first, second)
        eq(try BackupService.validate(at: first).statistics, try BackupService.validate(at: second).statistics)
        try await service.close()
    }
    func testViewConstructsWithoutChoosingFiles() async throws {
        let (_, service) = try await fixture(), model = LibraryBackupModel(service: service)
        let view = NSHostingView(rootView: LibraryBackupView(model: model))
        XCTAssertGreaterThan(view.fittingSize.height, 0)
        let library = NSHostingView(rootView: LibraryView(service: service, backup: model, leave: {}))
        XCTAssertGreaterThan(library.fittingSize.height, 0)
        try await service.close()
    }

    func testRestoreInvalidatesPreviouslyPreparedImport() async throws {
        let (source, service) = try await fixture(), (_, other) = try await fixture()
        let backup = try await service.createFullBackup(in: source)
        let file = try await ImportValidator.prepare(Data("word\nnewword\n".utf8))
        let preview = try await other.bindImportPreview(file)
        let request = try preview.review(requestID: UUID().uuidString, selected: [2], acknowledged: [2])
        let selection = try await other.prepareFullRestore(from: backup)
        _ = try await other.restoreFullBackup(selection)
        guard case .ready = await other.inspect() else { XCTFail(); return }
        do { _ = try await other.confirmImport(request); XCTFail("Old import must be rejected") } catch {}
        eq(try await other.fetchLibrarySnapshot().statistics.total, 2)
        try await service.close(); try await other.close()
    }

    func testBackupDestinationFailurePreservesCurrentDataAndAllowsRetry() async throws {
        let (dir, service) = try await fixture(active: true, feedback: true)
        let before = try comparable(dir.appendingPathComponent("learning.sqlite"))
        do { _ = try await service.createFullBackup(in: dir.appendingPathComponent("missing")); XCTFail() } catch {}
        eq(try comparable(dir.appendingPathComponent("learning.sqlite")), before)
        _ = try await service.createFullBackup(in: dir)
        eq(try comparable(dir.appendingPathComponent("learning.sqlite")), before)
        try await service.close()
    }
}
extension LearningStore {
    fileprivate func backupTestVersion(_ version: Int) throws { try db.execute("UPDATE sessions SET answer_version=?", [.integer(Int64(version))]) }
}
