import XCTest
import Foundation
import SwiftUI
import AppKit
import Combine
import DictationDomain
@testable import DictationPersistence
@testable import DictationAppSupport

private final class PracticeExecutor: DictionaryWorkExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var work: (@Sendable () -> Void)?
    func execute(_ work: @escaping @Sendable () -> Void) { lock.lock(); self.work = work; lock.unlock() }
    func finish() { lock.lock(); let value = work; work = nil; lock.unlock(); value?() }
}
private final class PracticeProvider: DictionaryDefinitionProvider, @unchecked Sendable {
    var words: [String] = []
    var fails = false
    var response = "SYNTHETIC DICTIONARY ONLY"
    func definition(for correctSpelling: String) throws -> String? {
        words.append(correctSpelling)
        if fails { throw CoreError.notFound }
        return response
    }
}
@MainActor private final class PracticeTimer: DictionaryDeadline, DictionaryClock {
    var action: (@MainActor @Sendable () -> Void)?
    func cancel() { action = nil }
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> any DictionaryDeadline {
        self.action = action; return self
    }
    func fire() { action?() }
}

private struct LayoutMarker: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> NSView {
        let view = NSView(); view.identifier = NSUserInterfaceItemIdentifier(name); return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor final class PracticeFeedbackIntegrationTests: XCTestCase {
    private func fixture(_ words: [String] = ["read", "record"]) async throws -> (URL, StartupService) {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path))
        let acceptance = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: acceptance, withIntermediateDirectories: true)
        try Data().write(to: acceptance.appendingPathComponent(".b3-acceptance-root"))
        let url = try StartupService.resolvedURL(arguments: ["test", "--acceptance-root", acceptance.path])
        XCTAssertTrue(url.path.hasPrefix(root.path + "/"))
        let store = try LearningStore(databaseURL: url)
        for word in words { _ = try await store.addWord(word) }
        try await store.close()
        let service = StartupService(databaseURL: url)
        _ = await service.inspect()
        return (url, service)
    }
    private func host(_ service: StartupService) -> (PracticeModel, PracticeExecutor, PracticeProvider, PracticeTimer) {
        let executor = PracticeExecutor(), provider = PracticeProvider(), timer = PracticeTimer()
        let controller = DictionaryLookupController(slot: DictionaryQuerySlot(provider: provider, executor: executor), clock: timer)
        return (PracticeModel(service: service, dictionary: controller), executor, provider, timer)
    }
    private func drain() async { for _ in 0..<20 { await Task.yield() } }

    func testCommittedCorrectAnswerQueriesCorrectWordAndDuplicateSubmitIsIgnored() async throws {
        let (url, service) = try await fixture()
        let (model, executor, provider, _) = host(service)
        await model.start()
        let word = try XCTUnwrap(model.session?.currentQuestion?.spelling)
        XCTAssertEqual(model.dictionary.state, .loading)
        model.input = "  \(word.uppercased())  "
        async let first: Void = model.submit()
        async let second: Void = model.submit()
        _ = await (first, second)
        XCTAssertEqual(model.session?.feedback?.correct, true)
        executor.finish(); await drain()
        XCTAssertEqual(provider.words, [word])
        XCTAssertEqual(model.dictionary.state, .available)
        await model.submit()
        try await service.close()
        let store = try LearningStore(databaseURL: url, allowCreation: false)
        let count = try await store.answerCount()
        XCTAssertEqual(count, 1)
        try await store.close()
    }
    func testInvalidSubmissionDoesNotDisplayFeedbackOrChangePreAnswerQuery() async throws {
        let (_, service) = try await fixture()
        let (model, executor, provider, _) = host(service)
        await model.start(); model.input = "  "; await model.submit()
        executor.finish(); await drain()
        XCTAssertEqual(model.session?.phase, .answering)
        XCTAssertNil(model.session?.feedback)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(provider.words, [try XCTUnwrap(model.session?.currentQuestion?.spelling)])
        XCTAssertEqual(model.dictionary.state, .available)
        try await service.close()
    }
    func testWrongAnswerQueriesTargetAndFailureAllowsNext() async throws {
        let (_, service) = try await fixture()
        let (model, executor, provider, _) = host(service)
        provider.fails = true
        await model.start(); let word = model.session?.currentQuestion?.spelling
        model.input = "incorrect"; await model.submit()
        XCTAssertEqual(model.session?.feedback?.correct, false)
        XCTAssertEqual(model.session?.feedback?.after.group, .b)
        executor.finish(); await drain()
        XCTAssertEqual(provider.words, [try XCTUnwrap(word)])
        XCTAssertEqual(model.dictionary.state, .failed)
        await model.next()
        XCTAssertEqual(model.session?.phase, .answering)
        XCTAssertEqual(model.session?.currentPosition, 1)
        try await service.close()
    }
    func testTimeoutBusyAndLateCallbackDoNotBlockAdvance() async throws {
        let (_, service) = try await fixture()
        let (model, executor, _, timer) = host(service)
        await model.start(); model.input = "wrong"; await model.submit()
        timer.fire(); XCTAssertEqual(model.dictionary.state, .timedOut)
        await model.next()
        model.input = "wrong"; await model.submit()
        XCTAssertEqual(model.dictionary.state, .busy)
        executor.finish(); await drain()
        XCTAssertEqual(model.dictionary.state, .busy)
        XCTAssertEqual(model.dictionary.text, "")
        await model.next()
        XCTAssertEqual(model.session?.phase, .completed)
        try await service.close()
    }
    func testLeaveDiscardsLateQueryAndReopenRestoresFeedbackWithoutScoring() async throws {
        let (url, service) = try await fixture()
        let (model, executor, _, _) = host(service)
        await model.start(); model.input = "wrong"; await model.submit()
        let saved = model.session
        model.leave(); executor.finish(); await drain()
        XCTAssertEqual(model.dictionary.state, .idle)
        XCTAssertEqual(model.dictionary.text, "")
        try await service.close()
        let reopened = StartupService(databaseURL: url)
        _ = await reopened.inspect()
        let (other, _, _, _) = host(reopened)
        await other.start()
        XCTAssertEqual(other.session, saved)
        XCTAssertEqual(other.session?.answers.count, 1)
        XCTAssertEqual(other.dictionary.state, .loading)
        await other.next()
        XCTAssertEqual(other.session?.currentPosition, 1)
        try await reopened.close()
    }
    func testDictionaryDoesNotChangeDurableSessionOrContent() async throws {
        let (url, service) = try await fixture(["read"])
        let (model, executor, _, _) = host(service)
        await model.start(); model.input = "read"; await model.submit()
        let saved = model.session
        try await service.close()
        let before = try Data(contentsOf: url)
        executor.finish(); await drain()
        XCTAssertEqual(model.dictionary.state, .available)
        model.suspendDictionary(); model.refreshDictionary(); executor.finish(); await drain()
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(model.session, saved)
    }
    func testExistingBStreakRulesAcrossRounds() async throws {
        let (_, service) = try await fixture(["read"])
        let (model, executor, _, _) = host(service)
        for (answer, group, streak) in [("wrong", WordGroup.b, 0), ("read", .b, 1), ("read", .c, 0)] {
            await model.start(); model.input = answer; await model.submit()
            XCTAssertEqual(model.session?.feedback?.after.group, group)
            XCTAssertEqual(model.session?.feedback?.after.streak, streak)
            executor.finish(); await drain(); await model.next()
        }
        try await service.close()
    }
    func testSQLiteWriteFailureDoesNotScoreAndPreservesPreAnswerQuery() async throws {
        let (url, service) = try await fixture(["read"])
        let (model, executor, provider, _) = host(service)
        await model.start()
        let lock = try SQLiteConnection(url)
        try lock.execute("BEGIN IMMEDIATE")
        model.input = "read"; await model.submit()
        XCTAssertEqual(model.session?.phase, .answering)
        XCTAssertNotNil(model.error)
        executor.finish(); await drain()
        XCTAssertEqual(provider.words, [try XCTUnwrap(model.session?.currentQuestion?.spelling)])
        XCTAssertEqual(try lock.scalar("SELECT count(*) FROM answer_events"), 0)
        try lock.execute("ROLLBACK"); try lock.close()
        await model.submit()
        XCTAssertEqual(model.session?.feedback?.correct, true)
        try await service.close()
    }
    func testFrozenContentRevisionSurvivesNewRevisionAndDictionary() async throws {
        let (url, service) = try await fixture(["read"])
        try await service.close()
        let store = try LearningStore(databaseURL: url, allowCreation: false)
        let words = try await store.allWords()
        let word = try XCTUnwrap(words.first)
        let source = SourceRecord(kind: "test", name: "Synthetic fixture")
        try await store.saveSource(source)
        let original = try await store.appendContent(wordID: word.id,
            sentence: ContentField("I read this synthetic sentence.", sourceID: source.id),
            translation: ContentField("测试例句译文", sourceID: source.id))
        _ = try await store.startOrResume()
        _ = try await store.appendContent(wordID: word.id,
            sentence: ContentField("A different synthetic revision.", sourceID: source.id))
        try await store.close()
        _ = await service.inspect()
        let (model, executor, _, _) = host(service)
        await model.start()
        XCTAssertEqual(model.content, original)
        model.input = "read"; await model.submit(); executor.finish(); await drain()
        XCTAssertEqual(model.content, original)
        XCTAssertEqual(model.session?.currentQuestion?.contentID, original.id)
        try await service.close()
    }
    func testLiveDictionaryQueryLeavesEveryBusinessTableUnchanged() async throws {
        let (url, service) = try await fixture(["read"])
        let (model, executor, _, _) = host(service)
        await model.start(); model.input = "wrong"; await model.submit()
        let db = try SQLiteConnection(url, readOnly: true)
        func snapshot() throws -> [String: [String]] {
            try db.readTransaction {
                var result: [String: [String]] = [:]
                for table in try db.rows("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%'") {
                    let name = try table.text("name")
                    guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw DatabaseError.schemaMismatch }
                    result[name] = try db.rows("SELECT * FROM \(name)").map { row in
                        row.fields.keys.sorted().map { "\($0)=\(String(describing: row.fields[$0]!))" }.joined(separator: "|")
                    }.sorted()
                }
                return result
            }
        }
        let before = try snapshot()
        executor.finish(); await drain()
        XCTAssertEqual(model.dictionary.state, .available)
        XCTAssertEqual(try snapshot(), before)
        model.leave()
        XCTAssertEqual(try snapshot(), before)
        try db.close(); try await service.close()
    }
    private func mounted(_ model: PracticeModel) async throws -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PracticeView(model: model, leave: {}))
        window.orderFront(nil)
        for _ in 0..<100 {
            if model.session != nil && !model.busy { return window }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Practice view did not start")
        return window
    }
    func testMountedUnrelatedWindowCloseMustNotInvalidatePractice() async throws {
        let (_, service) = try await fixture(["spare"])
        let (model, _, _, _) = host(service)
        let window = try await mounted(model)
        defer { window.close() }
        let unrelated = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        unrelated.isReleasedWhenClosed = false
        // A real close notification, from a different NSWindow in this process.
        unrelated.close()
        await drain()
        model.input = "spare"
        await model.submit()
        let persisted = try await service.startPractice()
        print("WINDOW_REPRO phase=\(persisted.phase) answers=\(persisted.answers.count) uiError=\(model.error != nil)")
        XCTAssertEqual(persisted.phase, .feedback)
        XCTAssertEqual(persisted.answers.count, 1)
        XCTAssertEqual(model.session?.phase, .feedback)
        try await service.close()
    }
    func testMountedOwnerCloseInvalidatesLateDictionary() async throws {
        let (_, service) = try await fixture(["spare"])
        let (model, executor, _, _) = host(service)
        let window = try await mounted(model)
        model.input = "spare"; await model.submit()
        XCTAssertEqual(model.session?.phase, .feedback)
        window.close(); await drain()
        XCTAssertFalse(model.isActive)
        executor.finish(); await drain()
        XCTAssertEqual(model.dictionary.state, .idle)
        XCTAssertEqual(model.dictionary.text, "")
        try await service.close()
    }
    func testMountedInputFocusChangesDoNotDisappearOrBlockSubmit() async throws {
        let (_, service) = try await fixture(["spare"])
        let (model, _, _, _) = host(service)
        let window = try await mounted(model)
        defer { window.close() }
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { fields($0) }
        }
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let input = try XCTUnwrap(fields(root).first(where: { $0.isEditable }))
        XCTAssertTrue(window.makeFirstResponder(input))
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(window.makeFirstResponder(input))
        await drain()
        XCTAssertTrue(model.isActive)
        model.input = "spare"; await model.submit()
        XCTAssertEqual(model.session?.phase, .feedback)
        XCTAssertEqual(model.session?.answers.count, 1)
        try await service.close()
    }
    func testActualPageRemovalInvalidatesWithoutSubmitting() async throws {
        let (_, service) = try await fixture(["spare"])
        let (model, _, _, _) = host(service)
        let window = try await mounted(model)
        defer { window.close() }
        let hosting = try XCTUnwrap(window.contentView as? NSHostingView<PracticeView>)
        // Remove the actual hosting view from the window, exercising onDisappear.
        window.contentView = NSView()
        _ = hosting
        for _ in 0..<100 {
            if !model.isActive { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isActive)
        model.input = "spare"; await model.submit()
        XCTAssertNotNil(model.error)
        let saved = try await service.startPractice()
        XCTAssertEqual(saved.answers.count, 0)
        try await service.close()
    }
    func testInactiveSubmitHasObservableErrorWithoutScoring() async throws {
        let (_, service) = try await fixture(["spare"])
        let (model, _, _, _) = host(service)
        await model.start(); model.leave()
        model.input = "spare"; await model.submit()
        XCTAssertFalse(model.isActive)
        XCTAssertNotNil(model.error)
        let saved = try await service.startPractice()
        XCTAssertEqual(saved.phase, .answering)
        XCTAssertEqual(saved.answers.count, 0)
        try await service.close()
    }
    func testGenerationInvalidatedDuringSubmitPreservesCommitButDropsDelivery() async throws {
        let (_, service) = try await fixture(["spare"])
        let (model, _, _, _) = host(service)
        await model.start()
        var invalidation: Task<Void, Never>?
        let observation = model.$busy.dropFirst().sink { busy in
            if busy { invalidation = Task { @MainActor in model.leave() } }
        }
        model.input = "spare"; await model.submit()
        await invalidation?.value
        observation.cancel()
        XCTAssertFalse(model.isActive)
        XCTAssertEqual(model.session?.phase, .answering)
        XCTAssertEqual(model.dictionary.state, .idle)
        let committed = try await service.startPractice()
        XCTAssertEqual(committed.phase, .feedback)
        XCTAssertEqual(committed.answers.count, 1)
        await model.start()
        XCTAssertEqual(model.session?.answers.count, 1)
        try await service.close()
    }
    func testPageScrollWindowSizeMatrixAndLifecycle() async throws {
        let (_, service) = try await fixture(["spare", "record"])
        let (model, executor, provider, _) = host(service)
        provider.response = (1...60).map { "\($0) synthetic definition. ▸ A synthetic example sentence." }.joined(separator: "\n")
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 600),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSHostingView(rootView: PracticePageScroll {
            Text("English Dictation").font(.largeTitle).background(LayoutMarker(name: "pageTop"))
            PracticeView(model: model, leave: {})
            Text("ISOLATED TEST DATA PATH").background(LayoutMarker(name: "pageBottom"))
        })
        window.contentView = root; window.orderFront(nil)
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
        func settle() async throws { try await Task.sleep(for: .milliseconds(80)); root.layoutSubtreeIfNeeded() }
        for _ in 0..<100 {
            if model.session != nil && !model.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        func check(_ stage: String) async throws {
            for size in [NSSize(width: 680, height: 600), NSSize(width: 800, height: 700), NSSize(width: 1024, height: 768)] {
                window.setContentSize(size); try await settle()
                let scrolls = descendants(root).compactMap { $0 as? NSScrollView }
                XCTAssertEqual(scrolls.count, 1, stage)
                let scroll = try XCTUnwrap(scrolls.first)
                let document = try XCTUnwrap(scroll.documentView)
                let top = try XCTUnwrap(descendants(root).first { $0.identifier?.rawValue == "pageTop" })
                let bottom = try XCTUnwrap(descendants(root).first { $0.identifier?.rawValue == "pageBottom" })
                for marker in [top, bottom] {
                    let rect = marker.convert(marker.bounds, to: document)
                    XCTAssertGreaterThan(rect.height, 0)
                    document.scrollToVisible(rect)
                    try await settle()
                    let visible = scroll.contentView.documentVisibleRect
                    XCTAssertGreaterThanOrEqual(rect.minY, visible.minY - 2, stage)
                    XCTAssertLessThanOrEqual(rect.maxY, visible.maxY + 2, stage)
                }
                XCTAssertTrue(model.isActive, stage)
                print("LAYOUT stage=\(stage) size=\(Int(size.width))x\(Int(size.height)) scrolls=\(scrolls.count) endpoints=reachable")
            }
        }
        try await check("answering")
        let input = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(input)); XCTAssertTrue(window.makeFirstResponder(nil))
        model.input = try XCTUnwrap(model.session?.currentQuestion?.spelling)
        await model.submit()
        XCTAssertEqual(model.dictionary.state, .loading)
        try await check("loading")
        executor.finish(); await drain(); try await settle()
        XCTAssertEqual(model.dictionary.state, .available)
        try await check("longFormatted")
        let toggle = try XCTUnwrap(descendants(root).compactMap { $0 as? NSSwitch }.first)
        toggle.state = .on
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(toggle.action), to: toggle.target, from: toggle))
        try await settle(); try await check("raw")
        XCTAssertEqual(toggle.state, .on)
        XCTAssertEqual(provider.words.count, 1)
        XCTAssertEqual(model.dictionary.state, .available)
        XCTAssertEqual(model.dictionary.text, provider.response)
        await model.submit()
        XCTAssertEqual(model.session?.answers.count, 1)
        await model.next(); XCTAssertEqual(model.session?.phase, .answering)
        try await check("next")
        model.leave(); window.contentView = NSView()
        await model.start()
        XCTAssertEqual(model.session?.currentPosition, 1)
        XCTAssertEqual(model.session?.answers.count, 1)
        try await service.close()
    }
    func testDictionaryStandaloneRetainsIndependentScroll() async throws {
        let (_, service) = try await fixture(["spare"])
        let (model, executor, _, _) = host(service)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSHostingView(rootView: DictionaryFeedbackView(correctSpelling: "spare", contextID: "test", controller: model.dictionary))
        window.contentView = root; window.orderFront(nil)
        defer { window.close() }
        model.dictionary.lookup(correctSpelling: "spare"); executor.finish(); await drain()
        try await Task.sleep(for: .milliseconds(80)); root.layoutSubtreeIfNeeded()
        func scrollCount(_ v: NSView) -> Int { (v is NSScrollView ? 1 : 0) + v.subviews.reduce(0) { $0 + scrollCount($1) } }
        XCTAssertEqual(scrollCount(root), 1)
        XCTAssertEqual(model.dictionary.state, .available)
        try await service.close()
    }
    func testPrepareIsolatedManualAcceptanceFixture() async throws {
        let (url, service) = try await fixture(["read", "substantial", "lead", "record", "spare"])
        try await service.close()
        print("B3_MANUAL_ROOT=\(url.deletingLastPathComponent().deletingLastPathComponent().path)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
