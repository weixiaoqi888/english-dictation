import DictationDomain

public enum SessionSummaryError: Error, Equatable, Sendable { case invalidSnapshot }

/// A disposable projection of saved answers, never a second scoring system.
public struct SessionResultSummary: Sendable, Equatable {
    public let sessionID: String
    public let total: Int
    public let correct: Int
    public let incorrect: Int
    public let ratio: Double

    public static func make(from snapshot: SessionSnapshot) throws -> Self {
        let total = snapshot.questions.count
        guard snapshot.phase == .completed, (1...30).contains(total),
              snapshot.currentPosition == total,
              Set(snapshot.questions.map(\.position)) == Set(0..<total),
              Set(snapshot.questions.map(\.wordID)).count == total,
              snapshot.answers.count == total,
              snapshot.answers.allSatisfy({ $0.sessionID == snapshot.id }),
              Set(snapshot.answers.map(\.position)) == Set(0..<total),
              Set(snapshot.answers.map(\.id)).count == total,
              Set(snapshot.answers.map(\.submissionID)).count == total else {
            throw SessionSummaryError.invalidSnapshot
        }
        let correct = snapshot.answers.filter(\.correct).count
        let incorrect = snapshot.answers.filter { !$0.correct }.count
        guard correct + incorrect == total else { throw SessionSummaryError.invalidSnapshot }
        return Self(sessionID: snapshot.id, total: total, correct: correct,
                    incorrect: incorrect, ratio: Double(correct) / Double(total))
    }
}
