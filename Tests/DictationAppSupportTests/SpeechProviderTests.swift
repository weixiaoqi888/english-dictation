import XCTest
import AVFoundation
@testable import DictationAppSupport

@MainActor private final class SilentSpeechEngine: SpeechEngine {
    struct Call {
        let token: UUID
        let text: String
        let voice: SpeechVoice
        let event: @MainActor @Sendable (UUID, SpeechEngineEvent) -> Void
    }
    var inventory = [SpeechProviderTests.voice()]
    var calls: [Call] = []
    var stopAccepted = true
    var stopCount = 0
    var startError: (any Error)?
    var terminalDuringStop: SpeechEngineEvent?
    func voices() -> [SpeechVoice] { inventory }
    func start(token: UUID, text: String, voice: SpeechVoice,
               event: @escaping @MainActor @Sendable (UUID, SpeechEngineEvent) -> Void) throws {
        if let startError { throw startError }
        calls.append(Call(token: token, text: text, voice: voice, event: event))
    }
    func stop() -> Bool {
        stopCount += 1
        if let terminalDuringStop { emit(terminalDuringStop) }
        return stopAccepted
    }
    func emit(_ event: SpeechEngineEvent, call: Int = 0) {
        calls[call].event(calls[call].token, event)
    }
}

@MainActor private final class SpeechEvents {
    var values: [SpeechSegmentEvent] = []
    func receive(_ event: SpeechSegmentEvent) { values.append(event) }
}

@MainActor final class SpeechProviderTests: XCTestCase {
    static func voice(_ id: String = SystemSpeechVoicePolicy.preferredIdentifier,
                      language: String = "en-US", traits: UInt = 0) -> SpeechVoice {
        SpeechVoice(identifier: id, name: "Synthetic voice", language: language, quality: 1, traits: traits)
    }
    private func fixture() -> (SystemSpeechProvider, SilentSpeechEngine, SpeechEvents) {
        let engine = SilentSpeechEngine()
        return (SystemSpeechProvider(engine: engine), engine, SpeechEvents())
    }
    private func start(_ provider: SystemSpeechProvider, _ events: SpeechEvents, id: UUID = UUID()) throws -> UUID {
        try provider.speak(segmentID: id, text: "Synthetic test only.") { events.receive($0) }
        return id
    }

    func testSamanthaPreferredRegardlessOfInventoryOrder() async {
        let other = Self.voice("com.apple.speech.synthesis.voice.Fred")
        XCTAssertEqual(SystemSpeechVoicePolicy.eligible([other, Self.voice()]).first, Self.voice())
    }

    func testKnownFallbackIsDeterministic() async {
        let fred = Self.voice("com.apple.speech.synthesis.voice.Fred")
        let kathy = Self.voice("com.apple.speech.synthesis.voice.Kathy")
        XCTAssertEqual(SystemSpeechVoicePolicy.eligible([kathy, fred]), [fred, kathy])
    }

    func testUnknownProviderAndApplePrefixAreNotTrusted() async {
        XCTAssertTrue(SystemSpeechVoicePolicy.eligible([
            Self.voice("org.thirdparty.Samantha"), Self.voice("com.apple.voice.unreviewed"),
            Self.voice(SystemSpeechVoicePolicy.preferredIdentifier + ".extension")
        ]).isEmpty)
    }

    func testLanguageNoveltyPersonalAndUnknownTraitsRejected() async {
        for candidate in [
            Self.voice(language: "en-GB"), Self.voice(traits: 1), Self.voice(traits: 2),
            Self.voice(traits: 128)
        ] {
            // Test each gate independently, without duplicate-ID rejection masking it.
            XCTAssertTrue(SystemSpeechVoicePolicy.eligible([candidate]).isEmpty)
        }
    }

    func testDuplicateIdentifiersFailClosed() async {
        XCTAssertTrue(SystemSpeechVoicePolicy.eligible([Self.voice(), Self.voice()]).isEmpty)
    }

    func testUnavailableDoesNotInvokeEngine() async {
        let (provider, engine, events) = fixture()
        engine.inventory = []
        XCTAssertEqual(provider.availability(), .unavailable)
        XCTAssertThrowsError(try start(provider, events)) { XCTAssertEqual($0 as? SpeechProviderError, .unavailable) }
        XCTAssertTrue(engine.calls.isEmpty)
        XCTAssertNil(provider.activeSegmentID)
    }

