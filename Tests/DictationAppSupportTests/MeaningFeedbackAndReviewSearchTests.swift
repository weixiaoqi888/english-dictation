import XCTest
import SwiftUI
import AppKit
import Combine
import os
import DictationDomain
import DictationImport
@testable import DictationPersistence
@testable import DictationAppSupport

private final class MeaningExecutor: DictionaryWorkExecutor, Sendable {
    private let pending = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    func execute(_ work: @escaping @Sendable () -> Void) { pending.withLock { $0 = work } }
    func finish() { let work = pending.withLock { let work = $0; $0 = nil; return work }; work?() }
}
private final class MeaningProvider: DictionaryDefinitionProvider, Sendable {
    let words = OSAllocatedUnfairLock(initialState: [String]())
    let result: String?
    let fails: Bool
    init(result: String? = "Synthetic system definition", fails: Bool = false) { self.result = result; self.fails = fails }
    func definition(for correctSpelling: String) throws -> String? {
        words.withLock { $0.append(correctSpelling) }
        if fails { throw CoreError.notFound }
        return result
    }
}
@MainActor private final class MeaningTimer: DictionaryClock, DictionaryDeadline {
    var action: (@MainActor @Sendable () -> Void)?
    func cancel() { action = nil }
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> any DictionaryDeadline {
        self.action = action; return self
    }
    func fire() { action?() }
}
private actor MeaningReviewLoader {
    var calls = 0
    let snapshot: BReviewSnapshot
    init(_ snapshot: BReviewSnapshot) { self.snapshot = snapshot }
    func load() -> BReviewSnapshot { calls += 1; return snapshot }
}
extension LearningStore {
    fileprivate func meaningLegacy() throws { try db.execute("UPDATE sessions SET answer_version=1") }
    fileprivate func meaningVersion() throws -> Int64 { try db.scalar("SELECT answer_version FROM sessions LIMIT 1") }
    // Only new synthetic fixtures, before the read-only baseline; not a product write path.
    fileprivate func meaningBlankFixture(_ value: String) throws {
        try db.execute("UPDATE word_content SET meaning=?", [.text(value)])
    }
    fileprivate func meaningRollback(_ s: SessionSnapshot) throws {
        _ = try submit(sessionID: s.id, position: s.currentPosition, submissionID: UUID().uuidString,
                       rawInput: "wrong", fault: .beforeCommit)
    }
}
extension BReviewProjector {
    fileprivate func meaningMeasured(_ rows: [BReviewWord], query: String, sort: BReviewSort) -> ([BReviewWord], Bool) {
        (project(rows, query: query, sort: sort), Thread.isMainThread)
    }
}

