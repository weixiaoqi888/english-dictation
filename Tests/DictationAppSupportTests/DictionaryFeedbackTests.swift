import XCTest
import Combine
@testable import DictationAppSupport

private enum SyntheticFailure: Error { case rejected }
private final class SyntheticProvider: DictionaryDefinitionProvider, @unchecked Sendable {
    enum Output: Sendable { case text(String?), failure }
    let output: Output
    private let lock = NSLock()
    private var seen: [String] = []
    private var main = false
    init(_ output: Output = .text("sample A. noun ① 合成内容▸Synthetic example.")) { self.output = output }
    var words: [String] { lock.withLock { seen } }
    var ranOnMain: Bool { lock.withLock { main } }
    func definition(for correctSpelling: String) throws -> String? {
        lock.withLock { seen.append(correctSpelling); main = Thread.isMainThread }
        switch output {
        case .text(let text): return text
        case .failure: throw SyntheticFailure.rejected
        }
    }
}

private final class ControlledExecutor: DictionaryWorkExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [@Sendable () -> Void] = []
    var count: Int { lock.withLock { jobs.count } }
    func execute(_ work: @escaping @Sendable () -> Void) { lock.withLock { jobs.append(work) } }
    func runNext() async {
        let work = lock.withLock { jobs.removeFirst() }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { work(); continuation.resume() }
        }
    }
}

@MainActor private final class ControlledDeadline: DictionaryDeadline {
    let action: @MainActor @Sendable () -> Void
    var cancelled = false
    init(_ action: @escaping @MainActor @Sendable () -> Void) { self.action = action }
    func cancel() { cancelled = true }
    // Deliberately permits firing cancelled callbacks to test completion races.
    func fire() { action() }
}
@MainActor private final class ControlledClock: DictionaryClock {
    var deadlines: [ControlledDeadline] = []
    var seconds: [TimeInterval] = []
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> any DictionaryDeadline {
        self.seconds.append(seconds)
        let deadline = ControlledDeadline(action); deadlines.append(deadline); return deadline
    }
}

@MainActor final class DictionaryFeedbackTests: XCTestCase {
    private func fixture(_ output: SyntheticProvider.Output = .text("sample A. noun ① 合成内容▸Synthetic example."))
      -> (DictionaryLookupController, SyntheticProvider, ControlledExecutor, ControlledClock, DictionaryQuerySlot) {
        let provider = SyntheticProvider(output), executor = ControlledExecutor(), clock = ControlledClock()
        let slot = DictionaryQuerySlot(provider: provider, executor: executor)
        return (DictionaryLookupController(slot: slot, clock: clock), provider, executor, clock, slot)
    }
    private func observe(_ controller: DictionaryLookupController, _ state: DictionaryLookupState) async {
        if controller.state == state { return }
        let done = expectation(description: "expected dictionary state")
        let subscription = controller.$state.filter { $0 == state }.prefix(1).sink { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 2)
        withExtendedLifetime(subscription) {}
    }
    // A main-actor barrier after executor callbacks have enqueued their deliveries.
    private func drain() async { await Task { @MainActor in }.value }

