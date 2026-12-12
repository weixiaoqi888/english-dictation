import XCTest
import Foundation
import SwiftUI
import AppKit
import DictationImport
import DictationDomain
@testable import DictationPersistence
@testable import DictationAppSupport

private final class ExampleWork: DictionaryWorkExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var work: (@Sendable () -> Void)?
    func execute(_ work: @escaping @Sendable () -> Void) { lock.withLock { self.work = work } }
    func finish() { let action = lock.withLock { let w = work; work = nil; return w }; action?() }
}
private struct ExampleDefinition: DictionaryDefinitionProvider {
    let text: String?
    func definition(for correctSpelling: String) throws -> String? { text }
}
@MainActor private final class ExampleTimer: DictionaryClock, DictionaryDeadline {
    var action: (@MainActor @Sendable () -> Void)?
    func cancel() { action = nil }
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> any DictionaryDeadline {
        XCTAssertEqual(seconds, 2); self.action = action; return self
    }
    func expire() { let a = action; action = nil; a?() }
}
@MainActor private final class ExampleSpeechClock: SpeechClock {
    final class Entry: SpeechScheduledAction {
        let due: Double
        let action: @MainActor @Sendable () -> Void
        var cancelled = false
        init(_ due: Double, _ action: @escaping @MainActor @Sendable () -> Void) { self.due = due; self.action = action }
        func cancel() { cancelled = true }
    }
    var now = 0.0
    var entries: [Entry] = []
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> any SpeechScheduledAction {
        let e = Entry(now + seconds, action); entries.append(e); return e
    }
    func advance(_ seconds: Double) {
        let end = now + seconds
        while let e = entries.filter({ !$0.cancelled && $0.due <= end }).min(by: { $0.due < $1.due }) {
            e.cancelled = true; now = e.due; e.action()
        }
        now = end
    }
}
@MainActor private final class ExampleSpeech: SpeechProvider {
    var activeSegmentID: UUID?
    var texts: [String] = []
    var events: [(UUID, @MainActor @Sendable (SpeechSegmentEvent) -> Void)] = []
    func availability() -> SpeechAvailability {
        .available(SpeechVoice(identifier: SystemSpeechVoicePolicy.preferredIdentifier, name: "Synthetic", language: "en-US", quality: 1, traits: 0))
    }
    func speak(segmentID: UUID, text: String, onEvent: @escaping @MainActor @Sendable (SpeechSegmentEvent) -> Void) throws {
        XCTAssertNil(activeSegmentID); activeSegmentID = segmentID; texts.append(text); events.append((segmentID, onEvent))
    }
    func stop(segmentID: UUID) -> SpeechStopResult {
        if let event = events.last, event.0 == segmentID { activeSegmentID = nil; event.1(.cancelled(segmentID)) }
        return .requested(accepted: true)
    }
    func start() { if let e = events.last { e.1(.started(e.0)) } }
    func finish() { if let e = events.last { activeSegmentID = nil; e.1(.finished(e.0)) } }
}

