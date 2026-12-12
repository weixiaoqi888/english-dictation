import XCTest
import SwiftUI
import Darwin
import DictationDomain
import DictationImport
@testable import DictationPersistence
@testable import DictationAppSupport

private actor ControlledCSVRead {
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    func read(_ url: URL) async throws -> Data { try await withCheckedThrowingContinuation { pending[url.lastPathComponent] = $0 } }
    func waiting(_ name: String) -> Bool { pending[name] != nil }
    func finish(_ name: String, _ text: String) { pending.removeValue(forKey: name)?.resume(returning: Data(text.utf8)) }
}

private actor ControlledCSVPrepare {
    var calls = 0
    private var pending: [Int: CheckedContinuation<ImportPreview, Error>] = [:]
    func prepare(_ data: Data) async throws -> ImportPreview {
        calls += 1
        let id = calls
        return try await withCheckedThrowingContinuation { pending[id] = $0 }
    }
    func finish(_ id: Int, _ value: ImportPreview?) {
        if let value { pending.removeValue(forKey: id)?.resume(returning: value) }
        else { pending.removeValue(forKey: id)?.resume(throwing: CoreError.notFound) }
    }
}

private actor ImportUIBackend {
    let store: LearningStore
    var commits: [DatabaseImportRequest] = []
    var receipts: [String] = []
    var loseResponse = false
    var receiptUnavailable = false
    var refreshUnavailable = false
    var rollback = false
    var hold = false
    var waiter: CheckedContinuation<Void, Never>?
    init(_ store: LearningStore) { self.store = store }
    func configure(lost: Bool = false, receiptFailure: Bool = false, refreshFailure: Bool = false, rollback: Bool = false, hold: Bool = false) {
        loseResponse = lost; receiptUnavailable = receiptFailure; refreshUnavailable = refreshFailure; self.rollback = rollback; self.hold = hold
    }
    func commit(_ request: DatabaseImportRequest) async throws -> ImportResult {
        commits.append(request)
        if hold { await withCheckedContinuation { waiter = $0 } }
        let result: ImportResult
        if rollback { result = try await store.importUIFault(request) }
        else { result = try await store.confirmImport(request) }
        if loseResponse { throw CoreError.notFound }
        return result
    }
    func receipt(_ request: DatabaseImportRequest) async throws -> ImportResult? {
        receipts.append(request.requestID)
        if receiptUnavailable { throw CoreError.notFound }
        return try await store.importReceipt(requestID: request.requestID, confirmationSHA256: request.confirmationSHA256)
    }
    func refresh() async throws -> LibrarySnapshot {
        if refreshUnavailable { throw CoreError.notFound }
        return try await store.fetchLibrarySnapshot()
    }
    func release() { waiter?.resume(); waiter = nil; hold = false }
}

extension LearningStore {
    fileprivate func importUIFault(_ request: DatabaseImportRequest) throws -> ImportResult {
        try confirmImport(request) { if $0 == .afterContent(0) { throw CoreError.invalidState } }
    }
    fileprivate func importUILegacy() throws { try db.execute("UPDATE sessions SET answer_version=1") }
    fileprivate func importUIChangeActivation() throws { try db.execute("UPDATE library_metadata SET activation_id=lower(hex(randomblob(16)))") }
    fileprivate func importUIRows(_ table: String) throws -> String {
        guard ["words", "word_content", "sources", "sessions", "session_items", "answer_events", "import_batches"].contains(table) else { throw CoreError.invalidState }
        return try db.rows("SELECT * FROM \(table) ORDER BY rowid").map { String(describing: $0.fields.sorted { $0.key < $1.key }) }.joined(separator: "\n")
    }
    fileprivate func importUIContentCount() throws -> Int64 { try db.scalar("SELECT count(*) FROM word_content") }
    fileprivate func importUIBindMeasured(_ file: ImportPreview) throws -> (DatabaseImportPreview, Bool) { (try bindImportPreview(file), Thread.isMainThread) }
    fileprivate func importUICommitMeasured(_ request: DatabaseImportRequest) throws -> (ImportResult, Bool) { (try confirmImport(request), Thread.isMainThread) }
}
extension CSVFileReader {
    fileprivate func measuredRead(_ url: URL) throws -> (Data, Bool) { (try read(url), Thread.isMainThread) }
}
extension ImportPreviewProjector {
    fileprivate func measuredProject(_ bound: DatabaseImportPreview) -> (ImportDisplayPreview, Bool) { (project(bound), Thread.isMainThread) }
    fileprivate func measuredAcknowledge(_ preview: ImportDisplayPreview, selected: Set<Int>) throws -> (DatabaseImportRequest, Bool) { (try acknowledge(preview, selected: selected), Thread.isMainThread) }
}

