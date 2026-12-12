import XCTest
import Foundation
import SwiftUI
import AppKit
import Combine
import DictationDomain
@testable import DictationPersistence
@testable import DictationAppSupport

@MainActor private final class HostClock: SpeechClock {
    final class Entry: SpeechScheduledAction {
        let due: TimeInterval
        let seconds: TimeInterval
        let action: @MainActor @Sendable () -> Void
        var cancelled = false
        var fired = false
        init(due: TimeInterval, seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) {
            self.due = due; self.seconds = seconds; self.action = action
        }
        func cancel() { cancelled = true }
        func fireDespiteCancellation() { action() }
    }
    var now: TimeInterval = 0
    var entries: [Entry] = []
    func schedule(after seconds: TimeInterval,
                  action: @escaping @MainActor @Sendable () -> Void) -> any SpeechScheduledAction {
        let entry = Entry(due: now + seconds, seconds: seconds, action: action)
        entries.append(entry)
        return entry
    }
    func advance(_ seconds: TimeInterval) {
        let target = now + seconds
        var count = 0
        while let next = entries.filter({ !$0.fired && !$0.cancelled && $0.due <= target })
            .min(by: { $0.due < $1.due }) {
            count += 1
            precondition(count < 100, "Unbounded scheduling")
            now = next.due; next.fired = true; next.action()
        }
        now = target
    }
}

@MainActor private final class HostProvider: SpeechProvider {
    struct Call {
        let id: UUID
        let text: String
        let event: @MainActor @Sendable (SpeechSegmentEvent) -> Void
    }
    var activeSegmentID: UUID?
    var available = true
    var calls: [Call] = []
    var stops: [UUID] = []
    var stopResult: SpeechStopResult = .requested(accepted: true)
    var terminalInStop = false
    var finishInStart = false
    var startError: (any Error)?
    var overlapAttempts = 0
    func availability() -> SpeechAvailability {
        available ? .available(SpeechVoice(identifier: SystemSpeechVoicePolicy.preferredIdentifier,
            name: "Synthetic", language: "en-US", quality: 1, traits: 0)) : .unavailable
    }
    func speak(segmentID: UUID, text: String,
               onEvent: @escaping @MainActor @Sendable (SpeechSegmentEvent) -> Void) throws {
        guard activeSegmentID == nil else {
            overlapAttempts += 1; throw SpeechProviderError.busy
        }
        if let startError { throw startError }
        activeSegmentID = segmentID
        calls.append(Call(id: segmentID, text: text, event: onEvent))
        if finishInStart { finish() }
    }
    func stop(segmentID: UUID) -> SpeechStopResult {
        stops.append(segmentID)
        if terminalInStop { cancelEvent() }
        return stopResult
    }
    func startEvent(call: Int? = nil) {
        let call = calls[call ?? (calls.count - 1)]
        call.event(.started(call.id))
    }
    func finish(call: Int? = nil, release: Bool = true) {
        let call = calls[call ?? (calls.count - 1)]
        if release && activeSegmentID == call.id { activeSegmentID = nil }
        call.event(.finished(call.id))
    }
    func cancelEvent(call: Int? = nil) {
        let call = calls[call ?? (calls.count - 1)]
        if activeSegmentID == call.id { activeSegmentID = nil }
        call.event(.cancelled(call.id))
    }
}