@MainActor final class PracticeExampleTests: XCTestCase {
    private let definition = "shadow noun ▸ a shadow on the wall 墙上的影子 ▸ the tree cast a shadow on the wall 树在墙上投下影子 ▸ she saw a shadow 她看到影子"
    private func service(_ words: [String] = ["shadow"]) async throws -> StartupService {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        guard root.path == root.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let csv = Data(("word\n" + words.joined(separator: "\n") + "\n").utf8)
        try csv.write(to: folder.appendingPathComponent("words-only.csv"))
        let service = StartupService(databaseURL: folder.appendingPathComponent("library/learning.sqlite"))
        _ = await service.createConfirmedLibrary()
        let preview = try await service.bindImportPreview(ImportValidator.prepare(csv))
        let rows = Set(preview.filePreview.rows.filter { $0.candidate != nil }.map(\.recordNumber))
        let request = try preview.review(requestID: UUID().uuidString, selected: rows, acknowledged: rows)
        let result = try await service.confirmImport(request)
        XCTAssertEqual(result.insertedCount, words.count)
        return service
    }
    private func drain() async { for _ in 0..<50 { await Task.yield() } }
    private func complete(_ provider: ExampleSpeech, _ clock: ExampleSpeechClock) {
        clock.advance(0)
        for _ in 0..<4 where provider.activeSegmentID != nil { provider.start(); provider.finish(); clock.advance(1.2) }
    }
    private func dictionary(_ text: String?) -> (DictionaryLookupController, ExampleWork, ExampleTimer) {
        let work = ExampleWork(), timer = ExampleTimer()
        return (DictionaryLookupController(slot: DictionaryQuerySlot(provider: ExampleDefinition(text: text), executor: work), clock: timer), work, timer)
    }
    func testFirstLowercaseClauseWithoutPunctuationAndTranslation() {
        let e = DictionaryExampleExtractor.first(in: definition, target: "SHADOW")
        XCTAssertEqual(e?.sentence, "the tree cast a shadow on the wall")
        XCTAssertEqual(e?.translation, "树在墙上投下影子")
    }
    func testFragmentsPlaceholdersAndWrongWordAreRejected() {
        for text in ["▸ in the shadows 阴影里", "▸ five o'clock shadow 胡子茬", "▸ to be in sb's shadow 影子里", "▸ she saw a shadowy figure", "▸ a shadow on the wall", "definition she saw a shadow", "▸ she saw … a shadow"] {
            XCTAssertNil(DictionaryExampleExtractor.first(in: text, target: "shadow"), text)
        }
        XCTAssertEqual(DictionaryExampleExtractor.first(in: "▸ it is a piece of cake 这是小菜一碟", target: "a piece of cake")?.sentence, "it is a piece of cake")
        XCTAssertNil(DictionaryExampleExtractor.first(in: "▸ she saw a shadow", target: ""))
    }
    func testWordOnlyCSVQueryPlanFeedbackAndIndependentReplays() async throws {
        let service = try await service(), (dictionary, work, _) = dictionary(definition)
        let provider = ExampleSpeech(), clock = ExampleSpeechClock()
        let speech = SpeechController(provider: provider, clock: clock)
        let model = PracticeModel(service: service, dictionary: dictionary, speech: speech)
        await model.start(); XCTAssertTrue(model.preparingExample); XCTAssertFalse(model.busy)
        XCTAssertNil(model.content?.sentence); XCTAssertTrue(provider.texts.isEmpty)
        work.finish(); await drain(); let sentence = try XCTUnwrap(model.validSpeechSentence)
        XCTAssertFalse(model.exampleStarted); clock.advance(0); XCTAssertFalse(model.exampleStarted)
        provider.start(); XCTAssertTrue(model.exampleStarted); complete(provider, clock)
        XCTAssertEqual(provider.texts, [sentence, "shadow", "shadow", "shadow"])
        model.playSpeech(.answering); complete(provider, clock)
        XCTAssertEqual(Array(provider.texts.suffix(4)), [sentence, "shadow", "shadow", "shadow"])
        model.input = "xyz"; await model.submit(); clock.advance(120)
        XCTAssertEqual(model.session?.phase, .feedback); XCTAssertEqual(provider.texts.count, 8)
        XCTAssertEqual(model.validSpeechSentence, sentence); XCTAssertEqual(model.exampleTranslation, "树在墙上投下影子")
        XCTAssertTrue(model.exampleStarted); XCTAssertEqual(dictionary.text, definition)
        model.playSpeech(.sentence); complete(provider, clock); XCTAssertEqual(provider.texts.count, 9)
        XCTAssertEqual(provider.texts.last, sentence)
        model.playSpeech(.word); complete(provider, clock); XCTAssertEqual(Array(provider.texts.suffix(3)), ["shadow", "shadow", "shadow"])
        XCTAssertEqual(model.session?.answers.count, 1)
        model.leave()
        let fresh = PracticeModel(service: service, dictionary: dictionary, speech: speech)
        await fresh.start(); XCTAssertEqual(fresh.validSpeechSentence, sentence); XCTAssertTrue(fresh.exampleStarted)
        clock.advance(120); XCTAssertEqual(provider.texts.count, 12, "Feedback restore must stay silent")
        fresh.leave(); try await service.close()
    }
    func testTimeoutFreezesFallbackAndLateDictionaryCannotInsertSpeech() async throws {
        let service = try await service(), (dictionary, work, timer) = dictionary(definition)
        let provider = ExampleSpeech(), clock = ExampleSpeechClock()
        let model = PracticeModel(service: service, dictionary: dictionary, speech: SpeechController(provider: provider, clock: clock))
        await model.start(); timer.expire(); complete(provider, clock)
        XCTAssertEqual(dictionary.state, .timedOut); XCTAssertNil(model.validSpeechSentence)
        work.finish(); await drain(); XCTAssertNil(model.validSpeechSentence); XCTAssertEqual(provider.texts.count, 3)
        model.input = "xyz"; await model.submit(); work.finish(); await drain()
        XCTAssertNil(model.validSpeechSentence); XCTAssertEqual(dictionary.state, .available)
        XCTAssertEqual(provider.texts, ["shadow", "shadow", "shadow"])
        model.leave(); try await service.close()
    }
    func testMissingAndUnusableDefinitionsFallBack() async throws {
        for text in [nil, "▸ a shadow on the wall 墙上的影子"] as [String?] {
            let service = try await service(), (dictionary, work, _) = dictionary(text)
            let provider = ExampleSpeech(), clock = ExampleSpeechClock()
            let model = PracticeModel(service: service, dictionary: dictionary, speech: SpeechController(provider: provider, clock: clock))
            await model.start(); work.finish(); await drain(); complete(provider, clock)
            XCTAssertNil(model.validSpeechSentence); XCTAssertEqual(provider.texts, ["shadow", "shadow", "shadow"])
            model.leave(); try await service.close()
        }
    }
    func testEarlySubmitOrLeaveRejectsLateSelectionAndAutoPlay() async throws {
        for leave in [false, true] {
            let service = try await service(), (dictionary, work, _) = dictionary(definition)
            let provider = ExampleSpeech(), clock = ExampleSpeechClock()
            let model = PracticeModel(service: service, dictionary: dictionary, speech: SpeechController(provider: provider, clock: clock))
            await model.start()
            if leave { model.leave() } else { model.input = "xyz"; await model.submit() }
            work.finish(); await drain(); clock.advance(120)
            XCTAssertNil(model.validSpeechSentence); XCTAssertTrue(provider.texts.isEmpty)
            model.leave(); try await service.close()
        }
    }
    func testSelectedButNotStartedAndOldCallbackCannotClaimPlayback() async throws {
        let service = try await service(), (dictionary, work, _) = dictionary(definition)
        let provider = ExampleSpeech(), clock = ExampleSpeechClock()
        let model = PracticeModel(service: service, dictionary: dictionary, speech: SpeechController(provider: provider, clock: clock))
        await model.start(); work.finish(); await drain(); clock.advance(0)
        XCTAssertNotNil(model.validSpeechSentence); XCTAssertFalse(model.exampleStarted)
        let old = try XCTUnwrap(provider.events.last)
        model.input = "xyz"; await model.submit(); old.1(.started(old.0))
        XCTAssertFalse(model.exampleStarted)
        model.playSpeech(.word); clock.advance(0); provider.start(); XCTAssertFalse(model.exampleStarted)
        complete(provider, clock); model.playSpeech(.sentence); clock.advance(0); provider.start()
        XCTAssertTrue(model.exampleStarted)
        model.leave(); try await service.close()
    }
    func testCacheIsSessionBoundedAndCloseClearsIt() async throws {
        let service = try await service(), (dictionary, work, _) = dictionary(definition)
        let model = PracticeModel(service: service, dictionary: dictionary)
        await model.start(); work.finish(); await drain()
        let session = try XCTUnwrap(model.session)
        let key = PracticeExampleCache.Key(session: session.id, position: 0, content: session.currentQuestion?.contentID)
        XCTAssertNotNil(service.practiceExamples.value(for: key))
        model.leave(); try await service.close(); XCTAssertNil(service.practiceExamples.value(for: key))
    }
    func testMountedFeedbackRemovalDoesNotCancelNextQuestionLookup() async throws {
        let service = try await service(["shadow", "paper"])
        let (dictionary, work, _) = dictionary(definition + " ▸ she read the paper 她读报纸")
        let model = PracticeModel(service: service, dictionary: dictionary)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PracticeView(model: model, leave: {}))
        window.orderFront(nil)
        defer { window.close() }
        await model.start(); work.finish(); await drain()
        model.input = "xyz"; await model.submit()
        try await Task.sleep(for: .milliseconds(50))
        await model.next()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(model.preparingExample); XCTAssertEqual(dictionary.state, .loading)
        work.finish(); await drain()
        XCTAssertFalse(model.preparingExample); XCTAssertNotNil(model.validSpeechSentence)
        XCTAssertFalse(model.exampleStarted)
        model.leave(); try await service.close()
    }

    func testInstalledDictionaryWithWordOnlyCSV() async throws {
        guard ProcessInfo.processInfo.environment["VERIFY_LOCAL_DICTIONARY"] == "1" else {
            throw XCTSkip("Opt-in local Dictionary Services; synthetic CSV only, no audio")
        }
        for word in ["shadow", "apple", "paper", "zzqvsyntheticmissingword"] {
            let service = try await service([word]), dictionary = DictionaryLookupController()
            let provider = ExampleSpeech(), clock = ExampleSpeechClock()
            let model = PracticeModel(service: service, dictionary: dictionary, speech: SpeechController(provider: provider, clock: clock))
            await model.start()
            for _ in 0..<300 where model.preparingExample { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.preparingExample)
            if word == "shadow" { XCTAssertNotNil(model.validSpeechSentence); XCTAssertNotNil(model.exampleTranslation) }
            if word == "zzqvsyntheticmissingword" { XCTAssertNil(model.validSpeechSentence) }
            let chosen = model.validSpeechSentence
            complete(provider, clock)
            XCTAssertEqual(provider.texts, (chosen.map { [$0] } ?? []) + [word, word, word])
            model.input = "xyz"; await model.submit()
            XCTAssertEqual(model.validSpeechSentence, chosen)
            XCTAssertEqual(model.exampleStarted, chosen != nil)
            if let chosen { model.playSpeech(.sentence); complete(provider, clock); XCTAssertEqual(provider.texts.last, chosen) }
            model.playSpeech(.word); complete(provider, clock)
            XCTAssertEqual(Array(provider.texts.suffix(3)), [word, word, word])
            print("LOCAL_WORD_ONLY word=\(word) dictionary=\(dictionary.state) selected=\(chosen != nil) translation=\(model.exampleTranslation != nil) sequence_feedback_replay=PASS")
            model.leave(); try await service.close()
        }
    }
}
