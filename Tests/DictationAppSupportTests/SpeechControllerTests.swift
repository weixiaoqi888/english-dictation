import XCTest
@testable import DictationAppSupport

@MainActor private final class ManualSpeechClock: SpeechClock {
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

@MainActor private final class ControllerProvider: SpeechProvider {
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

@MainActor private struct SpeechFixture {
    let clock = ManualSpeechClock()
    let provider = ControllerProvider()
    let context = SpeechLearningContext(scopeID: UUID(), sessionID: UUID(), position: 0, contentID: UUID())
    let controller: SpeechController
    init() {
        controller = SpeechController(provider: provider, clock: clock)
        controller.setContext(context)
    }
    func words(_ word: String = "sample") throws -> SpeechPlaybackPlan { try .feedbackWord(word) }
    func play(_ plan: SpeechPlaybackPlan) {
        XCTAssertTrue(controller.play(plan, context: context))
        clock.advance(0)
    }
}

@MainActor private final class ControllerSilentEngine: SpeechEngine {
    var calls: [(UUID, @MainActor @Sendable (UUID, SpeechEngineEvent) -> Void)] = []
    var stops = 0
    func voices() -> [SpeechVoice] {
        [SpeechVoice(identifier: SystemSpeechVoicePolicy.preferredIdentifier,
                     name: "Synthetic", language: "en-US", quality: 1, traits: 0)]
    }
    func start(token: UUID, text: String, voice: SpeechVoice,
               event: @escaping @MainActor @Sendable (UUID, SpeechEngineEvent) -> Void) throws {
        calls.append((token, event))
    }
    func stop() -> Bool { stops += 1; return true }
    func finish(_ index: Int) { calls[index].1(calls[index].0, .finished) }
}

@MainActor final class SpeechControllerTests: XCTestCase {
    private func verify(_ plan: SpeechPlaybackPlan, texts: [String], gaps: [Double]) {
        let f = SpeechFixture()
        f.play(plan)
        for index in texts.indices {
            XCTAssertEqual(f.provider.calls.count, index + 1)
            XCTAssertEqual(f.provider.calls[index].text, texts[index])
            f.provider.startEvent()
            XCTAssertEqual(f.controller.state, .speaking(index: index))
            f.provider.finish()
            if index < gaps.count {
                XCTAssertEqual(f.controller.state, .waiting(nextIndex: index + 1))
                f.clock.advance(gaps[index] - 0.1)
                XCTAssertEqual(f.provider.calls.count, index + 1)
                f.clock.advance(0.1 + 0.000001)
            }
        }
        XCTAssertEqual(f.controller.state, .finished)
        XCTAssertFalse(f.controller.isChannelOccupied)
        XCTAssertEqual(f.clock.entries.filter { $0.seconds == 1 || $0.seconds == 1.2 }.map(\.seconds), gaps)
        XCTAssertTrue(f.clock.entries.allSatisfy { $0.cancelled || $0.fired })
        f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, texts.count)
        XCTAssertEqual(f.provider.overlapAttempts, 0)
    }