    func testEmptyInputDoesNotInvokeEngine() async {
        let (provider, engine, _) = fixture()
        XCTAssertThrowsError(try provider.speak(segmentID: UUID(), text: " \n") { _ in }) {
            XCTAssertEqual($0 as? SpeechProviderError, .emptyText)
        }
        XCTAssertTrue(engine.calls.isEmpty)
    }

    func testStartAndFinishCarrySegmentIdentity() async throws {
        let (provider, engine, events) = fixture()
        let id = try start(provider, events)
        XCTAssertEqual(provider.activeSegmentID, id)
        XCTAssertEqual(engine.calls.count, 1)
        engine.emit(.started); engine.emit(.finished)
        XCTAssertEqual(events.values, [.started(id), .finished(id)])
        XCTAssertNil(provider.activeSegmentID)
    }

    func testBusyNeverEnqueuesAnotherSegment() async throws {
        let (provider, engine, events) = fixture()
        _ = try start(provider, events)
        for _ in 0..<20 {
            XCTAssertThrowsError(try start(provider, events)) { XCTAssertEqual($0 as? SpeechProviderError, .busy) }
        }
        XCTAssertEqual(engine.calls.count, 1)
    }

    func testStopAcceptedDoesNotReleaseSlotOrLoseCancelEvent() async throws {
        let (provider, engine, events) = fixture()
        let id = try start(provider, events)
        XCTAssertEqual(provider.stop(segmentID: id), .requested(accepted: true))
        XCTAssertEqual(provider.activeSegmentID, id)
        XCTAssertTrue(events.values.isEmpty)
        XCTAssertThrowsError(try start(provider, events))
        engine.emit(.cancelled)
        XCTAssertEqual(events.values, [.cancelled(id)])
        XCTAssertNil(provider.activeSegmentID)
    }

    func testStopRejectedStillDeliversTerminalEvent() async throws {
        let (provider, engine, events) = fixture()
        let id = try start(provider, events)
        engine.stopAccepted = false
        XCTAssertEqual(provider.stop(segmentID: id), .requested(accepted: false))
        XCTAssertEqual(provider.activeSegmentID, id)
        engine.emit(.finished)
        XCTAssertEqual(events.values, [.finished(id)])
    }

    func testNaturalFinishAfterAcceptedStopRemainsFinish() async throws {
        let (provider, engine, events) = fixture()
        let id = try start(provider, events)
        _ = provider.stop(segmentID: id)
        engine.emit(.finished); engine.emit(.cancelled)
        XCTAssertEqual(events.values, [.finished(id)])
    }

    func testWrongSegmentStopDoesNotTouchEngine() async throws {
        let (provider, engine, events) = fixture()
        XCTAssertEqual(provider.stop(segmentID: UUID()), .noMatchingSegment)
        _ = try start(provider, events)
        XCTAssertEqual(provider.stop(segmentID: UUID()), .noMatchingSegment)
        XCTAssertEqual(engine.stopCount, 0)
    }

    func testDuplicateAndOutOfOrderEventsAreIgnoredAfterTerminal() async throws {
        let (provider, engine, events) = fixture()
        let id = try start(provider, events)
        engine.emit(.started); engine.emit(.started); engine.emit(.finished)
        engine.emit(.started); engine.emit(.finished); engine.emit(.cancelled)
        XCTAssertEqual(events.values, [.started(id), .finished(id)])
    }

    func testReusedPublicSegmentIDCannotAcceptOldInternalToken() async throws {
        let (provider, engine, events) = fixture()
        let id = try start(provider, events)
        engine.emit(.cancelled)
        _ = try start(provider, events, id: id)
        engine.emit(.finished, call: 0)
        XCTAssertEqual(provider.activeSegmentID, id)
        XCTAssertEqual(events.values, [.cancelled(id)])
        engine.emit(.finished, call: 1)
        XCTAssertEqual(events.values, [.cancelled(id), .finished(id)])
    }

    func testTerminalReentrancyDuringStopDoesNotEraseConfirmation() async throws {
        let (provider, engine, events) = fixture()
        let id = try start(provider, events)
        engine.terminalDuringStop = .cancelled
        XCTAssertEqual(provider.stop(segmentID: id), .requested(accepted: true))
        XCTAssertEqual(events.values, [.cancelled(id)])
        XCTAssertNil(provider.activeSegmentID)
    }

    func testStartFailureIsSanitizedAndReleasesReservation() async {
        let (provider, engine, events) = fixture()
        engine.startError = NSError(domain: "synthetic-sensitive-input", code: 1)
        XCTAssertThrowsError(try start(provider, events)) { XCTAssertEqual($0 as? SpeechProviderError, .startRejected) }
        XCTAssertNil(provider.activeSegmentID)
        XCTAssertTrue(events.values.isEmpty)
    }

