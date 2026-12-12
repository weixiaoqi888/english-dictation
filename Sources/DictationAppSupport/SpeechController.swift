import Foundation
import Combine

public enum SpeechControllerFailure: Sendable, Equatable {
    case channelOccupied, startRejected, interrupted, segmentTimedOut, stopTimedOut
}

public enum SpeechControllerState: Sendable, Equatable {
    case idle, preparing, speaking(index: Int), waiting(nextIndex: Int), stopping
    case finished, cancelled, unavailable
    case failed(SpeechControllerFailure)
}

/// Independent in-memory scheduler. UI generation and physical segment ownership are separate.
@MainActor public final class SpeechController: ObservableObject {
    public static let shared = SpeechController(provider: SystemSpeechProvider.shared, clock: SystemSpeechClock())
    public static let segmentTimeout: TimeInterval = 30
    public static let stopTimeout: TimeInterval = 2

    @Published public private(set) var state: SpeechControllerState = .idle
    public private(set) var context: SpeechLearningContext?
    public var isChannelOccupied: Bool { lease != nil || provider.activeSegmentID != nil }

    private let provider: any SpeechProvider
    private let clock: any SpeechClock
    private struct Job {
        let generation: UUID
        let context: SpeechLearningContext
        let plan: SpeechPlaybackPlan
    }
    private struct Lease {
        let id: UUID
        let generation: UUID
        let context: SpeechLearningContext
        let index: Int
        var stopping = false
        var playbackExpired = false
        var stopExpired = false
    }
    private var job: Job?
    private var lease: Lease?
    private var afterStop: SpeechControllerState = .cancelled
    private var flow: (any SpeechScheduledAction)?
    private var flowToken: UUID?
    private var segmentDeadline: (any SpeechScheduledAction)?
    private var stopDeadline: (any SpeechScheduledAction)?

    public init(provider: any SpeechProvider, clock: any SpeechClock) {
        self.provider = provider; self.clock = clock
    }

    /// Call on leave/restoration/question change. Nil invalidates all host requests.
    public func setContext(_ context: SpeechLearningContext?) {
        guard self.context != context else { return }
        self.context = context
        cancel()
        if !isChannelOccupied { state = .idle }
    }

    /// False means stale context or occupied/blocked channel, not a learning failure.
    /// Latest request replaces the previous plan; a physical stop deadline is never extended.
    @discardableResult public func play(_ plan: SpeechPlaybackPlan, context: SpeechLearningContext) -> Bool {
        guard self.context == context else { return false }
        guard lease?.stopExpired != true, lease?.playbackExpired != true else { return false }
        guard lease != nil || provider.activeSegmentID == nil else {
            state = .failed(.channelOccupied); return false
        }
        clearFlow()
        job = Job(generation: UUID(), context: context, plan: plan)
        if lease != nil {
            beginStop()
        } else {
            enqueue(index: 0, after: 0)
        }
        return true
    }

    public func cancel() {
        job = nil
        clearFlow()
        afterStop = .cancelled
        if lease != nil {
            beginStop()
        } else {
            state = provider.activeSegmentID == nil ? .cancelled : .failed(.channelOccupied)
        }
    }

    private func clearFlow() {
        flowToken = nil; flow?.cancel(); flow = nil
    }

    private func enqueue(index: Int, after seconds: TimeInterval) {
        guard let job, job.context == context else { return }
        clearFlow()
        let token = UUID(), generation = job.generation
        flowToken = token
        flow = clock.schedule(after: seconds) { [weak self] in
            guard let self, self.flowToken == token, self.job?.generation == generation,
                  self.job?.context == self.context else { return }
            self.clearFlow()
            self.startSegment(index: index)
        }
        state = index == 0 ? .preparing : .waiting(nextIndex: index)
    }