    func testAnsweringSentenceThenThreeWordsAndGaps() async throws {
        verify(try .answering(word: "sample", validSentence: "A synthetic sample."),
               texts: ["A synthetic sample.", "sample", "sample", "sample"], gaps: [1, 1.2, 1.2])
    }
    func testAnsweringWithoutSentenceThreeWords() async throws {
        verify(try .answering(word: "sample", validSentence: nil), texts: Array(repeating: "sample", count: 3), gaps: [1.2, 1.2])
    }
    func testFeedbackWordThreeWords() async throws {
        verify(try .feedbackWord("sample"), texts: Array(repeating: "sample", count: 3), gaps: [1.2, 1.2])
    }
    func testFeedbackSentenceOnceWithoutTrailingWait() async throws {
        verify(try .feedbackSentence("A synthetic sample."), texts: ["A synthetic sample."], gaps: [])
    }
    func testEmptyFieldsAndMissingSentence() async throws {
        XCTAssertThrowsError(try SpeechPlaybackPlan.feedbackWord(" \n"))
        XCTAssertThrowsError(try SpeechPlaybackPlan.answering(word: "", validSentence: "A synthetic sentence."))
        XCTAssertThrowsError(try SpeechPlaybackPlan.feedbackSentence(nil))
        XCTAssertThrowsError(try SpeechPlaybackPlan.feedbackSentence(" \n"))
        XCTAssertEqual(try SpeechPlaybackPlan.answering(word: "sample", validSentence: " ").segments.count, 3)
    }
    func testCancelBeforeScheduledPreparationStarts() async throws {
        let f = SpeechFixture()
        f.controller.play(try f.words(), context: f.context)
        let old = try XCTUnwrap(f.clock.entries.first)
        f.controller.cancel(); old.fireDespiteCancellation(); f.clock.advance(0)
        XCTAssertEqual(f.controller.state, .cancelled)
        XCTAssertTrue(f.provider.calls.isEmpty)
    }
    func testCancelDuringPreparationBeforeStartedEvent() async throws {
        let f = SpeechFixture(); f.play(try f.words())
        XCTAssertEqual(f.controller.state, .preparing)
        f.controller.cancel()
        XCTAssertEqual(f.controller.state, .stopping)
        f.provider.cancelEvent()
        XCTAssertEqual(f.controller.state, .cancelled)
        XCTAssertFalse(f.controller.isChannelOccupied)
    }
    func testCancelDuringSpeakingRetainsChannelUntilConfirmed() async throws {
        let f = SpeechFixture(); f.play(try f.words()); f.provider.startEvent()
        f.controller.cancel()
        XCTAssertTrue(f.controller.isChannelOccupied)
        XCTAssertEqual(f.provider.stops.count, 1)
        f.provider.cancelEvent(); f.clock.advance(120)
        XCTAssertEqual(f.controller.state, .cancelled)
        XCTAssertEqual(f.provider.calls.count, 1)
    }
    func testCancelDuringGapRejectsCancelledClockCallback() async throws {
        let f = SpeechFixture(); f.play(try f.words()); f.provider.finish()
        let gap = try XCTUnwrap(f.clock.entries.last)
        f.controller.cancel(); gap.fireDespiteCancellation(); f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, 1)
        XCTAssertTrue(f.provider.stops.isEmpty)
        XCTAssertEqual(f.controller.state, .cancelled)
    }
    func testReplayDuringPreparationStartsOnlyLatest() async throws {
        let f = SpeechFixture()
        f.controller.play(try f.words("old"), context: f.context)
        let old = try XCTUnwrap(f.clock.entries.first)
        f.controller.play(try f.words("new"), context: f.context)
        old.fireDespiteCancellation(); f.clock.advance(0)
        XCTAssertEqual(f.provider.calls.map(\.text), ["new"])
    }
    func testRapidReplayKeepsLatestAndDoesNotExtendStopDeadline() async throws {
        let f = SpeechFixture(); f.play(try f.words("old"))
        for index in 0..<20 { f.controller.play(try f.words("new\(index)"), context: f.context) }
        XCTAssertEqual(f.provider.stops.count, 1)
        XCTAssertEqual(f.clock.entries.filter { $0.seconds == 2 }.count, 1)
        XCTAssertEqual(f.provider.calls.count, 1)
        f.provider.cancelEvent(); f.clock.advance(0)
        XCTAssertEqual(f.provider.calls.map(\.text), ["old", "new19"])
        XCTAssertEqual(f.provider.overlapAttempts, 0)
    }
    func testReplayDuringGapInvalidatesOldGenerationTimer() async throws {
        let f = SpeechFixture(); f.play(try f.words("old")); f.provider.finish()
        let old = try XCTUnwrap(f.clock.entries.last)
        f.controller.play(try f.words("new"), context: f.context)
        old.fireDespiteCancellation(); f.clock.advance(0)
        XCTAssertEqual(f.provider.calls.map(\.text), ["old", "new"])
    }
    func testContextReplacementStillConsumesOldStopConfirmation() async throws {
        let f = SpeechFixture(); f.play(try f.words("old"))
        let new = SpeechLearningContext(scopeID: UUID(), sessionID: UUID(), position: 1, contentID: UUID())
        f.controller.setContext(new)
        XCTAssertFalse(f.controller.play(try f.words("stale"), context: f.context))
        XCTAssertTrue(f.controller.play(try f.words("new"), context: new))
        f.provider.finish(); f.clock.advance(0)
        XCTAssertEqual(f.provider.calls.map(\.text), ["old", "new"])
        f.provider.cancelEvent(call: 0)
        XCTAssertTrue(f.controller.isChannelOccupied)
    }
    func testScopePositionAndContentRevisionIndependentlyRejectStaleContext() async throws {
        let f = SpeechFixture(), c = SpeechLearningContext(scopeID: UUID(), sessionID: UUID(), position: 2, contentID: UUID())
        f.controller.setContext(c)
        let variants = [
            SpeechLearningContext(scopeID: UUID(), sessionID: c.sessionID, position: c.position, contentID: c.contentID),
            SpeechLearningContext(scopeID: c.scopeID, sessionID: UUID(), position: c.position, contentID: c.contentID),
            SpeechLearningContext(scopeID: c.scopeID, sessionID: c.sessionID, position: 3, contentID: c.contentID),
            SpeechLearningContext(scopeID: c.scopeID, sessionID: c.sessionID, position: c.position, contentID: UUID())
        ]
        for wrong in variants { XCTAssertFalse(f.controller.play(try f.words(), context: wrong)) }
        XCTAssertTrue(f.provider.calls.isEmpty)
    }
    func testLeaveAndReenterSameContextDoesNotResumeOldPlan() async throws {
        let f = SpeechFixture(); f.play(try f.words())
        f.controller.setContext(nil); f.controller.setContext(f.context)
        f.provider.finish(); f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, 1)
        XCTAssertEqual(f.controller.state, .cancelled)
    }
    func testTerminalBeforeStartedCompletesAndLateStartedIsIgnored() async throws {
        let f = SpeechFixture(); f.play(try .feedbackSentence("Synthetic sentence."))
        f.provider.finish(); f.provider.startEvent()
        XCTAssertEqual(f.controller.state, .finished)
        XCTAssertFalse(f.controller.isChannelOccupied)
    }
    func testDuplicateTerminalCannotSkipAWord() async throws {
        let f = SpeechFixture(); f.play(try f.words())
        f.provider.finish(); f.provider.finish(); f.provider.cancelEvent()
        f.clock.advance(1.2)
        XCTAssertEqual(f.provider.calls.count, 2)
        f.provider.finish(call: 0); f.provider.startEvent(call: 0)
        XCTAssertEqual(f.controller.state, .preparing)
        XCTAssertEqual(f.provider.calls.count, 2)
    }
    func testFinishThenCancelCancelsScheduledGap() async throws {
        let f = SpeechFixture(); f.play(try f.words()); f.provider.finish()
        f.controller.cancel(); f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, 1)
        XCTAssertEqual(f.controller.state, .cancelled)
    }
    func testCancelThenNaturalFinishDoesNotAdvanceOldPlan() async throws {
        let f = SpeechFixture(); f.play(try f.words()); f.controller.cancel()
        f.provider.finish(); f.clock.advance(120)
        XCTAssertEqual(f.provider.calls.count, 1)
        XCTAssertEqual(f.controller.state, .cancelled)
    }
    func testStopRejectedCannotReleaseChannel() async throws {
        let f = SpeechFixture(); f.play(try f.words())
        f.provider.stopResult = .requested(accepted: false)
        f.controller.play(try f.words("new"), context: f.context)
        f.clock.advance(1.9)
        XCTAssertEqual(f.provider.calls.count, 1)
        XCTAssertTrue(f.controller.isChannelOccupied)
        f.provider.finish(); f.clock.advance(0)
        XCTAssertEqual(f.provider.calls.count, 2)
    }
    func testNoMatchingStopResultStillRequiresTerminalConfirmation() async throws {
        let f = SpeechFixture(); f.play(try f.words())
        f.provider.stopResult = .noMatchingSegment
        f.controller.cancel(); f.clock.advance(2)
        XCTAssertEqual(f.controller.state, .failed(.stopTimedOut))
        XCTAssertTrue(f.controller.isChannelOccupied)
    }
    func testSynchronousStopConfirmationCanStartLatestWithoutStaleTimeout() async throws {
        let f = SpeechFixture(); f.play(try f.words("old"))
        f.provider.terminalInStop = true
        f.controller.play(try f.words("new"), context: f.context)
        let stopTimer = try XCTUnwrap(f.clock.entries.first { $0.seconds == 2 })
        f.clock.advance(0); stopTimer.fireDespiteCancellation()
        XCTAssertEqual(f.provider.calls.map(\.text), ["old", "new"])
        XCTAssertEqual(f.controller.state, .preparing)
    }
    func testStopTimeoutDiscardsPendingAndRejectsFurtherReplay() async throws {
        let f = SpeechFixture(); f.play(try f.words())
        f.controller.play(try f.words("pending"), context: f.context)
        f.clock.advance(2)
        XCTAssertEqual(f.controller.state, .failed(.stopTimedOut))
        XCTAssertFalse(f.controller.play(try f.words("late"), context: f.context))
        f.controller.cancel(); f.clock.advance(120)
        XCTAssertEqual(f.controller.state, .failed(.stopTimedOut))
        XCTAssertEqual(f.provider.calls.count, 1)
        XCTAssertEqual(f.provider.stops.count, 1)
    }
    func testLateStopTerminalOnlyReleasesThenExplicitReplayRecovers() async throws {
        let f = SpeechFixture(); f.play(try f.words("old"))
        f.controller.play(try f.words("discarded"), context: f.context); f.clock.advance(2)
        f.provider.cancelEvent(); f.clock.advance(0)
        XCTAssertFalse(f.controller.isChannelOccupied)
        XCTAssertEqual(f.controller.state, .failed(.stopTimedOut))
        XCTAssertEqual(f.provider.calls.count, 1)
        f.play(try f.words("explicit"))
        XCTAssertEqual(f.provider.calls.map(\.text), ["old", "explicit"])
    }
    func testHungPlaybackWithoutStartedHasBoundedFailure() async throws {
        let f = SpeechFixture(); f.play(try f.words())
        f.clock.advance(30)
        XCTAssertEqual(f.controller.state, .stopping)
        XCTAssertEqual(f.provider.stops.count, 1)
        XCTAssertFalse(f.controller.play(try f.words("no"), context: f.context))
        f.clock.advance(2)
        XCTAssertEqual(f.controller.state, .failed(.stopTimedOut))
        XCTAssertTrue(f.controller.isChannelOccupied)
        XCTAssertEqual(f.provider.calls.count, 1)
    }
    func testPlaybackTimeoutConfirmedStopNeverResumesExpiredPlan() async throws {
        let f = SpeechFixture(); f.play(try f.words()); f.provider.startEvent()
        f.clock.advance(30); f.provider.finish(); f.clock.advance(120)
        XCTAssertEqual(f.controller.state, .failed(.segmentTimedOut))
        XCTAssertFalse(f.controller.isChannelOccupied)
        XCTAssertEqual(f.provider.calls.count, 1)
    }
    func testFinishWinsAgainstCancelledPlaybackDeadline() async throws {
        let f = SpeechFixture(); f.play(try f.words()); let deadline = try XCTUnwrap(f.clock.entries.last)
        f.provider.finish(); deadline.fireDespiteCancellation()
        XCTAssertEqual(f.controller.state, .waiting(nextIndex: 1))
        XCTAssertTrue(f.provider.stops.isEmpty)
        f.clock.advance(1.2)
        deadline.fireDespiteCancellation()
        XCTAssertEqual(f.provider.calls.count, 2)
        XCTAssertTrue(f.provider.stops.isEmpty)
    }
    func testTimeoutWinsAgainstLateFinish() async throws {
        let f = SpeechFixture(); f.play(try f.words()); f.clock.advance(30)
        f.provider.finish(); f.clock.advance(0)
        XCTAssertEqual(f.controller.state, .failed(.segmentTimedOut))
        XCTAssertEqual(f.provider.calls.count, 1)
    }
    func testUnavailableNeverCallsSpeak() async throws {
        let f = SpeechFixture(); f.provider.available = false
        f.play(try f.words())
        XCTAssertEqual(f.controller.state, .unavailable)
        XCTAssertTrue(f.provider.calls.isEmpty)
    }
    func testStartFailureAndResourceDisappearanceAreDistinct() async throws {
        for error in [SpeechProviderError.startRejected, .unavailable, .busy] {
            let f = SpeechFixture(); f.provider.startError = error
            f.play(try f.words()); f.clock.advance(120)
            let expected: SpeechControllerState = error == .unavailable ? .unavailable :
                (error == .busy ? .failed(.channelOccupied) : .failed(.startRejected))
            XCTAssertEqual(f.controller.state, expected)
            XCTAssertFalse(f.controller.isChannelOccupied)
            XCTAssertTrue(f.provider.stops.isEmpty)
        }
    }
    func testUnknownStartErrorDoesNotExposeText() async throws {
        let f = SpeechFixture(); f.provider.startError = NSError(domain: "sensitive-synthetic-text", code: 1)
        f.play(try f.words())
        XCTAssertEqual(f.controller.state, .failed(.startRejected))
    }
    func testUnsolicitedCancellationDoesNotAdvance() async throws {
        let f = SpeechFixture(); f.play(try f.words()); f.provider.cancelEvent(); f.clock.advance(120)
        XCTAssertEqual(f.controller.state, .failed(.interrupted))
        XCTAssertEqual(f.provider.calls.count, 1)
    }
    func testForeignOccupiedChannelIsNotStoppedOrUsed() async throws {
        let f = SpeechFixture(); f.provider.activeSegmentID = UUID()
        XCTAssertFalse(f.controller.play(try f.words(), context: f.context))
        XCTAssertEqual(f.controller.state, .failed(.channelOccupied))
        f.controller.cancel()
        XCTAssertTrue(f.provider.calls.isEmpty)
        XCTAssertTrue(f.provider.stops.isEmpty)
    }
    func testProviderStillOccupiedAtTerminalCannotStartNext() async throws {
        let f = SpeechFixture(); f.play(try f.words()); f.provider.finish(release: false)
        f.clock.advance(120)
        XCTAssertEqual(f.controller.state, .failed(.channelOccupied))
        XCTAssertTrue(f.controller.isChannelOccupied)
        XCTAssertEqual(f.provider.calls.count, 1)
    }
    func testSynchronousFinishDuringSpeakDoesNotOverwriteFinishedState() async throws {
        let f = SpeechFixture(); f.provider.finishInStart = true
        f.play(try .feedbackSentence("Synthetic sentence."))
        f.clock.advance(120)
        XCTAssertEqual(f.controller.state, .finished)
        XCTAssertFalse(f.controller.isChannelOccupied)
        XCTAssertEqual(f.provider.calls.count, 1)
    }
    func testWrongEventIDCannotReleaseOwnedSegment() async throws {
        let f = SpeechFixture(); f.play(try f.words())
        f.provider.calls[0].event(.finished(UUID()))
        XCTAssertTrue(f.controller.isChannelOccupied)
        XCTAssertEqual(f.controller.state, .preparing)
    }
    func testSameContextAssignmentDoesNotRestartPlayback() async throws {
        let f = SpeechFixture(); f.play(try f.words()); f.provider.startEvent()
        f.controller.setContext(f.context)
        XCTAssertEqual(f.controller.state, .speaking(index: 0))
        XCTAssertEqual(f.provider.calls.count, 1)
        XCTAssertTrue(f.provider.stops.isEmpty)
    }
    func testAcceptedProviderInteroperatesWithoutCallingSystemAudio() async throws {
        let engine = ControllerSilentEngine(), clock = ManualSpeechClock()
        let provider = SystemSpeechProvider(engine: engine)
        let controller = SpeechController(provider: provider, clock: clock)
        let context = SpeechLearningContext(scopeID: UUID(), sessionID: UUID(), position: 0, contentID: nil)
        controller.setContext(context)
        controller.play(try .feedbackWord("old"), context: context); clock.advance(0)
        controller.play(try .feedbackWord("new"), context: context)
        XCTAssertNotNil(provider.activeSegmentID)
        XCTAssertEqual(engine.calls.count, 1)
        XCTAssertEqual(engine.stops, 1)
        engine.finish(0); clock.advance(0)
        XCTAssertEqual(engine.calls.count, 2)
        engine.finish(0)
        XCTAssertNotNil(provider.activeSegmentID)
        XCTAssertEqual(controller.state, .preparing)
        controller.cancel(); engine.finish(1)
        XCTAssertEqual(controller.state, .cancelled)
        XCTAssertNil(provider.activeSegmentID)
    }
    func testSystemClockEnqueuesAndHonorsImmediateCancellationWithoutAudio() async {
        let clock = SystemSpeechClock()
        var cancelledActionRan = false
        let cancelled = clock.schedule(after: 0) { cancelledActionRan = true }
        cancelled.cancel()
        await withCheckedContinuation { continuation in
            _ = clock.schedule(after: 0) {
                XCTAssertTrue(Thread.isMainThread)
                continuation.resume()
            }
        }
        XCTAssertFalse(cancelledActionRan)
    }
}
