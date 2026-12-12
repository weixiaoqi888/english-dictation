import XCTest
import SwiftUI
import Darwin
import CryptoKit
import os
import DictationDomain
import DictationImport
@testable import DictationPersistence
@testable import DictationAppSupport

private actor ExportGate<T: Sendable> {
    var calls = 0
    var pending: [Int: CheckedContinuation<T, Error>] = [:]
    func wait() async throws -> T {
        calls += 1; let id = calls
        return try await withCheckedThrowingContinuation { pending[id] = $0 }
    }
    func finish(_ id: Int, _ value: T) { pending.removeValue(forKey: id)?.resume(returning: value) }
}
extension LearningStore {
    fileprivate func exportLegacy() throws { try db.execute("UPDATE sessions SET answer_version=1") }
    fileprivate func exportActivation() throws { try db.execute("UPDATE library_metadata SET activation_id=lower(hex(randomblob(16)))") }
    fileprivate func exportSeed(_ count: Int) throws {
        try db.transaction {
            for index in 0..<count {
                var n = index, s = ""
                repeat { s = String(UnicodeScalar(97 + n % 26)!) + s; n /= 26 } while n > 0
                _ = try addWordInTransaction("Sample  " + s)
            }
        }
    }
    fileprivate func exportMeasuredRead() throws -> (LibrarySnapshot, Bool) { (try fetchLibrarySnapshot(), Thread.isMainThread) }
}
extension CSVExportEncoder {
    fileprivate func exportMeasuredEncode(_ snapshot: LibrarySnapshot) throws -> (CSVExportPreparation, Bool) {
        (try encode(snapshot, capturedAt: Date()), Thread.isMainThread)
    }
}
extension CSVFilePublisher {
    fileprivate func exportMeasuredPublish(_ data: Data, _ url: URL) throws -> (CSVPublishedFile, Bool) {
        (try publish(data, to: url), Thread.isMainThread)
    }
}