    private func startSegment(index: Int) {
        guard let job, job.context == context else { return }
        guard lease == nil, provider.activeSegmentID == nil else {
            self.job = nil; state = .failed(.channelOccupied); return
        }
        guard case .available = provider.availability() else {
            self.job = nil; state = .unavailable; return
        }
        let id = UUID()
        lease = Lease(id: id, generation: job.generation, context: job.context, index: index)
        // Covers a silent service that never emits started as well as a hanging utterance.
        segmentDeadline = clock.schedule(after: Self.segmentTimeout) { [weak self] in
            guard let self, self.lease?.id == id, self.lease?.stopping == false else { return }
            self.lease?.playbackExpired = true
            self.job = nil; self.clearFlow()
            self.afterStop = .failed(.segmentTimedOut)
            self.beginStop()
        }
        state = .preparing
        do {
            try provider.speak(segmentID: id, text: job.plan.segments[index].text) { [weak self] event in
                self?.receive(event, expectedID: id)
            }
        } catch {
            // Provider contract: a throwing start has not accepted a segment.
            guard lease?.id == id else { return }
            lease = nil; self.job = nil
            segmentDeadline?.cancel(); segmentDeadline = nil
            if (error as? SpeechProviderError) == .unavailable { state = .unavailable }
            else if provider.activeSegmentID != nil || (error as? SpeechProviderError) == .busy {
                state = .failed(.channelOccupied)
            } else { state = .failed(.startRejected) }
        }
    }

    private func beginStop() {
        guard var lease else { return }
        guard !lease.stopExpired else { return }
        guard !lease.stopping else { return }
        lease.stopping = true; self.lease = lease
        segmentDeadline?.cancel(); segmentDeadline = nil
        let id = lease.id
        // Arm before calling stop: a mock or future provider can confirm synchronously.
        stopDeadline = clock.schedule(after: Self.stopTimeout) { [weak self] in
            guard let self, var current = self.lease, current.id == id,
                  current.stopping, !current.stopExpired else { return }
            current.stopExpired = true; self.lease = current
            self.job = nil; self.clearFlow()
            self.stopDeadline = nil
            self.state = .failed(.stopTimedOut)
        }
        state = .stopping
        // Neither true, false nor noMatchingSegment is a terminal event.
        // The retained lease and event handler remain authoritative for this segment.
        _ = provider.stop(segmentID: id)
    }

    private func receive(_ event: SpeechSegmentEvent, expectedID: UUID) {
        let eventID: UUID
        switch event {
        case .started(let id), .finished(let id), .cancelled(let id): eventID = id
        }
        guard eventID == expectedID, let lease, lease.id == expectedID else { return }
        switch event {
        case .started:
            guard !lease.stopping, job?.generation == lease.generation,
                  job?.context == lease.context, context == lease.context else { return }
            state = .speaking(index: lease.index)
            return
        case .finished, .cancelled: break
        }

        // Always consume terminal confirmation, even after UI cancellation/context replacement.
        self.lease = nil
        segmentDeadline?.cancel(); segmentDeadline = nil
        stopDeadline?.cancel(); stopDeadline = nil
        if lease.stopExpired {
            // Release only. The expired pending plan is never resurrected.
            return
        }
        if lease.playbackExpired {
            job = nil; state = .failed(.segmentTimedOut)
            return
        }
        guard provider.activeSegmentID == nil else {
            job = nil; clearFlow(); state = .failed(.channelOccupied); return
        }
        if lease.stopping {
            if let job, job.context == context { enqueue(index: 0, after: 0) }
            else { state = afterStop }
            return
        }
        guard let job, job.generation == lease.generation,
              job.context == lease.context, context == lease.context else { return }
        guard case .finished = event else {
            self.job = nil; state = .failed(.interrupted); return
        }
        let next = lease.index + 1
        if next == job.plan.segments.count {
            self.job = nil; state = .finished
        } else {
            enqueue(index: next, after: job.plan.segments[lease.index].delayAfter)
        }
    }
}