@MainActor final class MeaningFeedbackAndReviewSearchTests: XCTestCase {
    private struct Fixture {
        let url: URL
        let store: LearningStore
        let service: StartupService
        let model: PracticeModel
        let executor: MeaningExecutor
        let provider: MeaningProvider
        let timer: MeaningTimer
    }
    private func eq<T: Equatable>(_ a: T, _ b: T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a, b, file: file, line: line)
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
        let url = folder.appendingPathComponent("learning.sqlite")
        return (url, try LearningStore(databaseURL: url))
    }
    private func fixture(_ entries: [(String, String?)], version: Int = 2, feedback: Bool = false,
                         provider: MeaningProvider = MeaningProvider()) async throws -> Fixture {
        let (url, store) = try fresh()
        func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let csv = "word,meaning_zh\n" + entries.map { quoted($0.0) + "," + quoted($0.1 ?? "") }.joined(separator: "\n") + "\n"
        let file = try await ImportValidator.prepare(Data(csv.utf8), checker: UnavailableSpellingChecker())
        let bound = try await store.bindImportPreview(file), ids = Set(file.rows.map(\.recordNumber))
        let imported = try await store.confirmImport(bound.review(requestID: UUID().uuidString, selected: ids, acknowledged: ids))
        eq(imported.insertedCount, entries.count)
        let session = try await store.startOrResume()
        if version == 1 { try await store.meaningLegacy() }
        if feedback { _ = try await store.submit(sessionID: session.id, position: 0, submissionID: UUID().uuidString, rawInput: "wrong") }
        let service = StartupService(databaseURL: url); _ = await service.inspect()
        let executor = MeaningExecutor(), timer = MeaningTimer()
        let controller = DictionaryLookupController(slot: DictionaryQuerySlot(provider: provider, executor: executor), clock: timer)
        return Fixture(url: url, store: store, service: service, model: PracticeModel(service: service, dictionary: controller),
                       executor: executor, provider: provider, timer: timer)
    }
    private func close(_ f: Fixture) async throws { f.model.leave(); f.executor.finish(); await drain(); try await f.service.close(); try await f.store.close() }
    private func drain() async { for _ in 0..<30 { await Task.yield() } }
    private func eventually(_ predicate: @escaping @MainActor () -> Bool) async {
        for _ in 0..<3000 { if predicate() { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("State did not settle")
    }
    private func write(_ name: String, _ value: Any) throws {
        let folder = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B36C4_EVIDENCE"]))
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
            .write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
    }
    // Traverse the selected real ViewBuilder value, never model objects or closure captures.
    private func nodes(_ value: Any, depth: Int = 0) -> [Any] {
        guard depth < 60 else { return [] }
        if value is Text || value is DictionaryFeedbackView { return [value] }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle != .class, !(value is String) else { return [] }
        return mirror.children.flatMap { nodes($0.value, depth: depth + 1) }
    }
    private func texts(_ model: PracticeModel) -> [String] {
        nodes(PracticeView(model: model, leave: {}).body).compactMap { $0 as? Text }.map { String(reflecting: $0) }
    }
    private func assertBlind(_ model: PracticeModel, word: String, meaning: String) {
        XCTAssertNil(model.feedbackMeaning)
        let selected = nodes(PracticeView(model: model, leave: {}).body)
        XCTAssertFalse(selected.contains { $0 is DictionaryFeedbackView })
        let rendered = selected.compactMap { $0 as? Text }.map { String(reflecting: $0) }.joined()
        XCTAssertTrue(rendered.contains("第 "))
        for secret in [word, meaning, "词库释义", "系统词典"] { XCTAssertFalse(rendered.contains(secret), secret) }
        XCTAssertFalse((model.error ?? "").contains(word)); XCTAssertFalse((model.error ?? "").contains(meaning))
    }

    func testActualCSVCorrectAndWrongWordPhraseExpressionKeepOriginalMeaning() async throws {
        let entries = [("Apple", "苹果；原始标点。"), ("Net  Worth", "净值\n第二行：不改写。"),
                       ("It's a piece of cake", "小菜一碟；**不是粗体** <b>不是HTML</b> [文本](example) ")]
        for correct in [true, false] {
            let f = try await fixture(entries.map { ($0.0, Optional($0.1)) }); await f.model.start()
            while let q = f.model.session?.currentQuestion {
                let original = try XCTUnwrap(entries.first { $0.0 == q.spelling }?.1)
                assertBlind(f.model, word: q.spelling, meaning: original)
                f.model.input = correct ? q.spelling : "wrong"; await f.model.submit()
                eq(f.model.session?.feedback?.correct, correct); eq(f.model.feedbackMeaning, original)
                XCTAssertTrue(texts(f.model).contains { $0.contains("词库释义") })
                let selected = nodes(PracticeView(model: f.model, leave: {}).body)
                let index = try XCTUnwrap(selected.firstIndex { ($0 as? Text).map { String(reflecting: $0).contains("词库释义") } ?? false })
                let dictionaryIndex = try XCTUnwrap(selected.firstIndex { $0 is DictionaryFeedbackView })
                XCTAssertLessThan(index, dictionaryIndex)
                XCTAssertTrue(selected.compactMap { $0 as? Text }.contains { String(reflecting: $0) == String(reflecting: Text(verbatim: original)) })
                let dictionary = try XCTUnwrap(selected[dictionaryIndex] as? DictionaryFeedbackView)
                XCTAssertTrue(nodes(dictionary.body).compactMap { $0 as? Text }.contains { String(reflecting: $0).contains("系统词典") })
                f.executor.finish(); await eventually { f.model.dictionary.state == .available }
                eq(f.model.feedbackMeaning, original)
                await f.model.next(); XCTAssertNil(f.model.feedbackMeaning)
            }
            eq(f.provider.words.withLock { $0.count }, entries.count)
            try await close(f)
        }
    }
    func testMissingEmptyWhitespaceAndLegacyNoContentOmitRegion() async throws {
        for meaning in [nil, "", " \t\n　"] as [String?] {
            let f = try await fixture([("Apple", meaning)]); await f.model.start()
            XCTAssertNil(f.model.session?.currentQuestion?.contentID)
            f.model.input = "Apple"; await f.model.submit()
            XCTAssertNil(f.model.feedbackMeaning); XCTAssertFalse(texts(f.model).contains { $0.contains("词库释义") })
            eq(f.model.session?.feedback?.correct, true); try await close(f)
        }
        // Defensive display guard for an already-present empty field; normal import omits it.
        for blank in ["", " \t\n　"] {
            let f = try await fixture([("Apple", "占位")])
            try await f.store.meaningBlankFixture(blank)
            await f.model.start(); f.model.input = "Apple"; await f.model.submit()
            eq(f.model.content?.meaning?.text, blank); XCTAssertNil(f.model.feedbackMeaning)
            XCTAssertFalse(texts(f.model).contains { $0.contains("词库释义") }); try await close(f)
        }
    }
    func testDictionaryFailureNoResultTimeoutBusyAndLateDeliveryKeepMeaning() async throws {
        for kind in ["failure", "none", "timeout", "busy"] {
            let f = try await fixture([("Apple", "独立的词库释义")], provider: MeaningProvider(result: kind == "none" ? nil : "system", fails: kind == "failure"))
            await f.model.start(); f.model.input = "wrong"; await f.model.submit()
            if kind == "timeout" { f.timer.fire(); eq(f.model.dictionary.state, .timedOut) }
            else if kind == "busy" { f.model.refreshDictionary(); eq(f.model.dictionary.state, .busy) }
            else { f.executor.finish(); await eventually { f.model.dictionary.state != .loading } }
            if kind == "failure" { eq(f.model.dictionary.state, .failed) }
            if kind == "none" { eq(f.model.dictionary.state, .noResult) }
            eq(f.model.feedbackMeaning, "独立的词库释义")
            f.executor.finish(); await drain(); eq(f.model.feedbackMeaning, "独立的词库释义")
            eq(f.provider.words.withLock { $0 }, ["Apple"]); try await close(f)
        }
    }
    func testV1V2RestoreFrozenRevisionAndAllBusinessTablesRemainReadOnly() async throws {
        var records: [[String: Any]] = []
        for version in [1, 2] { for feedback in [false, true] {
            let f = try await fixture([("Apple", "冻结旧释义")], version: version, feedback: feedback)
            let session = try await f.store.activeSession(), q = try XCTUnwrap(session?.currentQuestion)
            let frozen = try await f.store.content(id: XCTUnwrap(q.contentID))
            let source = SourceRecord(kind: "synthetic", name: "new revision"); try await f.store.saveSource(source)
            let latest = try await f.store.appendContent(wordID: q.wordID, meaning: ContentField("新版本不能取代冻结释义", sourceID: source.id))
            XCTAssertNotEqual(latest.id, frozen.id)
            let identity = try await f.store.libraryIdentity(), before = try RestoreCoordinator.logicalDigest(f.url)
            await f.model.start(); eq(f.model.session, session); eq(f.model.content, frozen)
            if feedback { eq(f.model.feedbackMeaning, "冻结旧释义"); f.executor.finish(); await drain(); await f.model.submit() }
            else { assertBlind(f.model, word: "Apple", meaning: "冻结旧释义") }
            let review = BReviewModel(service: f.service); await review.enter(); await eventually { review.state != .loading }
            for query in [" APPLE ", ".*", ""] { review.query = query; await drain() }
            review.leave(); f.model.leave(); XCTAssertNil(f.model.feedbackMeaning)
            await f.model.start(); eq(f.model.content, frozen); eq(f.model.session, session)
            let after = try RestoreCoordinator.logicalDigest(f.url)
            eq(after, before); eq(try await f.store.libraryIdentity(), identity); eq(try await f.store.meaningVersion(), Int64(version))
            eq(try await f.store.content(id: frozen.id), frozen)
            records.append(["version": version, "phase": feedback ? "feedback" : "answering", "database": f.url.path,
                            "before": before, "after": after, "frozenContentID": frozen.id, "revision": frozen.revision,
                            "latestContentID": latest.id, "dataRevision": identity.dataRevision])
            try await close(f)
        } }
        try write("meaning-database-protection.json", records)
    }
    func testSubmissionFailureRollbackAndDuplicateCommitDoNotLeakOrScoreTwice() async throws {
        let f = try await fixture([("Apple", "秘密释义")]); await f.model.start()
        let before = try RestoreCoordinator.logicalDigest(f.url), session = try XCTUnwrap(f.model.session)
        do { try await f.store.meaningRollback(session); XCTFail("Expected rollback") } catch { }
        eq(try RestoreCoordinator.logicalDigest(f.url), before)
        f.model.leave(); await f.model.start(); assertBlind(f.model, word: "Apple", meaning: "秘密释义")
        f.model.input = " \n "; await f.model.submit(); XCTAssertNotNil(f.model.error)
        assertBlind(f.model, word: "Apple", meaning: "秘密释义"); eq(try RestoreCoordinator.logicalDigest(f.url), before)
        f.model.input = "wrong"
        async let first: Void = f.model.submit(); async let second: Void = f.model.submit(); _ = await (first, second)
        eq(try await f.store.answerCount(), 1); eq(f.model.feedbackMeaning, "秘密释义")
        let committed = try RestoreCoordinator.logicalDigest(f.url)
        for _ in 0..<5 { await f.model.submit(); _ = texts(f.model) }
        f.executor.finish(); await drain()
        eq(try RestoreCoordinator.logicalDigest(f.url), committed); eq(try await f.store.answerCount(), 1)
        try write("meaning-post-submit-protection.json", ["database": f.url.path, "afterCommit": committed,
                   "afterDisplayDictionaryDuplicateSubmit": try RestoreCoordinator.logicalDigest(f.url), "answerEvents": 1])
        try await close(f)
    }
    func testRapidNextLeaveReentryAndLateDictionaryNeverRetainPriorMeaning() async throws {
        let entries = [("Apple", Optional("苹果旧题")), ("Net Worth", Optional("净值新题"))]
        let f = try await fixture(entries); await f.model.start(); f.model.input = "wrong"; await f.model.submit()
        let first = try XCTUnwrap(f.model.feedbackMeaning)
        f.timer.fire()
        async let a: Void = f.model.next(); async let b: Void = f.model.next(); _ = await (a, b)
        eq(f.model.session?.currentPosition, 1); XCTAssertNil(f.model.feedbackMeaning)
        f.executor.finish(); await drain(); XCTAssertNil(f.model.feedbackMeaning)
        f.model.input = "wrong"; await f.model.submit()
        XCTAssertNotEqual(f.model.feedbackMeaning, first)
        let saved = f.model.feedbackMeaning
        f.model.leave(); XCTAssertNil(f.model.feedbackMeaning); f.executor.finish(); await drain()
        await f.model.start(); eq(f.model.feedbackMeaning, saved); eq(try await f.store.answerCount(), 2)
        await f.model.next(); XCTAssertNil(f.model.feedbackMeaning); eq(f.model.session?.phase, .completed)
        try await close(f)
    }
    func testLeaveAtSnapshotDeliveryRejectsPendingContentAndReentryRestores() async throws {
        let f = try await fixture([("Apple", "迟到内容")], feedback: true)
        let observation = f.model.$session.dropFirst().sink { _ in f.model.leave() }
        await f.model.start(); observation.cancel()
        XCTAssertFalse(f.model.isActive); XCTAssertNil(f.model.content); XCTAssertNil(f.model.feedbackMeaning)
        await f.model.start(); eq(f.model.feedbackMeaning, "迟到内容"); eq(try await f.store.answerCount(), 1)
        f.model.invalidateLearningContext(); XCTAssertNil(f.model.content); XCTAssertNil(f.model.feedbackMeaning)
        try await close(f)
    }
    func testActualAnsweringBranchAndErrorHaveNoFeedbackOrHiddenAnswer() async throws {
        for version in [1, 2] {
            let f = try await fixture([("Apple", "不可提前泄露的释义")], version: version)
            await f.model.start(); assertBlind(f.model, word: "Apple", meaning: "不可提前泄露的释义")
            let source = try String(contentsOfFile: #filePath.replacingOccurrences(of: "Tests/DictationAppSupportTests/MeaningFeedbackAndReviewSearchTests.swift", with: "Sources/DictationAppSupport/PracticeView.swift"), encoding: .utf8)
            let answering = try XCTUnwrap(source.components(separatedBy: "if session.phase == .answering {").last?.components(separatedBy: "} else if let feedback").first)
            for forbidden in ["question.spelling", "model.content", "feedbackMeaning", "DictionaryFeedbackView", "opacity", ".hidden", "accessibilityLabel", "accessibilityValue", ".help("] { XCTAssertFalse(answering.contains(forbidden)) }
            f.model.input = ""; await f.model.submit(); assertBlind(f.model, word: "Apple", meaning: "不可提前泄露的释义")
            eq(f.provider.words.withLock { $0.count }, 0); try await close(f)
        }
    }
    func testLongPlainTextHostingWindowMatrixAndSingleScroll() async throws {
        let meaning = "首行：**原样** <b>文本</b>\n" + String(repeating: "较长中文释义，保留标点；逐行展示。\n", count: 80) + "末行完整。"
        let f = try await fixture([("Net  Worth", meaning)]); await f.model.start(); f.model.input = "wrong"; await f.model.submit()
        eq(f.model.feedbackMeaning, meaning)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 600), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: PracticePageScroll { PracticeView(model: f.model, leave: {}) })
        window.contentView = host; window.orderFront(nil)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        var measurements: [[String: Any]] = []
        for size in [NSSize(width: 680, height: 600), NSSize(width: 800, height: 700), NSSize(width: 1024, height: 768)] {
            window.setContentSize(size); try await Task.sleep(for: .milliseconds(80)); host.layoutSubtreeIfNeeded()
            let scrolls = descendants(host).compactMap { $0 as? NSScrollView }; eq(scrolls.count, 1)
            let scroll = try XCTUnwrap(scrolls.first), document = try XCTUnwrap(scroll.documentView)
            XCTAssertGreaterThan(document.frame.height, size.height)
            document.scroll(NSPoint(x: 0, y: document.frame.maxY)); host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)
            eq(f.model.feedbackMeaning, meaning); XCTAssertTrue(f.model.isActive)
            measurements.append(["width": size.width, "height": size.height, "documentHeight": document.frame.height, "scrolls": scrolls.count])
        }
        let literal = texts(f.model).filter { $0.contains("末行完整") }
        eq(literal.count, 1); XCTAssertTrue(literal[0].contains("verbatim"))
        await f.model.next(); XCTAssertNil(f.model.feedbackMeaning); eq(f.model.session?.phase, .completed)
        window.close(); try write("meaning-hosting.json", measurements); try await close(f)
    }

    private func row(_ id: String, _ word: String, _ wrong: Int64 = 1, _ streak: Int = 0, key: String? = nil) -> BReviewWord {
        BReviewWord(wordID: id, spelling: word, key: key ?? WordIdentity.identityKey(word), wrongCount: wrong, streak: streak)
    }
    private func snapshot(_ rows: [BReviewWord]) -> BReviewSnapshot {
        BReviewSnapshot(statistics: LibraryStatistics(a: 0, b: rows.count, c: 0, total: rows.count), rows: rows)
    }
    func testBSearchFrozenRulesLiteralPunctuationAndOriginalSpelling() async {
        let rows = [row("a", "Net   Worth"), row("b", "It's a piece of cake"), row("c", "state-of-the-art"), row("d", "Apple")]
        let projector = BReviewProjector()
        for (query, ids) in [("  NET    worth\n", ["a"]), ("T  wo", ["a"]), ("IT'S A", ["b"]), ("its a", []),
                             ("-of-", ["c"]), ("state of", []), (".*", []), ("*", []), ("%", []), ("_", []),
                             ("[A-Z]", []), ("苹果", []), ("net\tworth", []), ("net worth", []), ("APP", ["d"]),
                             ("", ["d", "b", "a", "c"]), (" \n\t", ["d", "b", "a", "c"])] {
            let result = await projector.project(rows, query: query, sort: .alphabet)
            eq(result.map(\.wordID), ids, file: #filePath, line: #line)
            for value in result { eq(value, rows.first { $0.wordID == value.wordID }) }
        }
        // Search spelling, not stored sorting key; unrestricted queries remain literal.
        let synthetic = [row("x", "a.*b", key: "different")]
        eq(await projector.project(synthetic, query: ".*", sort: .alphabet), synthetic)
        eq(await projector.project(synthetic, query: "different", sort: .alphabet), [])
        eq(await projector.project([row("u", "Ä")], query: "ä", sort: .alphabet), [])
    }
    func testBSearchStableSortCountsClearAndEmptyStatesWithoutReload() async {
        let rows = [row("z", "Net  Worth", 2, 1), row("a", "Net Worth", 2), row("b", "Apple", 4), row("c", "Cake", 1)]
        let loader = MeaningReviewLoader(snapshot(rows)), model = BReviewModel(load: { await loader.load() })
        await model.enter(); await eventually { model.state == .loaded }
        eq(model.rows.map(\.wordID), ["b", "a", "z", "c"])
        model.query = " NET   WORTH "; await eventually { model.rows.count == 2 }
        eq(model.rows.map(\.wordID), ["a", "z"]); eq(model.rows.last?.streak, 1); eq(model.snapshot?.statistics.b, 4)
        model.sort = .alphabet; model.query = ""; await eventually { model.rows.count == 4 }
        eq(model.rows.map(\.wordID), ["b", "c", "a", "z"])
        model.query = "not found"; await eventually { model.state == .noSearchResults }; eq(model.snapshot?.statistics.b, 4)
        model.query = ""; await eventually { model.rows.count == 4 }; eq(await loader.calls, 1)
        model.leave(); await drain(); XCTAssertTrue(model.rows.isEmpty)
        let emptySnapshot = snapshot([]), empty = BReviewModel(load: { emptySnapshot }); await empty.enter(); await eventually { empty.state == .empty }
        empty.query = "anything"; await drain(); eq(empty.state, .empty); empty.leave()
    }
    func testV1CorrectAndWrongFeedbackAndClosedServiceSubmissionFailure() async throws {
        for correct in [true, false] {
            let f = try await fixture([("Apple", "原始苹果释义")], version: 1)
            await f.model.start(); f.model.input = correct ? "APPLE" : "wrong"; await f.model.submit()
            eq(f.model.session?.feedback?.correct, correct); eq(f.model.feedbackMeaning, "原始苹果释义")
            eq(try await f.store.meaningVersion(), 1); try await close(f)
        }
        let f = try await fixture([("Apple", "禁止泄露")]); await f.model.start()
        let before = try RestoreCoordinator.logicalDigest(f.url)
        try await f.service.close(); f.model.input = "wrong"; await f.model.submit()
        XCTAssertNotNil(f.model.error); assertBlind(f.model, word: "Apple", meaning: "禁止泄露")
        eq(try RestoreCoordinator.logicalDigest(f.url), before)
        f.model.leave(); try await f.store.close()
    }
    func testRealBSearchDoesNotReloadOrWriteAndPreservesMembersAndCounts() async throws {
        let f = try await fixture([("Net   Worth", "净值"), ("It's a piece of cake", "小菜一碟"), ("Apple", "苹果")])
        await f.model.start()
        while let q = f.model.session?.currentQuestion {
            f.model.input = q.spelling == "Apple" ? q.spelling : "wrong"
            await f.model.submit(); f.executor.finish(); await drain(); await f.model.next()
        }
        let before = try RestoreCoordinator.logicalDigest(f.url), identity = try await f.store.libraryIdentity()
        let calls = OSAllocatedUnfairLock(initialState: 0), store = f.store
        let model = BReviewModel(load: { calls.withLock { $0 += 1 }; return try await store.fetchBReviewSnapshot() })
        await model.enter(); await eventually { model.state == .loaded }
        eq(model.snapshot?.statistics.b, 2); eq(model.rows.count, 2)
        XCTAssertTrue(model.rows.allSatisfy { $0.wrongCount == 1 && $0.streak == 0 })
        let members = model.rows
        for (query, expected) in [("NET     WORTH", "Net   Worth"), ("PIECE  OF", "It's a piece of cake")] {
            model.query = query; await eventually { model.rows.count == 1 && model.rows.first?.spelling == expected }
            eq(model.snapshot?.statistics.b, 2)
        }
        model.query = "净值"; await eventually { model.state == .noSearchResults }
        model.query = ""; await eventually { model.rows == members }; eq(calls.withLock { $0 }, 1)
        model.leave(); await drain(); eq(try RestoreCoordinator.logicalDigest(f.url), before)
        eq(try await f.store.libraryIdentity(), identity)
        try write("review-database-protection.json", ["database": f.url.path, "before": before,
            "after": try RestoreCoordinator.logicalDigest(f.url), "snapshotLoads": calls.withLock { $0 }, "members": 2])
        try await close(f)
    }
    func testBSearchPerformanceRapidLatestWinsAndLeaveInvalidation() async throws {
        let projector = BReviewProjector(); var records: [[String: Any]] = []
        for count in [1000, 10000] {
            let rows = (0..<count).map { row(String(format: "%05d", $0), "Sample   " + String($0), Int64($0 % 17 + 1), $0 % 2) }
            for query in ["", " SAMPLE    1 ", "missing.*"] { for sort in [BReviewSort.mistakes, .alphabet] {
                var original: [BReviewWord]?
                for iteration in 0..<4 {
                    let start = ContinuousClock.now
                    let (result, mainThread) = await projector.meaningMeasured(rows, query: query, sort: sort)
                    let elapsed = start.duration(to: .now).components
                    let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
                    XCTAssertFalse(mainThread); if let original { eq(result, original) } else { original = result }
                    eq(result.count, query.isEmpty ? count : query == "missing.*" ? 0 : count == 1000 ? 111 : 1111)
                    records.append(["count": count, "query": query, "sort": sort.rawValue, "iteration": iteration,
                                    "milliseconds": ms, "matches": result.count, "mainThread": mainThread, "stable": true])
                }
            } }
            let loader = MeaningReviewLoader(snapshot(rows)), model = BReviewModel(load: { await loader.load() })
            await model.enter(); await eventually { model.rows.count == count }
            var heartbeatGaps: [Double] = []
            let heartbeat = Task { @MainActor in
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1))
                    let now = ContinuousClock.now, delta = last.duration(to: now).components
                    heartbeatGaps.append(Double(delta.seconds)*1000 + Double(delta.attoseconds)/1e15); last = now
                }
            }
            let start = ContinuousClock.now
            for index in 0..<80 { model.query = " Sample    \(index) " }
            let expected = await projector.project(rows, query: "Sample 79", sort: .mistakes)
            await eventually { model.rows == expected }; eq(await loader.calls, 1)
            heartbeat.cancel(); await heartbeat.value
            let elapsed = start.duration(to: .now).components
            records.append(["count": count, "rapidRequests": 80, "milliseconds": Double(elapsed.seconds)*1000 + Double(elapsed.attoseconds)/1e15,
                            "matches": model.rows.count, "databaseLoads": await loader.calls, "latestWins": true,
                            "mainActorHeartbeatSamples": heartbeatGaps.count, "maxMainActorHeartbeatGapMilliseconds": heartbeatGaps.max() ?? 0])
            model.query = ""; model.leave(); await drain(); XCTAssertTrue(model.rows.isEmpty); XCTAssertNil(model.snapshot)
            await model.enter(); await eventually { model.rows.count == count }; eq(await loader.calls, 2)
            model.leave()
        }
        try write("review-search-performance.json", records)
    }
}
