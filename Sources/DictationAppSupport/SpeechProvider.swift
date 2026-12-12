import Foundation

public struct SpeechVoice: Sendable, Equatable {
    public let identifier: String
    public let name: String
    public let language: String
    public let quality: Int
    public let traits: UInt
}

/// Exact identifiers observed in the retained system inventory; not a prefix trust rule.
/// This is an application allowlist, not cryptographic provider attestation.
public enum SystemSpeechVoicePolicy {
    public static let preferredIdentifier = "com.apple.voice.compact.en-US.Samantha"
    static let allowedIdentifiers: Set<String> = [
        preferredIdentifier,
        "com.apple.speech.synthesis.voice.Fred",
        "com.apple.speech.synthesis.voice.Junior",
        "com.apple.speech.synthesis.voice.Kathy",
        "com.apple.speech.synthesis.voice.Ralph",
        "com.apple.eloquence.en-US.Eddy", "com.apple.eloquence.en-US.Flo",
        "com.apple.eloquence.en-US.Grandma", "com.apple.eloquence.en-US.Grandpa",
        "com.apple.eloquence.en-US.Reed", "com.apple.eloquence.en-US.Rocko",
        "com.apple.eloquence.en-US.Sandy", "com.apple.eloquence.en-US.Shelley"
    ]

    public static func eligible(_ voices: [SpeechVoice]) -> [SpeechVoice] {
        let counts = Dictionary(grouping: voices, by: \.identifier)
        return voices.filter {
            $0.language == "en-US" && $0.traits == 0 &&
            allowedIdentifiers.contains($0.identifier) && counts[$0.identifier]?.count == 1
        }.sorted {
            if $0.identifier == preferredIdentifier { return true }
            if $1.identifier == preferredIdentifier { return false }
            return $0.identifier < $1.identifier
        }
    }
}

public enum SpeechAvailability: Sendable, Equatable {
    case available(SpeechVoice)
    case unavailable
}

public enum SpeechProviderError: Error, Sendable, Equatable {
    case busy, emptyText, unavailable, startRejected
}

public enum SpeechSegmentEvent: Sendable, Equatable {
    case started(UUID)
    case finished(UUID)
    case cancelled(UUID)
}

public enum SpeechStopResult: Sendable, Equatable {
    case noMatchingSegment
    /// The API accepted the request; the segment remains occupied until a terminal event.
    case requested(accepted: Bool)
}

@MainActor public protocol SpeechProvider: AnyObject {
    var activeSegmentID: UUID? { get }
    func availability() -> SpeechAvailability
    /// Synchronous rejection means no segment was accepted and no event is promised.
    /// Every accepted segment retains its own handler until finished/cancelled.
    func speak(segmentID: UUID, text: String,
               onEvent: @escaping @MainActor @Sendable (SpeechSegmentEvent) -> Void) throws
    func stop(segmentID: UUID) -> SpeechStopResult
}

enum SpeechEngineEvent: Sendable { case started, finished, cancelled }

/// Internal seam for silent tests; no learning or persistence dependency.
@MainActor protocol SpeechEngine: AnyObject {
    func voices() -> [SpeechVoice]
    func start(token: UUID, text: String, voice: SpeechVoice,
               event: @escaping @MainActor @Sendable (UUID, SpeechEngineEvent) -> Void) throws
    func stop() -> Bool
}

/// One production instance and one segment at a time. No sequence, retry or timeout scheduler.
@MainActor public final class SystemSpeechProvider: SpeechProvider {
    public static let shared = SystemSpeechProvider(engine: AVSystemSpeechEngine())
    private let engine: any SpeechEngine
    private struct Active {
        let id: UUID
        let token: UUID
        let handler: @MainActor @Sendable (SpeechSegmentEvent) -> Void
        var started = false
    }
    private var active: Active?
    public var activeSegmentID: UUID? { active?.id }

    // Internal only: public clients cannot create competing system channels.
    init(engine: any SpeechEngine) { self.engine = engine }

    public func availability() -> SpeechAvailability {
        guard let voice = SystemSpeechVoicePolicy.eligible(engine.voices()).first else { return .unavailable }
        return .available(voice)
    }

    public func speak(segmentID: UUID, text: String,
                      onEvent: @escaping @MainActor @Sendable (SpeechSegmentEvent) -> Void) throws {
        guard active == nil else { throw SpeechProviderError.busy }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SpeechProviderError.emptyText
        }
        guard case .available(let voice) = availability() else { throw SpeechProviderError.unavailable }
        let token = UUID()
        active = Active(id: segmentID, token: token, handler: onEvent)
        do {
            try engine.start(token: token, text: text, voice: voice) { [weak self] token, event in
                self?.receive(token: token, event: event)
            }
        } catch {
            active = nil
            // Do not expose arbitrary errors containing the supplied text.
            throw (error as? SpeechProviderError) ?? SpeechProviderError.startRejected
        }
    }

    public func stop(segmentID: UUID) -> SpeechStopResult {
        guard active?.id == segmentID else { return .noMatchingSegment }
        // Never discard the handler/token here, even when stop returns false.
        return .requested(accepted: engine.stop())
    }

    private func receive(token: UUID, event: SpeechEngineEvent) {
        guard var current = active, current.token == token else { return }
        switch event {
        case .started:
            guard !current.started else { return }
            current.started = true; active = current
            current.handler(.started(current.id))
        case .finished:
            active = nil
            current.handler(.finished(current.id))
        case .cancelled:
            active = nil
            current.handler(.cancelled(current.id))
        }
    }
}
