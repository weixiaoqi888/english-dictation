import Foundation
import DictationDomain

public struct WordInsertion: Sendable, Equatable {
    public let word: WordRecord
    public let inserted: Bool
}
enum SubmissionFault: Sendable { case afterHistory, afterState, beforeCommit }

/// All mutation is actor-isolated. Transaction bodies are synchronous and contain no suspension points.
public actor LearningStore {
    let db: SQLiteConnection
    public init(databaseURL: URL, allowCreation: Bool = true) throws {
        db = try DatabaseAccessCoordinator.open(databaseURL, plan: MigrationRunner.productionPlan(), beforeInitialization: {
            guard allowCreation else { throw RestoreError.missingDatabase }
        })
        try db.readTransaction { try Self.validateLearningData(db) }
    }
    // Only tests can supply migration plans or inject a transactional failure.
    init(databaseURL: URL, migrations: [Migration]) throws {
        db = try DatabaseAccessCoordinator.open(databaseURL, plan: migrations)
        try db.readTransaction { try Self.validateLearningData(db) }
    }
    /// B3 production entry point. Tests never call this: it can create the user's real store.
    public static func openUserLibrary() throws -> LearningStore {
        try LearningStore(databaseURL: DatabaseLocation.userDatabaseURL())
    }
    public func close() throws { try db.close() }
    public func schemaVersion() throws -> Int { Int(try db.scalar("PRAGMA user_version")) }

    /// Minimal insertion primitive for B1. Not a CSV parser or an import workflow.
    public func addWord(_ input: String, sourceID: String? = nil) throws -> WordInsertion {
        try db.transaction { try addWordInTransaction(input, sourceID: sourceID) }
    }
    func addWordInTransaction(_ input: String, sourceID: String? = nil) throws -> WordInsertion {
        let identity = try WordIdentity.validateLearningUnit(input)
        if let row = try db.rows("SELECT * FROM words WHERE word_key=?", [.text(identity.key)]).first {
            return WordInsertion(word: try Self.decodeWord(row), inserted: false)
        }
        let id = UUID().uuidString, time = nowMilliseconds()
        try db.execute("INSERT INTO words(id,original_spelling,word_key,created_at,updated_at,spelling_source_id) VALUES(?,?,?,?,?,?)", [
            .text(id), .text(identity.spelling), .text(identity.key), .integer(time), .integer(time), .optional(sourceID)
        ])
        return WordInsertion(word: try word(id: id), inserted: true)
    }

    public func word(id: String) throws -> WordRecord {
        guard let row = try db.rows("SELECT * FROM words WHERE id=?", [.text(id)]).first else { throw CoreError.notFound }
        return try Self.decodeWord(row)
    }
    public func allWords() throws -> [WordRecord] { try db.rows("SELECT * FROM words ORDER BY id").map(Self.decodeWord) }
    public func startOrResume() throws -> SessionSnapshot {
        var rng = SystemRandomNumberGenerator()
        return try createSession(using: &rng)
    }
    func createSession<R: RandomNumberGenerator>(using rng: inout R) throws -> SessionSnapshot {
        try db.transaction {
            if let active = try db.rows("SELECT id FROM sessions WHERE phase!='completed'").first {
                return try session(id: active.text("id"))
            }
            let words = try SessionSampler.sample(allWords(), using: &rng)
            guard !words.isEmpty else { throw CoreError.emptyLibrary }
            let id = UUID().uuidString, time = nowMilliseconds()
            try db.execute("INSERT INTO sessions(id,phase,item_count,current_position,rule_version,answer_version,created_at,updated_at) VALUES(?,'answering',?,0,?,?,?,?)", [
                .text(id), .integer(Int64(words.count)), .integer(Int64(SessionSampler.ruleVersion)), .integer(Int64(AnswerEvaluator.currentVersion)), .integer(time), .integer(time)
            ])
            for (position, word) in words.enumerated() {
                let contentID = try db.rows("SELECT id FROM word_content WHERE word_id=? ORDER BY revision DESC LIMIT 1", [.text(word.id)]).first?.optional("id")
                try db.execute("INSERT INTO session_items(session_id,position,word_id,spelling_snapshot,expected_key,group_at_selection,content_id) VALUES(?,?,?,?,?,?,?)", [
                    .text(id), .integer(Int64(position)), .text(word.id), .text(word.spelling), .text(word.key), .text(word.state.group.rawValue), .optional(contentID)
                ])
            }
            return try session(id: id)
        }
    }
    public func activeSession() throws -> SessionSnapshot? {
        try db.readTransaction {
            guard let row = try db.rows("SELECT id FROM sessions WHERE phase!='completed'").first else { return nil }
            return try session(id: row.text("id"))
        }
    }
    public func session(id: String) throws -> SessionSnapshot {
        try db.readTransaction { try readSession(id: id) }
    }
    private func readSession(id: String) throws -> SessionSnapshot {
        guard let row = try db.rows("SELECT * FROM sessions WHERE id=?", [.text(id)]).first,
              let phase = SessionPhase(rawValue: try row.text("phase")) else { throw CoreError.notFound }
        guard try row.int("rule_version") == SessionSampler.ruleVersion,
              AnswerEvaluator.supportedVersions.contains(Int(try row.int("answer_version"))) else { throw DatabaseError.invariantViolation("Unsupported session rule version") }
        let questions = try db.rows("SELECT * FROM session_items WHERE session_id=? ORDER BY position", [.text(id)]).map { row in
            guard let group = WordGroup(rawValue: try row.text("group_at_selection")) else { throw CoreError.invalidState }
            return try Question(position: Int(row.int("position")), wordID: row.text("word_id"), spelling: row.text("spelling_snapshot"),
                                expectedKey: row.text("expected_key"), groupAtSelection: group, contentID: row.optional("content_id"))
        }
        let answers = try db.rows("SELECT * FROM answer_events WHERE session_id=? ORDER BY position", [.text(id)]).map(Self.decodeAnswer)
        return try SessionSnapshot(id: id, answerVersion: Int(row.int("answer_version")), phase: phase, currentPosition: Int(row.int("current_position")), questions: questions, answers: answers)
    }
    public func submit(sessionID: String, position: Int, submissionID: String, rawInput: String) throws -> AnswerRecord {
        try submit(sessionID: sessionID, position: position, submissionID: submissionID, rawInput: rawInput, fault: nil)
    }
    func submit(sessionID: String, position: Int, submissionID: String, rawInput: String, fault: SubmissionFault?) throws -> AnswerRecord {
        guard !submissionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CoreError.requestConflict }
        return try db.transaction {
            if let prior = try db.rows("SELECT * FROM answer_events WHERE submission_id=?", [.text(submissionID)]).first {
                let saved = try Self.decodeAnswer(prior)
                guard saved.sessionID == sessionID, saved.position == position, saved.rawInput == rawInput else { throw CoreError.requestConflict }
                return saved
            }
            if let prior = try db.rows("SELECT * FROM answer_events WHERE session_id=? AND position=?", [.text(sessionID), .integer(Int64(position))]).first {
                let saved = try Self.decodeAnswer(prior)
                guard saved.rawInput == rawInput else { throw CoreError.alreadyAnswered }
                return saved
            }
            let current = try session(id: sessionID)
            guard current.phase != .completed else { throw CoreError.completedSession }
            guard current.phase == .answering, current.currentPosition == position, let question = current.currentQuestion else { throw CoreError.wrongQuestion }
            let answerVersion = Int(try db.scalar("SELECT answer_version FROM sessions WHERE id=?", [.text(sessionID)]))
            let correct = try AnswerEvaluator.isCorrect(rawInput, expectedKey: question.expectedKey, version: answerVersion)
            let before = try word(id: question.wordID).state
            let after = try GroupStateMachine.transition(before, correct: correct)
            let id = UUID().uuidString, time = nowMilliseconds()
            try db.execute("INSERT INTO answer_events(id,session_id,position,submission_id,raw_input,correct,answered_at,before_group,before_streak,after_group,after_streak) VALUES(?,?,?,?,?,?,?,?,?,?,?)", [
                .text(id), .text(sessionID), .integer(Int64(position)), .text(submissionID), .text(rawInput), .integer(correct ? 1 : 0), .integer(time),
                .text(before.group.rawValue), .integer(Int64(before.streak)), .text(after.group.rawValue), .integer(Int64(after.streak))
            ])
            if fault == .afterHistory { throw DatabaseError.invariantViolation("Injected afterHistory") }
            try db.execute("UPDATE words SET group_code=?,b_correct_streak=?,updated_at=? WHERE id=?", [
                .text(after.group.rawValue), .integer(Int64(after.streak)), .integer(time), .text(question.wordID)
            ])
            if fault == .afterState { throw DatabaseError.invariantViolation("Injected afterState") }
            try db.execute("UPDATE sessions SET phase='feedback',updated_at=? WHERE id=?", [.integer(time), .text(sessionID)])
            if fault == .beforeCommit { throw DatabaseError.invariantViolation("Injected beforeCommit") }
            return AnswerRecord(id: id, sessionID: sessionID, submissionID: submissionID, rawInput: rawInput, position: position,
                                correct: correct, before: before, after: after, answeredAt: time)
        }
    }
    public func advance(sessionID: String, expectedPosition: Int) throws -> SessionSnapshot {
        try db.transaction {
            let current = try session(id: sessionID)
            guard current.phase == .feedback, current.feedback != nil else { throw CoreError.noFeedback }
            guard current.currentPosition == expectedPosition else { throw CoreError.wrongQuestion }
            let next = expectedPosition + 1, time = nowMilliseconds()
            let complete = next == current.questions.count
            try db.execute("UPDATE sessions SET phase=?,current_position=?,updated_at=?,completed_at=? WHERE id=?", [
                .text(complete ? "completed" : "answering"), .integer(Int64(next)), .integer(time), complete ? .integer(time) : .null, .text(sessionID)
            ])
            return try session(id: sessionID)
        }
    }
    static func decodeWord(_ row: SQLRow) throws -> WordRecord {
        guard let group = WordGroup(rawValue: try row.text("group_code")) else { throw CoreError.invalidState }
        return try WordRecord(id: row.text("id"), spelling: row.text("original_spelling"), key: row.text("word_key"),
                              state: LearningState(group: group, streak: Int(row.int("b_correct_streak"))))
    }
    static func decodeAnswer(_ row: SQLRow) throws -> AnswerRecord {
        guard let before = WordGroup(rawValue: try row.text("before_group")), let after = WordGroup(rawValue: try row.text("after_group")) else { throw CoreError.invalidState }
        return try AnswerRecord(id: row.text("id"), sessionID: row.text("session_id"), submissionID: row.text("submission_id"), rawInput: row.text("raw_input"),
                                position: Int(row.int("position")), correct: row.int("correct") == 1,
                                before: LearningState(group: before, streak: Int(row.int("before_streak"))),
                                after: LearningState(group: after, streak: Int(row.int("after_streak"))), answeredAt: row.int("answered_at"))
    }
    static func validateLearningData(_ db: SQLiteConnection) throws {
        for row in try db.rows("SELECT answer_version FROM sessions") {
            guard AnswerEvaluator.supportedVersions.contains(Int(try row.int("answer_version"))) else {
                throw DatabaseError.invariantViolation("Unsupported session answer version")
            }
        }
        try BackupValidation.checkSnapshots(db)
        // Cross-row rules cannot be expressed by simple CHECK constraints.
        let badSessions = try db.scalar("""
        SELECT count(*) FROM sessions s WHERE
          s.item_count != (SELECT count(*) FROM session_items i WHERE i.session_id=s.id)
          OR (SELECT min(position) FROM session_items i WHERE i.session_id=s.id) != 0
          OR (SELECT max(position) FROM session_items i WHERE i.session_id=s.id) != s.item_count-1
          OR (SELECT count(*) FROM answer_events a WHERE a.session_id=s.id) !=
             CASE s.phase WHEN 'answering' THEN s.current_position WHEN 'feedback' THEN s.current_position+1 ELSE s.item_count END
          OR EXISTS (SELECT 1 FROM answer_events a WHERE a.session_id=s.id AND a.position >=
             CASE s.phase WHEN 'answering' THEN s.current_position WHEN 'feedback' THEN s.current_position+1 ELSE s.item_count END)
          OR s.rule_version != 1
        """)
        guard badSessions == 0 else { throw DatabaseError.invariantViolation("Invalid session progress") }
        let badWords = try db.scalar("""
        SELECT count(*) FROM words w WHERE
        (w.group_code='A' AND EXISTS(SELECT 1 FROM answer_events a JOIN session_items i ON i.session_id=a.session_id AND i.position=a.position WHERE i.word_id=w.id))
        OR (w.group_code!='A' AND NOT EXISTS(SELECT 1 FROM answer_events a JOIN session_items i ON i.session_id=a.session_id AND i.position=a.position WHERE i.word_id=w.id))
        OR EXISTS(SELECT 1 FROM answer_events a JOIN session_items i ON i.session_id=a.session_id AND i.position=a.position
          WHERE i.word_id=w.id AND a.rowid=(SELECT max(a2.rowid) FROM answer_events a2 JOIN session_items i2 ON i2.session_id=a2.session_id AND i2.position=a2.position WHERE i2.word_id=w.id)
          AND (a.after_group!=w.group_code OR a.after_streak!=w.b_correct_streak))
        """)
        guard badWords == 0 else { throw DatabaseError.invariantViolation("Word state/history mismatch") }
        for row in try db.rows("SELECT * FROM words") {
            let identity = try WordIdentity.validateLearningUnit(row.text("original_spelling"))
            guard try identity.key == row.text("word_key") else { throw DatabaseError.invariantViolation("Word identity mismatch") }
        }
    }
}