    func testVoiceDisappearsBetweenInspectionAndStart() async {
        let (provider, engine, events) = fixture()
        XCTAssertEqual(provider.availability(), .available(Self.voice()))
        engine.inventory = []
        XCTAssertThrowsError(try start(provider, events)) { XCTAssertEqual($0 as? SpeechProviderError, .unavailable) }
        XCTAssertTrue(engine.calls.isEmpty)
    }

    func testAdapterRejectionIsObservableWithoutFalseTerminalEvent() async {
        let (provider, engine, events) = fixture()
        engine.startError = SpeechProviderError.unavailable
        XCTAssertThrowsError(try start(provider, events)) { XCTAssertEqual($0 as? SpeechProviderError, .unavailable) }
        XCTAssertNil(provider.activeSegmentID)
        XCTAssertTrue(events.values.isEmpty)
    }

    func testDelegateBridgeTransfersOnlyIdentityAndValueFromBackground() async {
        let utterance = AVSpeechUtterance(string: "Synthetic silent object.")
        let identity = ObjectIdentifier(utterance), token = UUID()
        await withCheckedContinuation { continuation in
            let bridge = SpeechDelegateBridge(utteranceID: identity, token: token) { received, event in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertEqual(received, token)
                if case .cancelled = event {} else { XCTFail("Unexpected event") }
                continuation.resume()
            }
            DispatchQueue.global().async { bridge.deliver(.cancelled, utteranceID: identity) }
        }
        withExtendedLifetime(utterance) {}
    }

    func testDelegateRejectsDifferentUtterance() async {
        let utterance = AVSpeechUtterance(string: "Synthetic one.")
        let other = AVSpeechUtterance(string: "Synthetic two.")
        var count = 0
        await withCheckedContinuation { continuation in
            let bridge = SpeechDelegateBridge(utteranceID: ObjectIdentifier(utterance), token: UUID()) { _, _ in
                count += 1
                continuation.resume()
            }
            bridge.deliver(.started, utteranceID: ObjectIdentifier(other))
            bridge.deliver(.finished, utteranceID: ObjectIdentifier(utterance))
        }
        XCTAssertEqual(count, 1)
    }

    func testPublicDelegateMethodsForwardAllThreeKindsWithoutAudio() async {
        let synth = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: "Synthetic silent callback fixture.")
        let identity = ObjectIdentifier(utterance)
        for expected in [SpeechEngineEvent.started, .finished, .cancelled] {
            await withCheckedContinuation { continuation in
                let bridge = SpeechDelegateBridge(utteranceID: identity, token: UUID()) { _, actual in
                    switch (expected, actual) {
                    case (.started, .started), (.finished, .finished), (.cancelled, .cancelled): break
                    default: XCTFail("Wrong delegate event mapping")
                    }
                    continuation.resume()
                }
                // Invoke delegate methods only, never speak/write/stop.
                switch expected {
                case .started: bridge.speechSynthesizer(synth, didStart: utterance)
                case .finished: bridge.speechSynthesizer(synth, didFinish: utterance)
                case .cancelled: bridge.speechSynthesizer(synth, didCancel: utterance)
                }
            }
        }
    }

    func testSystemInventoryAndUtteranceConstructionWithoutSpeaking() async throws {
        // Only enumeration and construction. Never call the real engine's start/stop or synth.speak.
        let engine = AVSystemSpeechEngine()
        let all = engine.voices()
        let eligible = SystemSpeechVoicePolicy.eligible(all)
        print("B3.4b1 inventory total=\(all.count) eligible=\(eligible.count) selected=\(eligible.first?.identifier ?? "unavailable") audioPlayed=false")
        guard let descriptor = eligible.first,
              let voice = AVSpeechSynthesisVoice(identifier: descriptor.identifier) else {
            throw XCTSkip("No allowlisted installed voice; unavailable is supported")
        }
        let utterance = AVSystemSpeechEngine.makeUtterance(text: "Synthetic silent construction.", voice: voice)
        XCTAssertEqual(utterance.voice?.identifier, descriptor.identifier)
        XCTAssertEqual(utterance.rate, AVSpeechUtteranceDefaultSpeechRate * 0.9)
        XCTAssertEqual(utterance.preUtteranceDelay, 0)
        XCTAssertEqual(utterance.postUtteranceDelay, 0)
    }
}
