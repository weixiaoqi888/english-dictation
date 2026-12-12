import Foundation

/// Opaque host identity only. The speech layer never reads a session or database.
public struct SpeechLearningContext: Sendable, Equatable {
    public let scopeID: UUID
    public let sessionID: UUID
    public let position: Int
    public let contentID: UUID?

    /// scopeID must change when a library/restoration context is replaced.
    public init(scopeID: UUID, sessionID: UUID, position: Int, contentID: UUID?) {
        self.scopeID = scopeID; self.sessionID = sessionID
        self.position = position; self.contentID = contentID
    }
}

public enum SpeechPlanError: Error { case emptyWord, unavailableSentence }

public struct SpeechPlaybackPlan: Sendable, Equatable {
    public struct Segment: Sendable, Equatable {
        public let text: String
        public let delayAfter: TimeInterval
    }
    public let segments: [Segment]
    private init(_ segments: [Segment]) { self.segments = segments }

    /// Host supplies an eligible snapshot sentence. This is not semantic/phonetic validation.
    public static func answering(word: String, validSentence: String?) throws -> Self {
        let words = try feedbackWord(word).segments
        guard let sentence = validSentence?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sentence.isEmpty else { return Self(words) }
        return Self([Segment(text: sentence, delayAfter: 1)] + words)
    }

    public static func feedbackWord(_ word: String) throws -> Self {
        let word = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { throw SpeechPlanError.emptyWord }
        return Self([Segment(text: word, delayAfter: 1.2),
                     Segment(text: word, delayAfter: 1.2), Segment(text: word, delayAfter: 0)])
    }

    public static func feedbackSentence(_ validSentence: String?) throws -> Self {
        guard let sentence = validSentence?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sentence.isEmpty else { throw SpeechPlanError.unavailableSentence }
        return Self([Segment(text: sentence, delayAfter: 0)])
    }
}