@MainActor final class CSVImportUITests: XCTestCase {
    private func eq<T: Equatable>(_ a: T, _ b: T, file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual(a, b, file: file, line: line) }
    private func eventually(_ condition: @escaping @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<4000 { if condition() { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("State did not settle", file: file, line: line)
    }
    private func fresh() throws -> (URL, LearningStore) {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        var p = root
        while p.path != "/" {
            guard p.standardizedFileURL.path == p.resolvingSymlinksInPath().path else { throw DatabaseError.invalidLocation }
            p.deleteLastPathComponent()
        }
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, try LearningStore(databaseURL: folder.appendingPathComponent("learning.sqlite")))
    }
    private func file(_ folder: URL, _ text: String, name: String = "input.csv") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url, options: .withoutOverwriting); return url
    }
    private func operations(_ store: LearningStore, backend: ImportUIBackend? = nil, read: (@Sendable (URL) async throws -> Data)? = nil) -> CSVImportOperations {
        let reader = CSVFileReader(), worker = ImportPreviewProjector(), b = backend ?? ImportUIBackend(store)
        return CSVImportOperations(read: read ?? { try await reader.read($0) }, prepare: { try await worker.prepare($0) },
            bind: { try await store.bindImportPreview($0) }, commit: { try await b.commit($0) },
            receipt: { try await b.receipt($0) }, refresh: { try await b.refresh() })
    }
    private func preview(_ model: CSVImportModel, _ url: URL) async {
        model.readSelectedFile(url); await eventually { model.state == .preview || model.state == .failed }
        XCTAssertEqual(model.state, .preview, model.message)
    }
    private func approve(_ model: CSVImportModel) async {
        await model.choose(allUncontested: true); await model.acknowledgeSelection(); XCTAssertTrue(model.canSubmit)
    }
    private func finished(_ model: CSVImportModel) async { await eventually { model.state == .succeeded && !model.isRefreshing } }

    func testCancellationAndOldPickerCompletionDoNotReadOrFail() async throws {
        let (folder, store) = try fresh(), model = CSVImportModel(operations: operations(store))
        let token = model.beginSelecting(); model.selectionCancelled()
        eq(model.state, .idle); XCTAssertTrue(model.message.isEmpty)
        model.receiveSelection([folder.appendingPathComponent("missing.csv")], selectionID: token)
        eq(model.state, .idle); XCTAssertNil(model.preview)
        model.dismiss(); try await store.close()
    }
    func testUTF8BOMCRLFPhrasesAndSourceFileUnchanged() async throws {
        let (folder, store) = try fresh(), text = "\u{feff}word,meaning_zh,source_name\r\nNet  Worth,中文原文,合成来源\r\ndon't,撇号,合成来源\r\nself-control,连字符,合成来源\r\ntake it easy,固定表达,合成来源\r\n"
        let url = try file(folder, text), model = CSVImportModel(operations: operations(store))
        await preview(model, url)
        eq(model.preview?.rows.map(\.spelling), ["Net  Worth", "don't", "self-control", "take it easy"])
        eq(model.preview?.rows.first?.meaning, "中文原文"); eq(model.preview?.rows.first?.line, 2)
        eq(try Data(contentsOf: url), Data(text.utf8)); model.dismiss(); try await store.close()
    }
    func testInvalidEncodingAndHeaderFailuresAreExplicit() async throws {
        let (folder, store) = try fresh(), model = CSVImportModel(operations: operations(store))
        for (name, data, expected) in [("encoding.csv", Data([0xff, 0xfe, 0]), "UTF-8"), ("header.csv", Data("meaning_zh\n测试".utf8), "word表头")] {
            let url = folder.appendingPathComponent(name); try data.write(to: url, options: .withoutOverwriting)
            model.readSelectedFile(url); await eventually { model.state == .failed }
            XCTAssertTrue(model.message.contains(expected)); XCTAssertNil(model.preview)
        }
        model.dismiss(); try await store.close()
    }
    func testMissingUnreadableNonCSVDirectoryAndSymlinkRejected() async throws {
        let (folder, store) = try fresh(), reader = CSVFileReader()
        let valid = try file(folder, "word\nApple"), denied = try file(folder, "word\nApple", name: "denied.csv")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        let link = folder.appendingPathComponent("link.csv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: valid)
        let directory = folder.appendingPathComponent("directory.csv")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for url in [folder.appendingPathComponent("missing.csv"), denied, link, directory, folder.appendingPathComponent("unauthorized.docx")] {
            do { _ = try await reader.read(url); XCTFail("Unreadable/non-regular input accepted") } catch { XCTAssertTrue(error is CSVFileReadError) }
        }
        try await store.close()
    }
    func testActualReadLimitAndGrowthCannotBypassBound() throws {
        let limit = CSVParser.maximumFileBytes
        for count in [limit - 1, limit, limit + 1] {
            var remaining = count, transferred = 0
            do {
                let data = try CSVFileReader.readBounded { size in
                    let n = min(size, remaining); remaining -= n; transferred += n
                    return Data(repeating: 65, count: n)
                }
                eq(data.count, count); XCTAssertLessThanOrEqual(count, limit)
            } catch { eq((error as? CSVFailure)?.code, .fileTooLarge); eq(count, limit + 1) }
            XCTAssertLessThanOrEqual(transferred, limit + 1)
        }
        XCTAssertThrowsError(try CSVFileReader.readBounded { _ in throw CSVFileReadError.unavailable })
    }
    func testRealFileSizeBoundaryAndOverLimitSourcePreserved() async throws {
        let (folder, store) = try fresh(), reader = CSVFileReader()
        for size in [CSVParser.maximumFileBytes, CSVParser.maximumFileBytes + 1] {
            let url = folder.appendingPathComponent("size\(size).csv"), data = Data(repeating: 65, count: size)
            try data.write(to: url, options: .withoutOverwriting)
            do { eq(try await reader.read(url).count, size); eq(size, CSVParser.maximumFileBytes) }
            catch { eq((error as? CSVFailure)?.code, .fileTooLarge); eq(size, CSVParser.maximumFileBytes + 1) }
            eq(try Data(contentsOf: url), data)
        }
        try await store.close()
    }
    func testLateReadCannotReplaceNewFileOrReturnAfterLeave() async throws {
        let (folder, store) = try fresh(), reader = ControlledCSVRead()
        let model = CSVImportModel(operations: operations(store, read: { try await reader.read($0) }))
        model.readSelectedFile(folder.appendingPathComponent("old.csv"))
        while !(await reader.waiting("old.csv")) { await Task.yield() }
        model.readSelectedFile(folder.appendingPathComponent("new.csv"))
        while !(await reader.waiting("new.csv")) { await Task.yield() }
        await reader.finish("new.csv", "word\nZebra"); await eventually { model.state == .preview }
        await reader.finish("old.csv", "word\nApple"); for _ in 0..<20 { await Task.yield() }
        eq(model.preview?.rows.map(\.spelling), ["Zebra"])
        model.readSelectedFile(folder.appendingPathComponent("left.csv"))
        while !(await reader.waiting("left.csv")) { await Task.yield() }
        model.leave(); await reader.finish("left.csv", "word\nApple")
        for _ in 0..<20 { await Task.yield() }
        eq(model.state, .idle); XCTAssertFalse(model.isPresented); try await store.close()
    }
    func testLatePreparationCannotOverwriteLatestPreviewAndConfirmation() async throws {
        let (folder, store) = try fresh(), delayed = ControlledCSVPrepare(), worker = ImportPreviewProjector()
        let old = try file(folder, "word\nApple", name: "old.csv")
        let new = try file(folder, "word\nZebra", name: "new.csv")
        let base = operations(store)
        let ops = CSVImportOperations(read: base.read, prepare: { try await delayed.prepare($0) }, bind: base.bind,
            commit: base.commit, receipt: base.receipt, refresh: base.refresh)
        let model = CSVImportModel(operations: ops)
        model.readSelectedFile(old)
        while await delayed.calls < 1 { await Task.yield() }
        model.readSelectedFile(new)
        while await delayed.calls < 2 { await Task.yield() }
        await delayed.finish(2, try await worker.prepare(Data("word\nZebra".utf8)))
        await eventually { model.state == .preview }; await approve(model)
        let confirmed = model.request?.confirmationSHA256
        await delayed.finish(1, nil)
        for _ in 0..<20 { await Task.yield() }
        eq(model.preview?.rows.map(\.spelling), ["Zebra"]); eq(model.request?.confirmationSHA256, confirmed)
        model.dismiss(); try await store.close()
    }
    func testFileChangeAndStalePickerFailureCannotReuseAcknowledgement() async throws {
        let (folder, store) = try fresh(), model = CSVImportModel(operations: operations(store))
        await preview(model, try file(folder, "word\nApple")); await approve(model)
        let old = model.beginSelecting()
        let current = model.beginSelecting()
        model.receiveSelectionFailure(CSVFileReadError.unavailable, selectionID: old)
        model.receiveSelectionCancellation(selectionID: old)
        eq(model.state, .selecting); XCTAssertNil(model.request)
        let url = try file(folder, "word\nPear", name: "new.csv")
        model.receiveSelection([url], selectionID: current)
        await eventually { model.state == .preview }
        XCTAssertTrue(model.selected.isEmpty); XCTAssertNil(model.request)
        eq(model.preview?.rows.first?.spelling, "Pear")
        model.dismiss(); try await store.close()
    }
    func testPreviewCountsPartitionAndConflictAnnotationsOverlap() async throws {
        let (folder, store) = try fresh(); _ = try await store.addWord("Apple")
        let text = "word,meaning_zh\nApple,旧词不覆盖\nPear,新词\nPEAR,新词\nNet Worth,甲\nNet  Worth,乙\n123,无效\n,\n"
        let url = try file(folder, text), model = CSVImportModel(operations: operations(store))
        await preview(model, url); let p = try XCTUnwrap(model.preview)
        eq(p.rows.count, 7); eq(p.existing, 1); eq(p.fileDuplicates, 1); eq(p.selectable, 3); eq(p.conflicts, 2)
        eq(p.bound.counts.invalid, 1); eq(p.bound.counts.ignored, 1)
        eq(p.existing + p.fileDuplicates + p.selectable + p.bound.counts.invalid + p.bound.counts.ignored, p.rows.count)
        model.dismiss(); try await store.close()
    }
    func testDefaultUnconfirmedBulkAcknowledgementBindsSelection() async throws {
        let (folder, store) = try fresh(), model = CSVImportModel(operations: operations(store))
        await preview(model, try file(folder, "word\nNet  Worth\ndon't"))
        XCTAssertTrue(model.selected.isEmpty); XCTAssertNil(model.request); XCTAssertFalse(model.canSubmit)
        await model.choose(allUncontested: true); eq(model.pendingConfirmationCount, 2); XCTAssertNil(model.request)
        await model.acknowledgeSelection(); let request = try XCTUnwrap(model.request)
        eq(request.selection.selectedRecords, [2, 3]); eq(request.selection.acknowledgedRecords, [2, 3])
        eq(request.selection.candidates.map(\.spelling), ["Net  Worth", "don't"])
        await model.choose(record: 2); XCTAssertNil(model.request); eq(model.pendingConfirmationCount, 1)
        XCTAssertFalse(model.canSubmit); await model.acknowledgeSelection()
        XCTAssertNotEqual(model.request?.confirmationSHA256, request.confirmationSHA256)
        model.dismiss(); try await store.close()
    }
    func testConflictChoiceIsExplicitAndChangesInvalidateConfirmation() async throws {
        let (folder, store) = try fresh(), model = CSVImportModel(operations: operations(store))
        await preview(model, try file(folder, "word,meaning_zh,source_name\nApple,甲,one\nAPPLE,乙,two\nPear,梨,one"))
        await model.choose(allUncontested: true); eq(model.selected, [4])
        await model.choose(record: 2); eq(model.selected, [2, 4]); await model.acknowledgeSelection()
        XCTAssertNotNil(model.request)
        await model.choose(record: 3); eq(model.selected, [3, 4]); XCTAssertNil(model.request)
        await model.acknowledgeSelection(); eq(model.request?.selection.candidates.first?.values[.meaning], "乙")
        eq(model.request?.selection.candidates.first?.values[.sourceName], "two")
        model.dismiss(); try await store.close()
    }
    func testUnselectableAndNoValidRecordsCannotSubmit() async throws {
        let (folder, store) = try fresh(); _ = try await store.addWord("Apple")
        let model = CSVImportModel(operations: operations(store))
        await preview(model, try file(folder, "word\nApple\nAPPLE\n123\n\n"))
        for id in [2, 3, 4, 5, 999] { await model.choose(record: id) }
        await model.choose(allUncontested: true); await model.acknowledgeSelection(); model.submit()
        XCTAssertTrue(model.selected.isEmpty); XCTAssertNil(model.request); eq(model.state, .preview)
        model.dismiss(); try await store.close()
    }
    func testPreviewSelectionCancellationNoBusinessWrites() async throws {
        let (folder, store) = try fresh(), url = folder.appendingPathComponent("learning.sqlite")
        _ = try await store.addWord("Apple"); let before = try RestoreCoordinator.logicalDigest(url)
        let model = CSVImportModel(operations: operations(store))
        await preview(model, try file(folder, "word,meaning_zh\nPear,梨\nApple,不覆盖"))
        await approve(model); await model.choose(); model.dismiss()
        eq(try RestoreCoordinator.logicalDigest(url), before); try await store.close()
    }
    func testNormalImportReceiptAndOptionalFieldsNoEmptyContent() async throws {
        let (folder, store) = try fresh(), model = CSVImportModel(operations: operations(store))
        let url = try file(folder, "word,meaning_zh,ipa,sentence_en,sentence_zh,source_name,license_text\nNet  Worth,原中文,IPA,Example,翻译,Source,License\nApple,,,,,,")
        await preview(model, url); await approve(model); let request = try XCTUnwrap(model.request)
        model.submit(); await finished(model)
        eq(model.result?.insertedCount, 2); eq(model.notImportedCount, 0); eq(model.refreshedSnapshot?.statistics.a, 2)
        eq(try await store.importUIContentCount(), 1)
        eq(try await store.importReceipt(requestID: request.requestID, confirmationSHA256: request.confirmationSHA256), model.result)
        let content = try await store.importUIRows("word_content"); XCTAssertTrue(content.contains("原中文")); XCTAssertTrue(content.contains("翻译"))
        let source = try await store.importUIRows("sources"); XCTAssertTrue(source.contains("License"))
        eq(try await store.allWords().map(\.state.group), [.a, .a]); model.dismiss(); try await store.close()
    }
    func testDoubleClickNavigationAndCancellationDoNotDuplicateSubmission() async throws {
        let (folder, store) = try fresh(), backend = ImportUIBackend(store)
        await backend.configure(hold: true)
        let model = CSVImportModel(operations: operations(store, backend: backend))
        await preview(model, try file(folder, "word\nApple")); await approve(model)
        let requestID = model.request?.requestID
        model.submit(); model.submit(); model.beginSelecting(); model.dismiss(); model.leave()
        eq(model.state, .confirming); XCTAssertTrue(model.navigationLocked); eq(model.request?.requestID, requestID)
        while await backend.commits.isEmpty { await Task.yield() }
        await backend.release(); await finished(model)
        eq(await backend.commits.count, 1); eq(try await store.allWords().count, 1)
        model.dismiss(); try await store.close()
    }
    func testStaleRevisionRequiresExplicitRepreviewAndNewConfirmation() async throws {
        let (folder, store) = try fresh(), model = CSVImportModel(operations: operations(store))
        await preview(model, try file(folder, "word\nApple")); await approve(model)
        _ = try await store.addWord("Zebra"); model.submit(); await eventually { model.state == .failed }
        XCTAssertTrue(model.message.contains("预览已失效")); XCTAssertNil(model.request)
        eq(try await store.allWords().count, 1)
        model.reprepare(); await eventually { model.state == .preview }
        XCTAssertTrue(model.selected.isEmpty); XCTAssertNil(model.request)
        await approve(model); model.submit(); await finished(model); eq(model.result?.insertedCount, 1)
        model.dismiss(); try await store.close()
    }
    func testWrongLibraryAndActivationRejectBeforeWrites() async throws {
        for activation in [false, true] {
            let (folder, store) = try fresh(), (_, other) = try fresh(), worker = ImportPreviewProjector(), reader = CSVFileReader()
            let ops = CSVImportOperations(read: { try await reader.read($0) }, prepare: { try await worker.prepare($0) }, bind: { try await store.bindImportPreview($0) },
                commit: { try await (activation ? store : other).confirmImport($0) }, receipt: { _ in nil }, refresh: { try await store.fetchLibrarySnapshot() })
            let model = CSVImportModel(operations: ops)
            await preview(model, try file(folder, "word\nApple")); await approve(model)
            if activation { try await store.importUIChangeActivation() }
            model.submit(); await eventually { model.state == .failed }
            eq(try await store.allWords().count, 0); eq(try await other.allWords().count, 0)
            XCTAssertNil(model.request); model.dismiss(); try await store.close(); try await other.close()
        }
    }
    func testFaultRollbackAndSameRequestRetry() async throws {
        let (folder, store) = try fresh(), backend = ImportUIBackend(store)
        let before = try RestoreCoordinator.logicalDigest(folder.appendingPathComponent("learning.sqlite"))
        await backend.configure(rollback: true)
        let model = CSVImportModel(operations: operations(store, backend: backend))
        await preview(model, try file(folder, "word,meaning_zh\nApple,苹果")); await approve(model)
        let original = try XCTUnwrap(model.request)
        model.submit(); await eventually { model.state == .outcomeUnknown }
        eq(try RestoreCoordinator.logicalDigest(folder.appendingPathComponent("learning.sqlite")), before)
        await backend.configure(); model.resolveOutcome(retrySameRequest: true); await finished(model)
        eq(await backend.commits.map(\.requestID), [original.requestID, original.requestID])
        eq(await backend.commits.map(\.confirmationSHA256), [original.confirmationSHA256, original.confirmationSHA256])
        eq(try await store.allWords().count, 1); model.dismiss(); try await store.close()
    }
    func testSuccessfulCommitLostResponseRecoveredByOriginalReceipt() async throws {
        let (folder, store) = try fresh(), backend = ImportUIBackend(store)
        await backend.configure(lost: true)
        let model = CSVImportModel(operations: operations(store, backend: backend))
        await preview(model, try file(folder, "word\nApple")); await approve(model); let id = model.request?.requestID
        model.submit(); await finished(model)
        eq(model.result?.requestID, id); eq(await backend.commits.count, 1); eq(await backend.receipts, [try XCTUnwrap(id)])
        eq(try await store.allWords().count, 1); model.dismiss(); try await store.close()
    }
    func testUnknownOutcomeRetainsIdentityAndReceiptRetryDoesNotRecommit() async throws {
        let (folder, store) = try fresh(), backend = ImportUIBackend(store)
        await backend.configure(lost: true, receiptFailure: true)
        let model = CSVImportModel(operations: operations(store, backend: backend))
        await preview(model, try file(folder, "word\nApple")); await approve(model)
        let id = model.request?.requestID
        model.submit(); await eventually { model.state == .outcomeUnknown }
        model.dismiss(); model.beginSelecting(); eq(model.request?.requestID, id); XCTAssertNil(model.result)
        await backend.configure(); model.resolveOutcome(retrySameRequest: true); await finished(model)
        eq(await backend.commits.count, 1); eq(model.result?.requestID, id)
        let prior = try XCTUnwrap(model.request); eq(try await store.confirmImport(prior), model.result)
        eq(try await store.allWords().count, 1); model.dismiss(); try await store.close()
    }
    func testSuccessRefreshFailureOnlyRetriesRead() async throws {
        let (folder, store) = try fresh(), backend = ImportUIBackend(store)
        await backend.configure(refreshFailure: true)
        let model = CSVImportModel(operations: operations(store, backend: backend))
        await preview(model, try file(folder, "word\nApple")); await approve(model); model.submit(); await finished(model)
        XCTAssertTrue(model.refreshFailed); eq(model.result?.insertedCount, 1); XCTAssertNil(model.refreshedSnapshot)
        await backend.configure(); await model.refreshLibrary()
        XCTAssertFalse(model.refreshFailed); eq(model.refreshedSnapshot?.statistics.total, 1); eq(await backend.commits.count, 1)
        model.dismiss(); try await store.close()
    }
    func testContextChangeRevokesBatchAcknowledgement() async throws {
        let (folder, store) = try fresh(), model = CSVImportModel(operations: operations(store))
        await preview(model, try file(folder, "word\nApple")); await approve(model)
        model.contextInvalidated(); XCTAssertNil(model.request); XCTAssertTrue(model.selected.isEmpty); eq(model.state, .failed)
        model.reprepare(); await eventually { model.state == .preview }; XCTAssertFalse(model.canSubmit)
        model.dismiss(); try await store.close()
    }
    func testV1V2AnsweringFeedbackAndFrozenHistoryUnchanged() async throws {
        for version in [1, 2] { for feedback in [false, true] {
            let (folder, store) = try fresh()
            let word = try await store.addWord("Apple").word
            let source = SourceRecord(kind: "synthetic", name: "original")
            try await store.saveSource(source)
            let content = try await store.appendContent(wordID: word.id, meaning: ContentField("原释义", sourceID: source.id))
            let session = try await store.startOrResume()
            if version == 1 { try await store.importUILegacy() }
            if feedback { _ = try await store.submit(sessionID: session.id, position: 0, submissionID: UUID().uuidString, rawInput: "wrong") }
            let beforeSession = try await store.activeSession(), beforeWord = try await store.word(id: word.id)
            let beforeHistory = try await store.importUIRows("sessions") + store.importUIRows("session_items") + store.importUIRows("answer_events")
            let model = CSVImportModel(operations: operations(store))
            await preview(model, try file(folder, "word,meaning_zh\nAPPLE,不覆盖\nNet  Worth,新释义")); await approve(model)
            model.submit(); await finished(model)
            eq(try await store.activeSession(), beforeSession); eq(try await store.word(id: word.id), beforeWord)
            eq(try await store.content(id: content.id), content)
            eq(try await store.importUIRows("sessions") + store.importUIRows("session_items") + store.importUIRows("answer_events"), beforeHistory)
            eq(model.result?.insertedCount, 1); eq(model.notImportedCount, 1)
            XCTAssertFalse(try XCTUnwrap(model.refreshedSnapshot).words.filter { $0.key == "net worth" }.isEmpty)
            let browser = LibraryModel(load: { try await store.fetchLibrarySnapshot() }); await browser.enter()
            await eventually { browser.state == .loaded }; eq(browser.rows.count, 2); browser.leave()
            model.dismiss(); try await store.close()
        } }
    }
    func testABCExistingWordsAndContentRemainUnchanged() async throws {
        let (folder, store) = try fresh()
        _ = try await store.addWord("Apple"); _ = try await store.addWord("Pear")
        var s = try await store.startOrResume()
        while let q = s.currentQuestion {
            _ = try await store.submit(sessionID: s.id, position: q.position, submissionID: UUID().uuidString, rawInput: q.spelling == "Apple" ? "wrong" : q.spelling)
            s = try await store.advance(sessionID: s.id, expectedPosition: q.position)
        }
        _ = try await store.addWord("Zebra")
        let old = try await store.allWords(), history = try await store.importUIRows("answer_events")
        eq(Set(old.map(\.state.group)), [.a, .b, .c])
        let model = CSVImportModel(operations: operations(store))
        await preview(model, try file(folder, "word,meaning_zh\nAPPLE,不覆盖\nPEAR,不覆盖\nZEBRA,不覆盖\nNew  Unit,新词"))
        eq(model.preview?.existing, 3); await approve(model); model.submit(); await finished(model)
        for word in old { eq(try await store.word(id: word.id), word) }
        eq(try await store.importUIRows("answer_events"), history); eq(model.result?.insertedCount, 1)
        eq(model.refreshedSnapshot?.statistics, LibraryStatistics(a: 2, b: 1, c: 1, total: 4))
        model.dismiss(); try await store.close()
    }
    func testServiceIntegrationRefreshAndRepreviewAfterSessionLoss() async throws {
        let (folder, seed) = try fresh(); try await seed.close()
        let service = StartupService(databaseURL: folder.appendingPathComponent("learning.sqlite")); _ = await service.inspect()
        let url = try file(folder, "word\nApple"), model = CSVImportModel(service: service)
        await preview(model, url); await approve(model); model.submit(); await finished(model); eq(model.result?.insertedCount, 1)
        model.dismiss()
        let replacement = CSVImportModel(service: service); await preview(replacement, url)
        eq(replacement.preview?.existing, 1); await replacement.choose(allUncontested: true); XCTAssertFalse(replacement.canSubmit)
        replacement.dismiss(); try await service.close()
    }
    func testPreviewHostingLongTextWithoutAudioOrDictionary() async throws {
        let (folder, store) = try fresh(), model = CSVImportModel(operations: operations(store))
        await preview(model, try file(folder, "word,meaning_zh\n" + String(repeating: "Long ", count: 40) + "," + String(repeating: "合成释义", count: 200)))
        for size in [NSSize(width: 680, height: 600), NSSize(width: 1024, height: 768)] {
            let host = NSHostingView(rootView: PracticePageScroll { CSVImportView(model: model, finish: {}) })
            host.frame = NSRect(origin: .zero, size: size); host.layoutSubtreeIfNeeded(); XCTAssertGreaterThan(host.fittingSize.width, 0)
        }
        model.dismiss(); try await store.close()
    }
}