    func testV2ByteExactFixtures() {
        let cases = ["", "plain untouched", "record A. noun ① one▸example ② two B. transitive verb ① three",
                     "read | BrE test |\r\n① x▸y\nPHRASAL VERBS unknown phrase", "😀e\u{301}中文①a▸b㊿c",
                     "①①▸▸", "Mr. A. Smith; x.y | /x/", "a\u{2028}b\u{2029}c"]
        for raw in cases {
            let parts = DictionaryReadingLayout.pieces(raw)
            XCTAssertTrue(Array(parts.map(\.text).joined().utf8) == Array(raw.utf8))
        }
        XCTAssertEqual(DictionaryReadingLayout.pieces(cases[2]).count, 7)
        XCTAssertEqual(DictionaryReadingLayout.pieces(cases[6]).count, 1)
    }
    func testV2MarkersKeepOrderAndUnknownText() {
        let raw = "header A. noun ① first▸phrase ② second PHRASAL VERBS unknown/untouched"
        let pieces = DictionaryReadingLayout.pieces(raw)
        XCTAssertEqual(pieces.map(\.style), ["entry", "section", "number", "example", "number", "section"])
        XCTAssertTrue(Array(pieces.map(\.text).joined().utf8) == Array(raw.utf8))
        XCTAssertEqual(Set(pieces.map(\.id)).count, pieces.count)
    }
    func testSuccessUsesCorrectSpellingOffMainAndFormats() async {
        let (c, p, e, clock, _) = fixture()
        c.lookup(correctSpelling: "  record  ")
        XCTAssertEqual(c.state, .loading); XCTAssertEqual(clock.seconds, [2])
        await e.runNext(); await observe(c, .available)
        XCTAssertEqual(p.words, ["record"]); XCTAssertFalse(p.ranOnMain)
        XCTAssertTrue(Array(c.pieces.map(\.text).joined().utf8) == Array(c.text.utf8))
    }
    func testNilIsNoResult() async {
        let (c, _, e, _, _) = fixture(.text(nil))
        c.lookup(correctSpelling: "sample"); await e.runNext(); await observe(c, .noResult)
        XCTAssertTrue(c.text.isEmpty && c.pieces.isEmpty)
    }
    func testEmptyResultIsNoResult() async {
        let (c, _, e, _, _) = fixture(.text(""))
        c.lookup(correctSpelling: "sample"); await e.runNext(); await observe(c, .noResult)
    }
    func testFailureDoesNotExposeErrorOrContent() async {
        let (c, _, e, _, _) = fixture(.failure)
        c.lookup(correctSpelling: "sample"); await e.runNext(); await observe(c, .failed)
        XCTAssertTrue(c.text.isEmpty && c.pieces.isEmpty)
    }
    func testTimeoutDoesNotReleaseSlotOrQueueRetries() async {
        let (c, p, e, clock, _) = fixture()
        c.lookup(correctSpelling: "first"); clock.deadlines[0].fire()
        XCTAssertEqual(c.state, .timedOut)
        for _ in 0..<100 { c.lookup(correctSpelling: "second") }
        XCTAssertEqual(c.state, .busy); XCTAssertEqual(e.count, 1); XCTAssertTrue(p.words.isEmpty)
        await e.runNext(); await drain()
        XCTAssertEqual(c.state, .busy); XCTAssertTrue(c.text.isEmpty)
    }
    func testSuccessWinsAgainstLateDeadline() async {
        let (c, _, e, clock, _) = fixture()
        c.lookup(correctSpelling: "sample"); await e.runNext(); await observe(c, .available)
        XCTAssertTrue(clock.deadlines[0].cancelled)
        clock.deadlines[0].fire(); XCTAssertEqual(c.state, .available)
    }
    func testTimeoutWinsAgainstLateSuccess() async {
        let (c, _, e, clock, _) = fixture()
        c.lookup(correctSpelling: "sample"); clock.deadlines[0].fire()
        await e.runNext(); await drain()
        XCTAssertEqual(c.state, .timedOut); XCTAssertTrue(c.text.isEmpty && c.pieces.isEmpty)
    }
    func testRapidWordChangeRejectsOldDelivery() async {
        let (c, p, e, _, _) = fixture()
        c.lookup(correctSpelling: "first"); c.lookup(correctSpelling: "second")
        XCTAssertEqual(c.state, .busy)
        await e.runNext(); await drain()
        XCTAssertTrue(c.text.isEmpty); XCTAssertEqual(p.words, ["first"])
        c.lookup(correctSpelling: "second"); await e.runNext(); await observe(c, .available)
        XCTAssertEqual(p.words, ["first", "second"])
    }
    func testLeavingPageDiscardsLateDelivery() async {
        let (c, _, e, clock, _) = fixture()
        c.lookup(correctSpelling: "sample"); c.invalidate()
        clock.deadlines[0].fire(); await e.runNext(); await drain()
        XCTAssertEqual(c.state, .idle); XCTAssertTrue(c.text.isEmpty && c.pieces.isEmpty)
    }
    func testClosedControllerIsNotRetainedByQuery() async {
        let p = SyntheticProvider(), e = ControlledExecutor(), clock = ControlledClock()
        let slot = DictionaryQuerySlot(provider: p, executor: e)
        var c: DictionaryLookupController? = DictionaryLookupController(slot: slot, clock: clock)
        weak var weakController = c
        c?.lookup(correctSpelling: "sample"); c?.invalidate(); c = nil
        XCTAssertNil(weakController)
        await e.runNext(); await drain(); XCTAssertNil(weakController)
    }
    func testTwoControllersShareOneSlot() async {
        let (first, p, e, _, slot) = fixture()
        let second = DictionaryLookupController(slot: slot, clock: ControlledClock())
        first.lookup(correctSpelling: "first"); second.lookup(correctSpelling: "second")
        XCTAssertEqual(second.state, .busy); XCTAssertEqual(e.count, 1)
        await e.runNext(); await observe(first, .available)
        second.lookup(correctSpelling: "second"); await e.runNext(); await observe(second, .available)
        XCTAssertEqual(p.words, ["first", "second"])
    }
    func testEmptyInputInvalidatesWithoutQuery() async {
        let (c, _, e, clock, _) = fixture()
        c.lookup(correctSpelling: "sample"); c.lookup(correctSpelling: "  \n ")
        XCTAssertEqual(c.state, .idle); XCTAssertEqual(clock.deadlines.count, 1)
        await e.runNext(); await drain(); XCTAssertTrue(c.text.isEmpty)
    }
    func testCompletedContentClearedOnCloseAndNewControllerEmpty() async {
        let (c, _, e, _, slot) = fixture()
        c.lookup(correctSpelling: "sample"); await e.runNext(); await observe(c, .available)
        c.invalidate(); XCTAssertTrue(c.text.isEmpty && c.pieces.isEmpty)
        let next = DictionaryLookupController(slot: slot, clock: ControlledClock())
        XCTAssertEqual(next.state, .idle); XCTAssertTrue(next.text.isEmpty && next.pieces.isEmpty)
    }
    func testOldDeadlineCannotExpireNewRequest() async {
        let (c, _, e, clock, _) = fixture()
        c.lookup(correctSpelling: "first"); await e.runNext(); await observe(c, .available)
        c.lookup(correctSpelling: "second"); clock.deadlines[0].fire()
        XCTAssertEqual(c.state, .loading)
        await e.runNext(); await observe(c, .available)
    }
}