@MainActor final class PracticeSpeechIntegrationTests: XCTestCase {
    private struct Fixture {
        let url: URL
        let service: StartupService
        let provider: HostProvider
        let clock: HostClock
        let speech: SpeechController
        let model: PracticeModel
    }
    private func fixture(sentence: String? = nil, review: ReviewStatus = .unverified,
                         words: [String] = ["apple", "window"]) async throws -> Fixture {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        guard root.path == root.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path)
        else { throw DatabaseError.invalidLocation }
        let acceptance = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: acceptance, withIntermediateDirectories: true)
        try Data().write(to: acceptance.appendingPathComponent(".b3-acceptance-root"))
        let url = try StartupService.resolvedURL(arguments: ["test", "--acceptance-root", acceptance.path])
        guard url.path.hasPrefix(root.path + "/") else { throw DatabaseError.invalidLocation }
        let store = try LearningStore(databaseURL: url)
        for word in words { _ = try await store.addWord(word) }
        if let sentence {
            let source = SourceRecord(kind: "test", name: "Synthetic TTS fixture")
            try await store.saveSource(source)
            for word in try await store.allWords() {
                _ = try await store.appendContent(wordID: word.id,
                    sentence: ContentField(sentence.replacingOccurrences(of: "{word}", with: word.spelling), sourceID: source.id, review: review))
            }
        }
        try await store.close()
        let service = StartupService(databaseURL: url); _ = await service.inspect()
        let provider = HostProvider(), clock = HostClock()
        let speech = SpeechController(provider: provider, clock: clock)
        // Never run real Dictionary Services in these tests: executor deliberately holds work.
        let dictionary = DictionaryLookupController(slot: DictionaryQuerySlot(provider: SilentDictionary(), executor: HeldDictionary()), clock: HostDictionaryClock())
        let model = PracticeModel(service: service, dictionary: dictionary, speech: speech)
        return Fixture(url: url, service: service, provider: provider, clock: clock, speech: speech, model: model)
    }
    private func close(_ f: Fixture) async throws { f.model.leave(); try await f.service.close() }
    private func complete(_ f: Fixture) {
        f.clock.advance(0)
        for _ in 0..<4 {
            guard f.provider.activeSegmentID != nil else { break }
            f.provider.finish(); f.clock.advance(1.2)
        }
    }
    private func feedback(_ f: Fixture, correct: Bool = true) async throws {
        await f.model.start(); f.clock.advance(0); f.provider.startEvent()
        f.model.input = correct ? try XCTUnwrap(f.model.session?.currentQuestion?.spelling) : "wrong"
        await f.model.submit()
        if f.provider.activeSegmentID != nil { f.provider.cancelEvent() }
        f.clock.advance(0)
        XCTAssertEqual(f.model.session?.phase, .feedback)
    }
    func testFirstAnsweringAndRepeatedStartOnlyOnce() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0)
        await f.model.start(); await f.model.start(); f.clock.advance(0)
        XCTAssertEqual(f.provider.calls.count, 1); try await close(f)
    }
    func testRestoredAnsweringPlaysOnce() async throws {
        let f = try await fixture(); await f.model.start(); let saved = f.model.session
        f.model.leave(); await f.model.start(); await f.model.start(); complete(f)
        XCTAssertEqual(f.provider.calls.count, 3); XCTAssertEqual(f.model.session, saved); try await close(f)
    }
    func testSentencePlanUsesFrozenSnapshotThenTargetThreeTimes() async throws {
        let f = try await fixture(sentence: "A synthetic sentence."); await f.model.start()
        let word = try XCTUnwrap(f.model.session?.currentQuestion?.spelling); complete(f)
        XCTAssertEqual(f.provider.calls.map(\.text), ["A synthetic sentence.", word, word, word]); try await close(f)
    }
    func testAbsentAndRejectedSentencesUseWordsOnly() async throws {
        for sentence in [nil, "Rejected synthetic sentence."] as [String?] {
            let f = try await fixture(sentence: sentence, review: .rejected); await f.model.start(); complete(f)
            XCTAssertNil(f.model.validSpeechSentence); XCTAssertEqual(f.provider.calls.count, 3); try await close(f)
        }
    }
    func testCorrectFeedbackIsSilent() async throws {
        let f = try await fixture(); try await feedback(f); f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, 1); XCTAssertEqual(f.model.session?.feedback?.correct, true); try await close(f)
    }
    func testIncorrectFeedbackIsSilentAndNeverSpeaksInput() async throws {
        let f = try await fixture(); try await feedback(f, correct: false); f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, 1); XCTAssertFalse(f.provider.calls.contains { $0.text == "wrong" })
        XCTAssertEqual(f.model.session?.feedback?.correct, false); try await close(f)
    }
    func testRestoredFeedbackRemainsSilentAndNotRescored() async throws {
        let f = try await fixture(); try await feedback(f); let saved = f.model.session
        f.model.leave(); await f.model.start(); f.clock.advance(120)
        XCTAssertEqual(f.model.session, saved); XCTAssertEqual(f.provider.calls.count, 1); try await close(f)
    }
    func testAnsweringExplicitReplayReplacesActivePlan() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0)
        for _ in 0..<10 { f.model.playSpeech(.answering) }
        XCTAssertEqual(f.provider.calls.count, 1); XCTAssertEqual(f.provider.stops.count, 1)
        f.provider.cancelEvent(); complete(f); XCTAssertEqual(f.provider.calls.count, 4); try await close(f)
    }
    func testFeedbackWordReplayThreeAndSentenceReplayOne() async throws {
        let f = try await fixture(sentence: "A synthetic sentence."); try await feedback(f)
        f.model.playSpeech(.word); complete(f); XCTAssertEqual(f.provider.calls.count, 4)
        f.model.playSpeech(.sentence); complete(f); XCTAssertEqual(f.provider.calls.count, 5)
        XCTAssertEqual(f.provider.calls.last?.text, "A synthetic sentence."); try await close(f)
    }
    func testMissingSentenceCannotReplayAndWrongPhaseCannotReplay() async throws {
        let f = try await fixture(); await f.model.start(); f.model.playSpeech(.sentence); complete(f)
        XCTAssertEqual(f.provider.calls.count, 3)
        f.model.input = "wrong"; await f.model.submit(); f.model.playSpeech(.sentence); f.model.playSpeech(.answering)
        f.clock.advance(120); XCTAssertEqual(f.provider.calls.count, 3); try await close(f)
    }
    func testAlternatingFeedbackButtonsKeepLatestOnly() async throws {
        let f = try await fixture(sentence: "A synthetic sentence."); try await feedback(f)
        f.model.playSpeech(.word); f.clock.advance(0)
        for _ in 0..<10 { f.model.playSpeech(.word); f.model.playSpeech(.sentence) }
        XCTAssertEqual(f.provider.calls.count, 2); f.provider.cancelEvent(); complete(f)
        XCTAssertEqual(f.provider.calls.count, 3); XCTAssertEqual(f.provider.calls.last?.text, "A synthetic sentence.")
        XCTAssertEqual(f.provider.overlapAttempts, 0); try await close(f)
    }
    func testSubmitDuringGapCancelsRemainder() async throws {
        let f = try await fixture(sentence: "A synthetic sentence."); await f.model.start(); f.clock.advance(0)
        f.provider.finish(); f.model.input = "wrong"; await f.model.submit(); f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, 1); XCTAssertEqual(f.model.session?.answers.count, 1); try await close(f)
    }
    func testAdvanceDuringPlaybackWaitsForOldStopAndPlaysNewQuestion() async throws {
        let f = try await fixture(); try await feedback(f); f.model.playSpeech(.word); f.clock.advance(0)
        let old = f.provider.calls.count - 1
        await f.model.next(); XCTAssertEqual(f.model.session?.currentPosition, 1)
        f.clock.advance(0); XCTAssertEqual(f.provider.calls.count, 2)
        f.provider.finish(); f.clock.advance(0); XCTAssertEqual(f.provider.calls.count, 3)
        let current = f.speech.context; f.provider.cancelEvent(call: old)
        XCTAssertEqual(f.speech.context, current); XCTAssertEqual(f.model.session?.answers.count, 1); try await close(f)
    }
    func testAdvanceDuringGapCancelsOldTimer() async throws {
        let f = try await fixture(); try await feedback(f); f.model.playSpeech(.word); f.clock.advance(0); f.provider.finish()
        await f.model.next(); complete(f); XCTAssertEqual(f.provider.calls.count, 5); try await close(f)
    }
    func testCompletedRoundHasNoExtraPlayback() async throws {
        let f = try await fixture(words: ["apple"]); try await feedback(f); await f.model.next(); f.clock.advance(120)
        XCTAssertEqual(f.model.session?.phase, .completed); await f.model.appear(); f.clock.advance(120); XCTAssertEqual(f.provider.calls.count, 1); try await close(f)
    }
    func testSubmitFailureCancelsWithoutReplayOrFeedback() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0)
        f.model.input = " "; await f.model.submit(); f.provider.cancelEvent(); f.clock.advance(120)
        XCTAssertEqual(f.model.session?.phase, .answering); XCTAssertNil(f.model.session?.feedback)
        XCTAssertNotNil(f.model.error); XCTAssertEqual(f.provider.calls.count, 1); try await close(f)
    }
    func testWriteFailureSubmitAndAdvancePreservePhase() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0)
        let lock = try SQLiteConnection(f.url); try lock.execute("BEGIN IMMEDIATE")
        f.model.input = "wrong"; await f.model.submit(); f.provider.cancelEvent()
        XCTAssertEqual(f.model.session?.phase, .answering); XCTAssertNotNil(f.model.error)
        try lock.execute("ROLLBACK"); await f.model.submit()
        XCTAssertEqual(f.model.session?.phase, .feedback)
        try lock.execute("BEGIN IMMEDIATE"); await f.model.next()
        XCTAssertEqual(f.model.session?.currentPosition, 0); XCTAssertEqual(f.model.session?.phase, .feedback)
        XCTAssertNotNil(f.model.error); f.clock.advance(120); XCTAssertEqual(f.provider.calls.count, 1)
        try lock.execute("ROLLBACK"); try lock.close(); try await close(f)
    }
    func testUnavailableSpeechDoesNotBlockScoringOrNext() async throws {
        let f = try await fixture(); f.provider.available = false; await f.model.start(); f.clock.advance(0)
        XCTAssertEqual(f.speech.state, .unavailable); f.model.input = "wrong"; await f.model.submit(); await f.model.next()
        f.clock.advance(0); XCTAssertEqual(f.model.session?.answers.count, 1)
        XCTAssertEqual(f.model.session?.currentPosition, 1); XCTAssertEqual(f.speech.state, .unavailable); try await close(f)
    }
    func testStopTimeoutDoesNotBlockTransactionsOrAllowOverlap() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0)
        f.model.input = "wrong"; await f.model.submit(); f.clock.advance(2)
        XCTAssertEqual(f.speech.state, .failed(.stopTimedOut)); await f.model.next(); f.clock.advance(0)
        XCTAssertEqual(f.model.session?.currentPosition, 1); XCTAssertEqual(f.provider.calls.count, 1)
        f.provider.finish(); f.clock.advance(120); XCTAssertEqual(f.provider.calls.count, 1)
        f.model.playSpeech(.answering); complete(f); XCTAssertEqual(f.provider.calls.count, 4); try await close(f)
    }
    func testScopeReplacementInvalidatesOldCallbacks() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0); let old = f.speech.context
        f.model.invalidateLearningContext(); XCTAssertNil(f.speech.context); await f.model.start()
        XCTAssertNotEqual(f.speech.context?.scopeID, old?.scopeID)
        f.provider.finish(); f.clock.advance(0); let current = f.speech.context
        f.provider.finish(call: 0); XCTAssertEqual(f.speech.context, current); try await close(f)
    }
    func testLeaveRejectsReplayAndLateEvents() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0); let saved = f.model.session
        f.model.leave(); f.model.playSpeech(.answering); f.provider.finish(); f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, 1); XCTAssertEqual(f.model.session, saved); XCTAssertNil(f.speech.context); try await close(f)
    }
    func testAudioOperationsLeaveAllBusinessTablesUnchanged() async throws {
        let f = try await fixture(sentence: "A synthetic sentence."); await f.model.start()
        let db = try SQLiteConnection(f.url, readOnly: true)
        func snapshot() throws -> [String: [String]] {
            var result: [String: [String]] = [:]
            for row in try db.rows("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%'") {
                let name = try row.text("name")
                guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw DatabaseError.schemaMismatch }
                result[name] = try db.rows("SELECT * FROM \(name)").map { row in
                    row.fields.keys.sorted().map { "\($0)=\(String(describing: row.fields[$0]!))" }.joined(separator: "|")
                }.sorted()
            }
            return result
        }
        let before = try snapshot(); complete(f); f.model.playSpeech(.answering); f.clock.advance(0)
        f.model.cancelSpeech(); f.provider.finish(); f.clock.advance(120)
        XCTAssertEqual(try snapshot(), before); try db.close(); try await close(f)
    }
    func testDuplicateSubmitWithSpeechStillScoresOnce() async throws {
        let f = try await fixture(); await f.model.start(); f.model.input = "wrong"
        async let a: Void = f.model.submit(); async let b: Void = f.model.submit(); _ = await (a,b)
        XCTAssertEqual(f.model.session?.answers.count, 1); XCTAssertEqual(f.model.session?.phase, .feedback); try await close(f)
    }

    private func mounted(_ f: Fixture) async throws -> NSWindow {
        _ = NSApplication.shared
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: PracticePageScroll { PracticeView(model: f.model, leave: {}) })
        w.orderFront(nil)
        for _ in 0..<100 {
            if f.model.session != nil && !f.model.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return w
    }
    private func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }
    private func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap { descendants($0) } }
    func testWindowOwnershipFocusResizeAndRepeatedLifecycle() async throws {
        let f = try await fixture(); let w = try await mounted(f); defer { w.close() }
        f.clock.advance(0)
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false; other.close(); try await settle()
        XCTAssertTrue(f.model.isActive); XCTAssertTrue(f.provider.stops.isEmpty)
        let root = try XCTUnwrap(w.contentView)
        let input = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        for size in [NSSize(width: 680,height: 600), NSSize(width: 800,height: 700), NSSize(width: 1024,height: 768)] {
            w.setContentSize(size); _ = w.makeFirstResponder(input); _ = w.makeFirstResponder(nil)
            try await settle(); await f.model.start(); f.clock.advance(0)
            XCTAssertTrue(f.model.isActive); XCTAssertEqual(f.provider.calls.count, 1)
        }
        w.close(); try await settle(); XCTAssertFalse(f.model.isActive)
        XCTAssertEqual(f.provider.stops.count, 1); f.provider.finish(); f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, 1); try await close(f)
    }
    func testPageRemovalAndApplicationTerminationCancel() async throws {
        for termination in [false, true] {
            let f = try await fixture(); let w = try await mounted(f); f.clock.advance(0)
            if termination { NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApplication.shared) }
            else { w.contentView = NSView() }
            try await settle(); XCTAssertFalse(f.model.isActive); XCTAssertEqual(f.provider.stops.count, 1)
            f.provider.finish(); f.clock.advance(120); XCTAssertEqual(f.provider.calls.count, 1)
            w.close(); try await close(f)
        }
    }
    func testAnsweringHostingAndAccessibilityDoNotExposeTargetEvenOnFailure() async throws {
        let f = try await fixture(sentence: "SECRET_SYNTHETIC_SENTENCE", words: ["apple"])
        let w = try await mounted(f); defer { w.close() }
        let root = try XCTUnwrap(w.contentView)
        func strings() -> [String] {
            var seen = Set<ObjectIdentifier>()
            func accessible(_ object: AnyObject) -> [String] {
                guard seen.insert(ObjectIdentifier(object)).inserted, let e = object as? NSObject else { return [] }
                func attribute(_ name: String) -> AnyObject? {
                    let selector = NSSelectorFromString(name)
                    guard e.responds(to: selector) else { return nil }
                    return e.perform(selector)?.takeUnretainedValue()
                }
                var values = ["accessibilityLabel", "accessibilityHelp", "accessibilityValue"].compactMap { attribute($0) as? String }
                for child in attribute("accessibilityChildren") as? [AnyObject] ?? [] { values += accessible(child) }
                return values
            }
            return descendants(root).compactMap { ($0 as? NSTextField)?.stringValue } + accessible(root)
        }
        try await settle()
        guard strings().contains(where: { $0.contains("重播") }) else {
            try await close(f)
            throw XCTSkip("Hosting process does not expose SwiftUI text accessibility nodes; VoiceOver requires manual acceptance")
        }
        for text in strings() { XCTAssertFalse(text.contains("apple")); XCTAssertFalse(text.contains("SECRET_SYNTHETIC_SENTENCE")) }
        f.model.input = " "; await f.model.submit(); try await settle()
        XCTAssertEqual(f.model.session?.phase, .answering)
        for text in strings() { XCTAssertFalse(text.contains("apple")); XCTAssertFalse(text.contains("SECRET_SYNTHETIC_SENTENCE")) }
        f.model.input = "wrong"; await f.model.submit(); try await settle()
        XCTAssertEqual(f.model.session?.phase, .feedback)
        XCTAssertTrue(strings().contains { $0.contains("apple") })
        XCTAssertTrue(strings().contains { $0.contains("SECRET_SYNTHETIC_SENTENCE") })
        try await close(f)
    }
    func testFrozenRevisionIsUsedAfterLibraryContentChanges() async throws {
        let f = try await fixture(sentence: "Original synthetic sentence.", words: ["apple"])
        await f.model.start(); f.model.leave(); try await f.service.close()
        let store = try LearningStore(databaseURL: f.url, allowCreation: false)
        let words = try await store.allWords(); let word = try XCTUnwrap(words.first)
        let source = SourceRecord(kind: "test", name: "New synthetic revision"); try await store.saveSource(source)
        _ = try await store.appendContent(wordID: word.id, sentence: ContentField("Changed synthetic sentence.", sourceID: source.id))
        try await store.close(); _ = await f.service.inspect(); await f.model.start(); complete(f)
        XCTAssertEqual(f.provider.calls.first?.text, "Original synthetic sentence."); try await close(f)
    }

    func testAnsweringActualViewBranchOmitsAnswerAndSnapshot() async throws {
        let f = try await fixture(sentence: "SECRET_SYNTHETIC_SENTENCE", words: ["apple"])
        await f.model.start()
        func renderedTexts() -> [String] {
            func texts(_ value: Any, depth: Int = 0) -> [String] {
                guard depth < 40 else { return [] }
                if value is Text { return [String(reflecting: value)] }
                let mirror = Mirror(reflecting: value)
                guard mirror.displayStyle != .class, !(value is String) else { return [] }
                return mirror.children.flatMap { texts($0.value, depth: depth + 1) }
            }
            // Inspect the actual selected ViewBuilder branch, not model strings or source text.
            return texts(PracticeView(model: f.model, leave: {}).body)
        }
        XCTAssertTrue(renderedTexts().contains { $0.contains("第 ") })
        XCTAssertFalse(renderedTexts().contains { $0.contains("apple") || $0.contains("SECRET_SYNTHETIC_SENTENCE") })
        f.model.input = " "; await f.model.submit()
        XCTAssertFalse(renderedTexts().contains { $0.contains("apple") || $0.contains("SECRET_SYNTHETIC_SENTENCE") })
        f.model.input = "wrong"; await f.model.submit()
        XCTAssertTrue(renderedTexts().contains { $0.contains("apple") })
        XCTAssertTrue(renderedTexts().contains { $0.contains("SECRET_SYNTHETIC_SENTENCE") })
        try await close(f)
    }
    func testHungPlaybackAndDictionaryBusyRemainIndependent() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0); f.clock.advance(32)
        XCTAssertEqual(f.speech.state, .failed(.stopTimedOut))
        f.model.input = "wrong"; await f.model.submit(); XCTAssertEqual(f.model.dictionary.state, .loading)
        f.model.refreshDictionary(); XCTAssertEqual(f.model.dictionary.state, .busy)
        await f.model.next(); XCTAssertEqual(f.model.session?.currentPosition, 1)
        XCTAssertEqual(f.model.session?.answers.count, 1); XCTAssertEqual(f.provider.calls.count, 1); try await close(f)
    }

    func testSubmitBeforeScheduledAudioPreventsPlayback() async throws {
        let f = try await fixture(); await f.model.start(); f.model.input = "wrong"
        await f.model.submit(); f.clock.advance(120)
        XCTAssertTrue(f.provider.calls.isEmpty); XCTAssertEqual(f.model.session?.answers.count, 1); try await close(f)
    }
    func testExplicitRetryAfterVoiceBecomesAvailable() async throws {
        let f = try await fixture(); f.provider.available = false; await f.model.start(); f.clock.advance(0)
        XCTAssertEqual(f.speech.state, .unavailable); f.provider.available = true
        await f.model.appear(); f.clock.advance(0); XCTAssertTrue(f.provider.calls.isEmpty)
        f.model.playSpeech(.answering); complete(f); XCTAssertEqual(f.provider.calls.count, 3); try await close(f)
    }
    func testLeaveDuringSubmitDiscardsUIAndSpeechButKeepsSingleCommit() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0)
        var invalidation: Task<Void, Never>?
        let observation = f.model.$busy.dropFirst().sink { busy in
            if busy { invalidation = Task { @MainActor in f.model.leave() } }
        }
        f.model.input = "wrong"; await f.model.submit(); await invalidation?.value; observation.cancel()
        f.provider.finish(); f.clock.advance(120)
        XCTAssertFalse(f.model.isActive); XCTAssertEqual(f.provider.calls.count, 1)
        await f.model.start(); f.clock.advance(0)
        XCTAssertEqual(f.model.session?.phase, .feedback); XCTAssertEqual(f.model.session?.answers.count, 1)
        XCTAssertEqual(f.provider.calls.count, 1); try await close(f)
    }
    // Gate D: all termination actions are spies; every store belongs to B1_TEST_ROOT.
    private func recoveryFailure(_ f: Fixture, accepted: Bool = true) async {
        await f.model.start(); f.clock.advance(0)
        f.provider.stopResult = .requested(accepted: accepted)
        f.model.playSpeech(.answering); f.clock.advance(2)
        XCTAssertEqual(f.speech.state, .failed(.stopTimedOut))
    }
    private func recoveryTables(_ url: URL) throws -> [String: [String]] {
        let db = try SQLiteConnection(url, readOnly: true); defer { try? db.close() }
        var result: [String: [String]] = [:]
        for row in try db.rows("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%'") {
            let name = try row.text("name")
            guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw DatabaseError.schemaMismatch }
            result[name] = try db.rows("SELECT * FROM \(name)").map { row in
                row.fields.keys.sorted().map { "\($0)=\(String(describing: row.fields[$0]!))" }.joined(separator: "|")
            }.sorted()
        }
        return result
    }
    private func recoveryModel(_ service: StartupService, speech: SpeechController,
                               submit: PracticeModel.SubmissionOperation? = nil) -> PracticeModel {
        let dictionary = DictionaryLookupController(slot: DictionaryQuerySlot(provider: SilentDictionary(), executor: HeldDictionary()), clock: HostDictionaryClock())
        if let submit { return PracticeModel(service: service, dictionary: dictionary, speech: speech, submitPractice: submit) }
        return PracticeModel(service: service, dictionary: dictionary, speech: speech)
    }
    func testRecoveryPermanentTerminalLossAcceptedAndRejected() async throws {
        for accepted in [true, false] {
            let f = try await fixture(); await recoveryFailure(f, accepted: accepted)
            let before = try recoveryTables(f.url), active = f.provider.activeSegmentID
            f.model.input = "unsaved draft"; f.model.playSpeech(.answering); f.clock.advance(120)
            XCTAssertTrue(f.speech.isChannelOccupied); XCTAssertEqual(f.provider.stops.count, 1)
            XCTAssertEqual(f.provider.calls.count, 1); XCTAssertTrue(f.model.canRequestSpeechRecoveryExit)
            var exits = 0
            XCTAssertTrue(f.model.requestSpeechRecoveryExit {
                XCTAssertTrue(f.model.recoveryExitRequested); XCTAssertFalse(f.model.isActive)
                XCTAssertTrue(f.speech.isChannelOccupied); exits += 1
            })
            XCTAssertEqual(exits, 1); XCTAssertEqual(f.provider.activeSegmentID, active)
            XCTAssertEqual(try recoveryTables(f.url), before); XCTAssertEqual(f.provider.overlapAttempts, 0)
            try await close(f)
        }
    }
    func testRecoveryLateTerminalAllowsExplicitReplayWithoutResurrection() async throws {
        for cancelled in [true, false] {
            let f = try await fixture(); await recoveryFailure(f)
            if cancelled { f.provider.cancelEvent() } else { f.provider.finish() }
            f.provider.startEvent(call: 0); f.provider.finish(call: 0); f.clock.advance(120)
            XCTAssertFalse(f.speech.isChannelOccupied); XCTAssertEqual(f.provider.calls.count, 1)
            XCTAssertEqual(f.speech.state, .failed(.stopTimedOut))
            f.model.playSpeech(.answering); f.clock.advance(0)
            XCTAssertEqual(f.provider.calls.count, 2); XCTAssertFalse(f.model.offersSpeechRecoveryExit)
            XCTAssertFalse(f.model.requestSpeechRecoveryExit { XCTFail("Recovered channel must not use fault exit") })
            complete(f); try await close(f)
        }
    }
    func testRecoveryTwentyRequestsDuringOneStopBeforeAndAfterDeadline() async throws {
        for late in [false, true] {
            let f = try await fixture(); await f.model.start(); f.clock.advance(0)
            for _ in 0..<20 { f.model.playSpeech(.answering) }
            XCTAssertEqual(f.provider.stops.count, 1)
            XCTAssertEqual(f.clock.entries.filter { $0.seconds == 2 }.count, 1)
            let deadline = try XCTUnwrap(f.clock.entries.first { $0.seconds == 2 })
            if late { f.clock.advance(2) }
            f.provider.finish(); f.clock.advance(0)
            XCTAssertEqual(f.provider.calls.count, late ? 1 : 2)
            if !late { deadline.fireDespiteCancellation(); XCTAssertNotEqual(f.speech.state, .failed(.stopTimedOut)) }
            XCTAssertEqual(f.provider.overlapAttempts, 0); try await close(f)
        }
    }
    func testRecoveryExitRejectsQueuedWorkAndOldCallbacks() async throws {
        let f = try await fixture(); await recoveryFailure(f)
        let before = try recoveryTables(f.url); var exits = 0
        XCTAssertTrue(f.model.requestSpeechRecoveryExit { exits += 1 })
        let queued = Task { @MainActor in
            await f.model.start(); await f.model.appear(); f.model.input = "wrong"
            await f.model.submit(); await f.model.next(); f.model.playSpeech(.answering)
        }
        await queued.value
        f.provider.startEvent(call: 0); f.provider.finish(call: 0); f.provider.cancelEvent(call: 0)
        for entry in f.clock.entries { entry.fireDespiteCancellation() }
        f.clock.advance(120)
        XCTAssertFalse(f.model.requestSpeechRecoveryExit { exits += 1 })
        XCTAssertTrue(f.model.recoveryExitRequested); XCTAssertFalse(f.model.isActive)
        XCTAssertEqual(exits, 1); XCTAssertEqual(f.provider.calls.count, 1)
        XCTAssertEqual(try recoveryTables(f.url), before); try await close(f)
    }
    func testRecoveryInactiveAndNonFailureCannotExit() async throws {
        let f = try await fixture(); await f.model.start(); f.clock.advance(0)
        XCTAssertFalse(f.model.requestSpeechRecoveryExit { XCTFail("Normal playback") })
        f.model.playSpeech(.answering); f.clock.advance(2); f.model.leave()
        XCTAssertFalse(f.model.requestSpeechRecoveryExit { XCTFail("Inactive page") })
        XCTAssertFalse(f.model.recoveryExitRequested); try await close(f)
    }
    func testRecoveryChannelOccupiedIsEligibleWithoutRelease() async throws {
        let f = try await fixture(); f.provider.activeSegmentID = UUID()
        await f.model.start(); f.clock.advance(0)
        XCTAssertEqual(f.speech.state, .failed(.channelOccupied))
        let occupied = f.provider.activeSegmentID; var exits = 0
        XCTAssertTrue(f.model.requestSpeechRecoveryExit { exits += 1 })
        XCTAssertEqual(exits, 1); XCTAssertEqual(f.provider.activeSegmentID, occupied)
        XCTAssertTrue(f.provider.calls.isEmpty); XCTAssertTrue(f.provider.stops.isEmpty); try await close(f)
    }
    func testRecoveryConfirmationRechecksRealBusySubmissionWindow() async throws {
        let f = try await fixture(); let gate = RecoverySubmissionGate()
        let entered = expectation(description: "Submission suspended before real store operation")
        let model = recoveryModel(f.service, speech: f.speech) { session, position, submission, input in
            await gate.hold(entered: entered)
            return try await f.service.submitPractice(sessionID: session, position: position, submissionID: submission, input: input)
        }
        await model.start(); f.clock.advance(0); model.playSpeech(.answering); f.clock.advance(2)
        XCTAssertTrue(model.canRequestSpeechRecoveryExit)
        var exits = 0
        let recovery = PracticeSpeechRecovery(model: model, controller: f.speech, terminate: { exits += 1 })
        let confirm = { recovery.resolveExitConfirmation(confirmed: true) }
        let cancel = { recovery.resolveExitConfirmation(confirmed: false) }
        let before = try recoveryTables(f.url); cancel()
        XCTAssertEqual(exits, 0); XCTAssertFalse(model.recoveryExitRequested)
        XCTAssertEqual(try recoveryTables(f.url), before)
        model.input = "wrong"
        let submission = Task { @MainActor in await model.submit() }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.busy); XCTAssertFalse(model.canRequestSpeechRecoveryExit)
        confirm(); XCTAssertEqual(exits, 0); XCTAssertFalse(model.recoveryExitRequested)
        XCTAssertEqual(try recoveryTables(f.url), before)
        await gate.release(); await submission.value
        XCTAssertFalse(model.busy); XCTAssertEqual(model.session?.answers.count, 1)
        XCTAssertEqual(exits, 0, "Busy rejection must not queue a delayed exit")
        confirm(); XCTAssertEqual(exits, 1); XCTAssertTrue(model.recoveryExitRequested)
        try await f.service.close()
    }
    func testRecoveryCancelledTerminationKeepsActualHomeActionUsable() async throws {
        let f = try await fixture(); await recoveryFailure(f); var exits = 0
        let navigation = LearningNavigation(); navigation.openPractice()
        let view = PracticeView(model: f.model, terminate: { exits += 1 }, leave: { navigation.home() })
        XCTAssertTrue(f.model.requestSpeechRecoveryExit { exits += 1 }) // spy returns: process is still alive
        XCTAssertTrue(f.model.recoveryExitRequested); XCTAssertFalse(f.model.busy)
        view.returnHome(); XCTAssertEqual(navigation.page, .home)
        navigation.openPractice()
        let freshModel = recoveryModel(f.service, speech: f.speech)
        await freshModel.appear(); XCTAssertTrue(freshModel.isActive)
        XCTAssertFalse(freshModel.recoveryExitRequested); XCTAssertEqual(freshModel.session, f.model.session)
        XCTAssertEqual(f.speech.state, .failed(.stopTimedOut)); XCTAssertEqual(f.provider.calls.count, 1)
        XCTAssertEqual(exits, 1); freshModel.leave(); try await close(f)
    }
    func testRecoverySubmitAdvanceAndHomeDoNotResetBlockedChannel() async throws {
        let f = try await fixture(); await recoveryFailure(f)
        f.model.input = "wrong"; await f.model.submit(); await f.model.next()
        XCTAssertEqual(f.model.session?.currentPosition, 1); XCTAssertEqual(f.model.session?.answers.count, 1)
        f.model.leave(); await f.model.appear(); f.clock.advance(120)
        XCTAssertTrue(f.model.isActive); XCTAssertTrue(f.speech.isChannelOccupied)
        XCTAssertEqual(f.provider.calls.count, 1); XCTAssertTrue(f.model.canRequestSpeechRecoveryExit)
        try await close(f)
    }
    func testRecoveryReopenPreservesAnsweringFeedbackV1V2AndAllTables() async throws {
        for version in [1, 2] {
            for (feedback, correct) in [(false, false), (true, false), (true, true)] {
                let f = try await fixture(sentence: "Synthetic {word} content.", words: ["apple", "window", "paper"])
                try await f.service.close()
                let seed = try LearningStore(databaseURL: f.url, allowCreation: false)
                try await seed.recoverySeedSession(version: version)
                try await seed.close(); _ = await f.service.inspect()
                await f.model.start()
                f.model.input = "wrong"; await f.model.submit(); await f.model.next()
                if feedback {
                    f.model.input = correct ? try XCTUnwrap(f.model.session?.currentQuestion?.spelling) : "wrong again"
                    await f.model.submit(); XCTAssertEqual(f.model.session?.feedback?.correct, correct)
                }
                let frozen = try XCTUnwrap(f.model.session)
                let edits = try LearningStore(databaseURL: f.url, allowCreation: false)
                _ = try await edits.addWord("newsyntheticword")
                let source = SourceRecord(kind: "test", name: "Recovery newer content")
                try await edits.saveSource(source)
                for question in frozen.questions {
                    _ = try await edits.appendContent(wordID: question.wordID,
                        sentence: ContentField("New synthetic revision.", sourceID: source.id))
                }
                try await edits.close()
                f.model.playSpeech(feedback ? .word : .answering); f.clock.advance(0)
                f.model.playSpeech(feedback ? .word : .answering); f.clock.advance(2)
                XCTAssertEqual(f.speech.state, .failed(.stopTimedOut))
                let saved = try XCTUnwrap(f.model.session), before = try recoveryTables(f.url)
                XCTAssertEqual(saved.answerVersion, version)
                XCTAssertTrue(saved.questions.allSatisfy { $0.contentID != nil })
                f.model.input = "unsaved draft"; var exits = 0
                XCTAssertTrue(f.model.requestSpeechRecoveryExit { exits += 1 }); XCTAssertEqual(exits, 1)
                try await f.service.close()
                let service = StartupService(databaseURL: f.url); _ = await service.inspect()
                let provider = HostProvider(), clock = HostClock(), speech = SpeechController(provider: provider, clock: clock)
                let model = recoveryModel(service, speech: speech); await model.appear(); clock.advance(0)
                XCTAssertEqual(model.session, saved) // Includes ordered questions/contentID/expectedKey, answers and scoring.
                XCTAssertEqual(model.session?.questions, frozen.questions)
                XCTAssertEqual(model.input, ""); XCTAssertFalse(model.recoveryExitRequested)
                XCTAssertEqual(provider.calls.count, feedback ? 0 : 1)
                await model.appear(); clock.advance(0); XCTAssertEqual(provider.calls.count, feedback ? 0 : 1)
                XCTAssertEqual(try recoveryTables(f.url), before) // Includes words streak/group, all events and data_revision.
                model.leave(); try await service.close()
            }
        }
    }
    func testRecoveryCommitOutcomeBecomesAuthoritativeOnReopen() async throws {
        for committed in [false, true] {
            let f = try await fixture(); let writer = try LearningStore(databaseURL: f.url, allowCreation: false)
            let model = recoveryModel(f.service, speech: f.speech) { session, position, submission, input in
                _ = try await writer.submit(sessionID: session, position: position, submissionID: submission,
                    rawInput: input, fault: committed ? nil : .beforeCommit)
                // The real submit has COMMITted; simulate failure of the subsequent snapshot read.
                throw DatabaseError.closed
            }
            await model.start(); f.clock.advance(0); model.playSpeech(.answering); f.clock.advance(2)
            let original = try XCTUnwrap(model.session), before = try recoveryTables(f.url)
            model.input = "wrong"; await model.submit()
            XCTAssertNotNil(model.error); XCTAssertEqual(model.session, original)
            let authoritativeValue = try await writer.startOrResume()
            XCTAssertEqual(authoritativeValue.answers.count, committed ? 1 : 0)
            XCTAssertEqual(authoritativeValue.phase, committed ? .feedback : .answering)
            if !committed { XCTAssertEqual(try recoveryTables(f.url), before) }
            let after = try recoveryTables(f.url)
            XCTAssertTrue(model.requestSpeechRecoveryExit {})
            try await writer.close(); try await f.service.close()
            let service = StartupService(databaseURL: f.url); _ = await service.inspect()
            let provider = HostProvider(), clock = HostClock(), speech = SpeechController(provider: provider, clock: clock)
            let reopened = recoveryModel(service, speech: speech); await reopened.start(); clock.advance(0)
            XCTAssertEqual(reopened.session, authoritativeValue); XCTAssertEqual(try recoveryTables(f.url), after)
            XCTAssertEqual(provider.calls.count, committed ? 0 : 1)
            reopened.leave(); try await service.close()
        }
    }

    func testPrepareManualSpeechFixture() async throws {
        let f = try await fixture(sentence: "Please write the word {word} on the board.", words: ["apple", "window", "read", "lead", "record"])
        try await close(f)
        let store = try LearningStore(databaseURL: f.url, allowCreation: false)
        _ = try await store.addWord("queue") // Deliberately no sentence for manual acceptance.
        try await store.close()
        print("B3_4C_MANUAL_ROOT=\(f.url.deletingLastPathComponent().deletingLastPathComponent().path)")
    }
}