extension CSVImportUITests {
    func testIsolatedImportPerformanceAndNoTruncation() async throws {
        let evidence = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B36C2_EVIDENCE"]))
        func suffix(_ index: Int) -> String {
            var n = index, text = ""
            repeat { text = String(UnicodeScalar(97 + n % 26)!) + text; n /= 26 } while n > 0
            return text
        }
        func ms(_ start: ContinuousClock.Instant) -> Double {
            let d = start.duration(to: .now).components
            return Double(d.seconds)*1000 + Double(d.attoseconds)/1e15
        }
        var results: [[String: Any]] = []
        for (kind, count) in [("unique", 1000), ("unique", 10000), ("duplicates", 10000), ("mixed-conflicts", 1000)] {
            let (folder, store) = try fresh()
            _ = try await store.addWord("Existing Phrase")
            var lines = ["word,meaning_zh,source_name"]
            for index in 0..<count {
                if kind == "duplicates" {
                    lines.append(index % 2 == 0 ? "Existing Phrase,不覆盖,synthetic" : "Repeated  Unit,中文释义,synthetic")
                } else if kind == "mixed-conflicts", index % 4 < 2 {
                    lines.append("Conflict  \(suffix(index / 4)),释义\(index % 2),source\(index % 2)")
                } else { lines.append("Sample  \(suffix(index)),中文释义,synthetic") }
            }
            let csv = lines.joined(separator: "\n"), url = try file(folder, csv)
            let reader = CSVFileReader(), worker = ImportPreviewProjector()
            var usage = rusage(); getrusage(RUSAGE_SELF, &usage); let beforeRSS = usage.ru_maxrss
            var start = ContinuousClock.now
            let (data, readMain) = try await reader.measuredRead(url); let readMS = ms(start); XCTAssertFalse(readMain)
            start = .now; let prepared = try await worker.prepare(data); let prepareMS = ms(start)
            start = .now; let (bound, bindMain) = try await store.importUIBindMeasured(prepared); let bindMS = ms(start); XCTAssertFalse(bindMain)
            start = .now; let (display, projectMain) = await worker.measuredProject(bound); let projectMS = ms(start); XCTAssertFalse(projectMain)
            eq(display.rows.count, count); eq(prepared.rows.count, count)
            start = .now
            var selected = await worker.choose(display, selected: [], record: nil, allUncontested: true)
            for group in prepared.duplicateGroups where group.hasConflict {
                selected = await worker.choose(display, selected: selected, record: group.records.first, allUncontested: false)
            }
            let selectionMS = ms(start)
            start = .now; let (request, ackMain) = try await worker.measuredAcknowledge(display, selected: selected); let acknowledgeMS = ms(start); XCTAssertFalse(ackMain)
            eq(request.selection.acknowledgedRecords.count, selected.count)
            start = .now; let (receipt, commitMain) = try await store.importUICommitMeasured(request); let commitMS = ms(start); XCTAssertFalse(commitMain)
            start = .now; let snapshot = try await store.fetchLibrarySnapshot(); let refreshMS = ms(start)
            eq(receipt.insertedCount, selected.count); eq(snapshot.statistics.total, selected.count + 1)
            eq(snapshot.statistics.a, snapshot.statistics.total)
            eq(try Data(contentsOf: url), Data(csv.utf8))
            getrusage(RUSAGE_SELF, &usage)
            results.append(["kind": kind, "records": count, "bytes": data.count, "fileReadMS": readMS, "prepareMS": prepareMS, "bindMS": bindMS, "projectionMS": projectMS, "selectionMS": selectionMS, "acknowledgeMS": acknowledgeMS, "commitMS": commitMS, "refreshMS": refreshMS, "previewRecords": display.rows.count, "selected": selected.count, "inserted": receipt.insertedCount, "snapshotCount": snapshot.words.count, "existing": display.existing, "fileDuplicates": display.fileDuplicates, "conflictingRecords": display.conflicts, "peakRSSBeforeBytes": beforeRSS, "peakRSSAfterBytes": usage.ru_maxrss, "readOnMainThread": readMain, "bindOnMainThread": bindMain, "projectionOnMainThread": projectMain, "acknowledgeOnMainThread": ackMain, "commitOnMainThread": commitMain])
            try await store.close()
        }
        let output: [String: Any] = ["measurements": results, "os": ProcessInfo.processInfo.operatingSystemVersionString, "processors": ProcessInfo.processInfo.processorCount, "cache": "Fresh synthetic CSV and SQLite per scenario. OS caches not cleared; immediately after fixture write; build cache reused. One full import per scenario, no cold-disk claim.", "prepareBoundary": "Production ImportPreviewProjector.prepare explicitly executes ImportValidator.prepare with UnavailableSpellingChecker in Task.detached; parser and validation timed together, no parser rewrite", "memory": "macOS process peak RSS bytes; includes other tests, not per-operation allocation", "realUIRenderingMeasured": false]
        try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys]).write(to: evidence.appendingPathComponent("csv-import-performance.json"), options: .withoutOverwriting)
    }
}