@MainActor final class CSVExportTests: XCTestCase {
    private func eq<T: Equatable>(_ a: T, _ b: T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a, b, file: file, line: line)
    }
    private func fresh() throws -> (URL, LearningStore) {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        guard root.path == root.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, try LearningStore(databaseURL: folder.appendingPathComponent("learning.sqlite")))
    }
    private func eventually(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<5000 { if condition() { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("Export did not settle")
    }
    private func operations(_ store: LearningStore,
        load: (@Sendable () async throws -> LibrarySnapshot)? = nil,
        encode: (@Sendable (LibrarySnapshot, Date) async throws -> CSVExportPreparation)? = nil,
        publish: (@Sendable (Data, URL) async throws -> CSVPublishedFile)? = nil) -> CSVExportOperations {
        let encoder = CSVExportEncoder(), publisher = CSVFilePublisher()
        return CSVExportOperations(load: load ?? { try await store.fetchLibrarySnapshot() },
            encode: encode ?? { try await encoder.encode($0, capturedAt: $1) },
            validate: { identity in
                let current = try await store.libraryIdentity()
                guard current.libraryID == identity.libraryID, current.activationID == identity.activationID else { throw CoreError.invalidState }
            }, publish: publish ?? { try await publisher.publish($0, to: $1) })
    }
    private func ready(_ model: CSVExportModel) async {
        model.begin(); await eventually { model.state == .selectingDestination || model.state == .failed }
        eq(model.state, .selectingDestination)
    }
    private func exported(_ model: CSVExportModel, _ url: URL) async {
        await ready(model); model.receiveSelection(url, id: model.selectionID)
        await eventually { model.state == .succeeded || model.state == .failed || model.state == .outcomeUnknown }
        eq(model.state, .succeeded)
    }
    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func failure(_ writer: CSVFilePublisher, _ url: URL, expected: CSVPublishFailure) async throws -> CSVPublishError {
        do { _ = try await writer.publish(Data("word\nApple\n".utf8), to: url); XCTFail("Unexpected publication") }
        catch let error as CSVPublishError { eq(error.reason, expected); return error }
        throw CoreError.invalidState
    }

    func testEmptyLibraryExactBytesAndActualResult() async throws {
        let (folder, store) = try fresh(), model = CSVExportModel(operations: operations(store)), url = folder.appendingPathComponent("empty.csv")
        await exported(model, url)
        eq(try Data(contentsOf: url), Data("word\n".utf8)); eq(model.result?.bytes, 5)
        eq(model.preparation?.csv.recordCount, 0); eq(model.result?.sha256, digest(Data("word\n".utf8)))
        try await store.close()
    }
    func testAllABCOriginalSpellingStableBytesAndSearchIndependence() async throws {
        let (folder, store) = try fresh()
        for word in ["Apple", "don't", "state-of-the-art", "Net  Worth"] { _ = try await store.addWord(word) }
        var session = try await store.startOrResume()
        while let q = session.currentQuestion {
            _ = try await store.submit(sessionID: session.id, position: q.position, submissionID: UUID().uuidString, rawInput: q.spelling == "Apple" ? "wrong" : q.spelling)
            session = try await store.advance(sessionID: session.id, expectedPosition: q.position)
        }
        _ = try await store.addWord("Zebra")
        let browser = LibraryModel(load: { try await store.fetchLibrarySnapshot() }); await browser.enter()
        await eventually { browser.state == .loaded }
        for (i, query) in ["apple", "no match"].enumerated() {
            browser.query = query; await eventually { browser.state != .loading }
            let model = CSVExportModel(operations: operations(store)), url = folder.appendingPathComponent("all-\(i).csv")
            await exported(model, url)
            eq(try Data(contentsOf: url), Data("word\nApple\ndon't\nNet  Worth\nstate-of-the-art\nZebra\n".utf8))
            eq(model.preparation?.csv.recordCount, 5)
        }
        eq(Set(try await store.allWords().map(\.state.group)), [.a, .b, .c]); browser.leave(); try await store.close()
    }
    func testLongHistoricalRecordIsCompleteAndDiagnosed() async throws {
        let (folder, store) = try fresh(); let word = String(repeating: "a", count: 65537)
        _ = try await store.addWord(word)
        let model = CSVExportModel(operations: operations(store)), url = folder.appendingPathComponent("long.csv")
        await exported(model, url); eq(try Data(contentsOf: url), Data(("word\n" + word + "\n").utf8))
        eq(model.preparation?.csv.importLimits.count, 2); eq(model.preparation?.csv.isWithinImportLimits, false)
        try await store.close()
    }
    func testReadAndEncodingFailureCreateNoFile() async throws {
        let (folder, store) = try fresh(), url = folder.appendingPathComponent("absent.csv")
        for encoding in [false, true] {
            let readFailure: @Sendable () async throws -> LibrarySnapshot = { throw CoreError.notFound }
            let encodeFailure: @Sendable (LibrarySnapshot, Date) async throws -> CSVExportPreparation = { _, _ in throw WordCSVEncodingError.invalidRecord("synthetic") }
            let model = CSVExportModel(operations: operations(store,
                load: encoding ? nil : readFailure,
                encode: encoding ? encodeFailure : nil))
            model.begin(); await eventually { model.state == .failed }
            XCTAssertTrue(model.message.contains(encoding ? "编码失败" : "读取完整词库"))
            model.receiveSelection(url, id: model.selectionID); XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        try await store.close()
    }
    func testSnapshotRemainsWholeAfterNewCommit() async throws {
        let (folder, store) = try fresh(); _ = try await store.addWord("Apple")
        let model = CSVExportModel(operations: operations(store)); await ready(model)
        let revision = model.preparation?.identity.dataRevision
        _ = try await store.addWord("Pear")
        model.receiveSelection(folder.appendingPathComponent("prior.csv"), id: model.selectionID)
        await eventually { model.state == .succeeded }
        eq(try Data(contentsOf: folder.appendingPathComponent("prior.csv")), Data("word\nApple\n".utf8))
        let current = try await store.libraryIdentity().dataRevision
        XCTAssertNotEqual(current, revision)
        try await store.close()
    }
    func testExistingFileDirectorySymlinkAndFIFOAreNeverOverwritten() async throws {
        let (folder, store) = try fresh(), writer = CSVFilePublisher()
        let original = folder.appendingPathComponent("original.csv"); try Data("ORIGINAL".utf8).write(to: original, options: .withoutOverwriting)
        let dir = folder.appendingPathComponent("dir.csv"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let link = folder.appendingPathComponent("link.csv"); XCTAssertEqual(symlink(original.path, link.path), 0)
        let fifo = folder.appendingPathComponent("fifo.csv"); XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        for url in [original, dir, link, fifo] { _ = try await failure(writer, url, expected: .exists) }
        eq(try Data(contentsOf: original), Data("ORIGINAL".utf8)); try await store.close()
    }
    func testFinalNameCreatedByIndependentProcessBeforePublish() async throws {
        let (folder, store) = try fresh(), url = folder.appendingPathComponent("race.csv")
        let writer = CSVFilePublisher(hook: { point, _ in
            if point == .beforePublish {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", "set -C; printf 'OTHER PROCESS' > \"$1\"", "export-race", url.path]
                try p.run(); p.waitUntilExit(); guard p.terminationStatus == 0 else { throw CoreError.invalidState }
            }
        })
        let error = try await failure(writer, url, expected: .exists)
        eq(try Data(contentsOf: url), Data("OTHER PROCESS".utf8))
        eq(try Data(contentsOf: XCTUnwrap(error.temporary)), Data("word\nApple\n".utf8)); try await store.close()
    }
    func testTemporaryNameCollisionIsExclusive() async throws {
        let (folder, store) = try fresh(), partial = folder.appendingPathComponent("collision.incomplete")
        try Data("KEEP".utf8).write(to: partial, options: .withoutOverwriting)
        let writer = CSVFilePublisher(temporaryName: { "collision.incomplete" })
        let e = try await failure(writer, folder.appendingPathComponent("final.csv"), expected: .exists)
        XCTAssertNil(e.temporary); eq(try Data(contentsOf: partial), Data("KEEP".utf8)); try await store.close()
    }
    func testReadOnlyDirectoryPermissionFailure() async throws {
        let (folder, store) = try fresh(), dir = folder.appendingPathComponent("readonly")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(dir.path, 0o500), 0)
        _ = try await failure(CSVFilePublisher(), dir.appendingPathComponent("result.csv"), expected: .permission)
        try await store.close()
    }
    func testShortWritesAndEINTRAreRetriedWithoutTruncation() async throws {
        let (folder, store) = try fresh(), url = folder.appendingPathComponent("short.csv")
        let interrupted = OSAllocatedUnfairLock(initialState: false)
        let writer = CSVFilePublisher(write: { fd, ptr, count in
            let inject = interrupted.withLock { seen in if seen { return false }; seen = true; return true }
            if inject { errno = EINTR; return -1 }
            return Darwin.write(fd, ptr, min(3, count))
        })
        let data = Data("word\nApple\nNet  Worth\n".utf8)
        let result = try await writer.publish(data, to: url); eq(try Data(contentsOf: url), data); eq(result.bytes, data.count)
        try await store.close()
    }
    func testDiskFullAndWriteSyncCloseFailuresRetainIncomplete() async throws {
        let (folder, store) = try fresh()
        for (i, point) in [CSVPublishPoint.writing, .syncing, .closing].enumerated() {
            let writer = CSVFilePublisher(hook: { p, _ in if p == point { throw CSVPublishFailure.write(ENOSPC) } })
            let final = folder.appendingPathComponent("failure-\(i).csv")
            let e = try await failure(writer, final, expected: .write(ENOSPC))
            XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(e.temporary).path))
        }
        try await store.close()
    }
    func testIntegrityCorruptionAndTemporaryReplacementNeverCleaned() async throws {
        let (folder, store) = try fresh()
        for replace in [false, true] {
            let writer = CSVFilePublisher(hook: { p, url in
                if p == .verifying {
                    if replace { try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("owned-original")) }
                    try Data("OTHER BYTES".utf8).write(to: url)
                }
            })
            let final = folder.appendingPathComponent("integrity-\(replace).csv")
            let e = try await failure(writer, final, expected: .integrity)
            eq(try Data(contentsOf: XCTUnwrap(e.temporary)), Data("OTHER BYTES".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
        }
        try await store.close()
    }
    func testUnsupportedPublishFailsWithoutFallback() async throws {
        let (folder, store) = try fresh(), final = folder.appendingPathComponent("unsupported.csv")
        let writer = CSVFilePublisher(hook: { p, _ in if p == .beforePublish { throw CSVPublishFailure.unsupported } })
        _ = try await failure(writer, final, expected: .unsupported)
        XCTAssertFalse(FileManager.default.fileExists(atPath: final.path)); try await store.close()
    }
    func testLostPublishResponseIsUnknownWithFinalFileAndNoRetry() async throws {
        let (folder, store) = try fresh(), final = folder.appendingPathComponent("unknown.csv")
        let writer = CSVFilePublisher(hook: { p, _ in if p == .afterPublish { throw CoreError.invalidState } })
        let model = CSVExportModel(operations: operations(store, publish: { try await writer.publish($0, to: $1) }))
        await ready(model); let id = model.selectionID; model.receiveSelection(final, id: id)
        await eventually { model.state == .outcomeUnknown }
        eq(try Data(contentsOf: final), Data("word\n".utf8)); XCTAssertFalse(model.canChooseAgain)
        model.receiveSelection(final, id: id); model.chooseAgain(); model.begin(); eq(model.state, .outcomeUnknown)
        try await store.close()
    }
    func testSaveCancelAndLateCallbackAreNotFailureOrPublication() async throws {
        let (folder, store) = try fresh(), model = CSVExportModel(operations: operations(store))
        await ready(model); let old = model.selectionID
        model.receiveSelection(nil, id: old); eq(model.state, .idle); XCTAssertFalse(model.isPresented)
        await ready(model); model.receiveSelection(folder.appendingPathComponent("late.csv"), id: old)
        eq(model.state, .selectingDestination); XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("late.csv").path))
        model.dismiss(); try await store.close()
    }
    func testLateSnapshotAndEncodingCannotReplaceNewRequest() async throws {
        let (_, store) = try fresh(), gate = ExportGate<LibrarySnapshot>(), encoderGate = ExportGate<CSVExportPreparation>()
        let snapshot = try await store.fetchLibrarySnapshot()
        for encoding in [false, true] {
            let delayedRead: @Sendable () async throws -> LibrarySnapshot = { try await gate.wait() }
            let delayedEncode: @Sendable (LibrarySnapshot, Date) async throws -> CSVExportPreparation = { _, _ in try await encoderGate.wait() }
            let model = CSVExportModel(operations: operations(store,
                load: encoding ? nil : delayedRead,
                encode: encoding ? delayedEncode : nil))
            model.begin()
            while (encoding ? await encoderGate.calls : await gate.calls) < 1 { await Task.yield() }
            model.leave(); model.begin()
            while (encoding ? await encoderGate.calls : await gate.calls) < 2 { await Task.yield() }
            if encoding { await encoderGate.finish(2, CSVExportPreparation(identity: snapshot.identity, capturedAt: Date(), csv: try WordCSVEncoder.encode([]))) }
            else { await gate.finish(2, snapshot) }
            await eventually { model.state == .selectingDestination }; let id = model.selectionID
            if encoding { await encoderGate.finish(1, CSVExportPreparation(identity: snapshot.identity, capturedAt: .distantPast, csv: try WordCSVEncoder.encode([]))) }
            else { await gate.finish(1, snapshot) }
            try await Task.sleep(for: .milliseconds(10)); eq(model.selectionID, id)
            XCTAssertNotEqual(model.preparation?.capturedAt, Date.distantPast); model.dismiss()
        }
        try await store.close()
    }
    func testDuplicateClickAndViewLeaveDoNotCancelPublication() async throws {
        let (folder, store) = try fresh(), gate = ExportGate<CSVPublishedFile>()
        let model = CSVExportModel(operations: operations(store, publish: { _, _ in try await gate.wait() }))
        await ready(model); let id = model.selectionID, url = folder.appendingPathComponent("held.csv")
        model.receiveSelection(url, id: id); model.receiveSelection(url, id: id); model.leave(); model.dismiss(); model.begin()
        while await gate.calls < 1 { await Task.yield() }
        eq(await gate.calls, 1); eq(model.state, .publishing)
        let actual = try await CSVFilePublisher().publish(Data("word\n".utf8), to: url)
        await gate.finish(1, actual); await eventually { model.state == .succeeded }
        eq(model.result?.bytes, 5); try await store.close()
    }
    func testImportConfirmationBlocksExportStart() async throws {
        let (_, store) = try fresh()
        var importConfirming = true
        let model = CSVExportModel(operations: operations(store), canStart: { !importConfirming })
        model.begin(); eq(model.state, .idle); XCTAssertFalse(model.isPresented)
        importConfirming = false; await ready(model); model.dismiss(); try await store.close()
    }
    func testActivationChangeAndContextInvalidationBeforePublish() async throws {
        let (folder, store) = try fresh(), model = CSVExportModel(operations: operations(store))
        await ready(model); try await store.exportActivation()
        let url = folder.appendingPathComponent("stale.csv"); model.receiveSelection(url, id: model.selectionID)
        await eventually { model.state == .failed }; XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        model.dismiss(); await ready(model); let old = model.selectionID; model.contextInvalidated()
        model.receiveSelection(url, id: old); eq(model.state, .failed); XCTAssertNil(model.preparation)
        try await store.close()
    }
    func testServiceLifecycleAndNativePanelRefusesExistingFile() async throws {
        let (folder, store) = try fresh(); try await store.close()
        let service = StartupService(databaseURL: folder.appendingPathComponent("learning.sqlite")); _ = await service.inspect()
        let importer = CSVImportModel(service: service), exporter = CSVExportModel(service: service, importer: importer)
        importer.open(); exporter.begin(); eq(exporter.state, .idle); importer.dismiss()
        await ready(exporter); let url = folder.appendingPathComponent("result.csv")
        exporter.receiveSelection(url, id: exporter.selectionID); await eventually { exporter.state == .succeeded }
        let panel = CSVSavePanel(); XCTAssertThrowsError(try panel.panel(panel, validate: url))
        XCTAssertNoThrow(try panel.panel(panel, validate: folder.appendingPathComponent("new.csv")))
        exporter.dismiss(); await ready(exporter); try await service.close(); await eventually { exporter.state == .failed }
    }
    func testV1V2AnsweringFeedbackAllBusinessDataReadOnly() async throws {
        for version in [1, 2] { for feedback in [false, true] {
            let (folder, store) = try fresh(); let word = try await store.addWord("Apple").word
            let source = SourceRecord(kind: "synthetic", name: "SYNTHETIC_SOURCE"); try await store.saveSource(source)
            _ = try await store.appendContent(wordID: word.id, meaning: ContentField("合成释义", sourceID: source.id))
            let session = try await store.startOrResume(); if version == 1 { try await store.exportLegacy() }
            if feedback { _ = try await store.submit(sessionID: session.id, position: 0, submissionID: UUID().uuidString, rawInput: "wrong") }
            let before = try RestoreCoordinator.logicalDigest(folder.appendingPathComponent("learning.sqlite"))
            let identity = try await store.libraryIdentity(), active = try await store.activeSession()
            let model = CSVExportModel(operations: operations(store)), url = folder.appendingPathComponent("safe.csv")
            await exported(model, url); model.leave()
            eq(try RestoreCoordinator.logicalDigest(folder.appendingPathComponent("learning.sqlite")), before)
            eq(try await store.libraryIdentity(), identity); eq(try await store.activeSession(), active)
            eq(try Data(contentsOf: url), Data("word\nApple\n".utf8)); try await store.close()
        } }
    }
    func testExportReimportsThroughRealValidatorWithNewIDsAndAState() async throws {
        let (folder, store) = try fresh(), (_, other) = try fresh()
        for word in ["Net  Worth", "don't", "state-of-the-art"] { _ = try await store.addWord(word) }
        let old = try await store.allWords(), model = CSVExportModel(operations: operations(store)), url = folder.appendingPathComponent("roundtrip.csv")
        await exported(model, url)
        let data = try Data(contentsOf: url); let file = try await ImportValidator.prepare(data, checker: UnavailableSpellingChecker())
        let bound = try await other.bindImportPreview(file), ids = Set(file.rows.map(\.recordNumber))
        _ = try await other.confirmImport(bound.review(requestID: UUID().uuidString, selected: ids, acknowledged: ids))
        let new = try await other.allWords()
        eq(Set(old.map(\.spelling)), Set(new.map(\.spelling))); eq(Set(old.map(\.key)), Set(new.map(\.key)))
        XCTAssertTrue(Set(old.map(\.id)).isDisjoint(with: Set(new.map(\.id)))); eq(Set(new.map(\.state.group)), [.a])
        try await store.close(); try await other.close()
    }
    func testHostingAndSuggestedFilename() async throws {
        let (_, store) = try fresh(), model = CSVExportModel(operations: operations(store)); await ready(model)
        let host = NSHostingView(rootView: PracticePageScroll { CSVExportView(model: model) })
        host.frame = NSRect(x: 0, y: 0, width: 680, height: 600); host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertNotNil(CSVExportModel.suggestedFilename().range(of: "^EnglishDictation-words-[0-9]{8}-[0-9]{6}\\.csv$", options: .regularExpression))
        model.dismiss(); try await store.close()
    }
    func testIsolatedExportPerformanceExactBytesAndHashes() async throws {
        let evidence = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B36C3_EVIDENCE"]))
        var values: [[String: Any]] = []
        for count in [1000, 10000] {
            let (folder, store) = try fresh(); try await store.exportSeed(count)
            let before = try RestoreCoordinator.logicalDigest(folder.appendingPathComponent("learning.sqlite"))
            for iteration in 0..<2 {
                var usage = rusage(); getrusage(RUSAGE_SELF, &usage); let rss = usage.ru_maxrss
                let total = ContinuousClock.now; var start = ContinuousClock.now
                let (snapshot, readMain) = try await store.exportMeasuredRead(); let readMS = CSVFilePublisher.ms(start)
                start = .now; let (prepared, encodeMain) = try await CSVExportEncoder().exportMeasuredEncode(snapshot); let encodeMS = CSVFilePublisher.ms(start)
                let url = folder.appendingPathComponent("performance-\(iteration).csv")
                let (result, ioMain) = try await CSVFilePublisher().exportMeasuredPublish(prepared.csv.data, url)
                let totalMS = CSVFilePublisher.ms(total), actual = try Data(contentsOf: url)
                eq(actual, prepared.csv.data); eq(digest(actual), result.sha256); eq(result.bytes, actual.count)
                eq(prepared.csv.recordCount, count); eq(try CSVParser.parse(actual).count, count + 1)
                XCTAssertFalse(readMain); XCTAssertFalse(encodeMain); XCTAssertFalse(ioMain)
                getrusage(RUSAGE_SELF, &usage)
                values.append(["count":count,"iteration":iteration,"readMS":readMS,"encodeMS":encodeMS,"writeMS":result.writeMS,"verifyMS":result.verifyMS,"publishMS":result.publishMS,"totalMS":totalMS,"bytes":result.bytes,"sha256":result.sha256,"peakRSSBeforeBytes":rss,"peakRSSAfterBytes":usage.ru_maxrss,"readMain":readMain,"encodeMain":encodeMain,"ioMain":ioMain])
            }
            eq(try RestoreCoordinator.logicalDigest(folder.appendingPathComponent("learning.sqlite")), before); try await store.close()
        }
        let report: [String: Any] = ["measurements":values,"cache":"Fresh synthetic database, fixture and digest may warm OS cache. First and second reads; no cache flush. Debug build. No UI rendering measured.","memory":"Whole test-process peak RSS bytes, not per-operation allocation","os":ProcessInfo.processInfo.operatingSystemVersionString]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted,.sortedKeys]).write(to: evidence.appendingPathComponent("csv-export-performance.json"), options: .withoutOverwriting)
    }

    func testSymlinkAncestorAndNonCSVLocationRejected() async throws {
        let (folder, store) = try fresh()
        let real = folder.appendingPathComponent("real"), link = folder.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        XCTAssertEqual(symlink(real.path, link.path), 0)
        _ = try await failure(CSVFilePublisher(), link.appendingPathComponent("file.csv"), expected: .unsafeLocation)
        _ = try await failure(CSVFilePublisher(), real.appendingPathComponent("file.docx"), expected: .unsafeLocation)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
        try await store.close()
    }

    func testZeroWriteAndDiskFullCloseOwnedDescriptor() async throws {
        let (folder, store) = try fresh()
        for zero in [false, true] {
            let descriptor = OSAllocatedUnfairLock(initialState: Int32(-1))
            let writer = CSVFilePublisher(write: { fd, _, _ in
                descriptor.withLock { $0 = fd }; errno = ENOSPC; return zero ? 0 : -1
            })
            let final = folder.appendingPathComponent("io-\(zero).csv")
            let error = try await failure(writer, final, expected: .write(zero ? EIO : ENOSPC))
            XCTAssertNotNil(error.temporary); XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
            let fd = descriptor.withLock { $0 }; XCTAssertGreaterThanOrEqual(fd, 0)
            eq(fcntl(fd, F_GETFD), -1); eq(errno, EBADF)
        }
        try await store.close()
    }

    func testReplacementAfterVerificationIsRejectedAndRetained() async throws {
        let (folder, store) = try fresh(), final = folder.appendingPathComponent("replaced.csv")
        let writer = CSVFilePublisher(hook: { point, url in
            if point == .beforePublish {
                try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("original"))
                try Data("word\nOther\n".utf8).write(to: url, options: .withoutOverwriting)
            }
        })
        let error = try await failure(writer, final, expected: .integrity)
        eq(try Data(contentsOf: XCTUnwrap(error.temporary)), Data("word\nOther\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: final.path)); try await store.close()
    }

    func testWrongLibraryRejectedAndInvalidationWhileAwaitingValidation() async throws {
        let (folder, store) = try fresh(), (_, other) = try fresh()
        let encoder = CSVExportEncoder(), writer = CSVFilePublisher(), gate = ExportGate<Void>()
        let snapshot = try await other.fetchLibrarySnapshot()
        let wrong = CSVExportModel(operations: operations(store, load: { snapshot }))
        wrong.begin(); await eventually { wrong.state == .failed }; XCTAssertNil(wrong.preparation)
        let ops = CSVExportOperations(load: { try await store.fetchLibrarySnapshot() },
            encode: { try await encoder.encode($0, capturedAt: $1) },
            validate: { _ in try await gate.wait() }, publish: { try await writer.publish($0, to: $1) })
        let model = CSVExportModel(operations: ops)
        model.begin(); while await gate.calls < 1 { await Task.yield() }; await gate.finish(1, ())
        await eventually { model.state == .selectingDestination }
        let url = folder.appendingPathComponent("invalidated.csv")
        model.receiveSelection(url, id: model.selectionID)
        while await gate.calls < 2 { await Task.yield() }
        model.contextInvalidated(); await gate.finish(2, ())
        try await Task.sleep(for: .milliseconds(10)); eq(model.state, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)); try await store.close(); try await other.close()
    }

    func testCancelledCallerAndContextChangeAfterHandoffStillPublishOnce() async throws {
        let (folder, store) = try fresh(), gate = ExportGate<CSVPublishedFile>()
        let model = CSVExportModel(operations: operations(store, publish: { _, _ in try await gate.wait() }))
        await ready(model); let url = folder.appendingPathComponent("cancelled-caller.csv")
        let task = Task { model.receiveSelection(url, id: model.selectionID) }
        await task.value; task.cancel()
        while await gate.calls < 1 { await Task.yield() }
        model.contextInvalidated(); model.leave(); eq(model.state, .publishing)
        let receipt = try await CSVFilePublisher().publish(Data("word\n".utf8), to: url)
        await gate.finish(1, receipt); await eventually { model.state == .succeeded }
        eq(await gate.calls, 1); eq(try Data(contentsOf: url), Data("word\n".utf8))
        try await store.close()
    }
}