private struct SilentDictionary: DictionaryDefinitionProvider {
    func definition(for correctSpelling: String) throws -> String? { nil }
}
private struct HeldDictionary: DictionaryWorkExecutor {
    func execute(_ work: @escaping @Sendable () -> Void) {}
}

@MainActor private final class HostDictionaryClock: DictionaryClock, DictionaryDeadline {
    func cancel() {}
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> any DictionaryDeadline {
        // Speech-only fixtures use deterministic dictionary timeout/word-only fallback.
        action(); return self
    }
}

// Only this test file can seed new historical-format sessions; no production migration changes.
extension LearningStore {
    fileprivate func recoverySeedSession(version: Int) throws {
        let words = try allWords(), id = UUID().uuidString
        try db.transaction {
            try db.execute("INSERT INTO sessions(id,phase,item_count,current_position,rule_version,answer_version,created_at,updated_at) VALUES(?,'answering',?,0,1,?,1,1)", [.text(id), .integer(Int64(words.count)), .integer(Int64(version))])
            for (position, word) in words.enumerated() {
                let content = try db.rows("SELECT id FROM word_content WHERE word_id=? ORDER BY revision DESC LIMIT 1", [.text(word.id)]).first?.text("id")
                try db.execute("INSERT INTO session_items(session_id,position,word_id,spelling_snapshot,expected_key,group_at_selection,content_id) VALUES(?,?,?,?,?,?,?)", [.text(id), .integer(Int64(position)), .text(word.id), .text(word.spelling), .text(word.key), .text(word.state.group.rawValue), .optional(content)])
            }
        }
    }
}
private actor RecoverySubmissionGate {
    private var waiter: CheckedContinuation<Void, Never>?
    func hold(entered: XCTestExpectation) async {
        await withCheckedContinuation { continuation in waiter = continuation; entered.fulfill() }
    }
    func release() { waiter?.resume(); waiter = nil }
}
