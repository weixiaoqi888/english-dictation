import DictationDomain

/// Additional read-only backup checks; never repairs or modifies the database.
enum BackupValidation {
    static func checkSnapshots(_ db: SQLiteConnection) throws {
        for row in try db.rows("SELECT i.spelling_snapshot,i.expected_key,w.word_key,s.answer_version FROM session_items i JOIN words w ON w.id=i.word_id JOIN sessions s ON s.id=i.session_id") {
            let key = try AnswerEvaluator.validateSnapshot(row.text("spelling_snapshot"), version: Int(row.int("answer_version"))).key
            guard try key == row.text("expected_key"), try key == row.text("word_key") else { throw BackupError.invalidPackage }
        }
    }
    static func checkHistory(_ db: SQLiteConnection) throws {
        try checkSnapshots(db)
        var states: [String: LearningState] = [:]
        for row in try db.rows("SELECT a.*,i.word_id,i.expected_key,s.answer_version FROM answer_events a JOIN session_items i ON i.session_id=a.session_id AND i.position=a.position JOIN sessions s ON s.id=a.session_id ORDER BY a.rowid") {
            let saved = try LearningStore.decodeAnswer(row)
            let wordID = try row.text("word_id")
            let expectedBefore = try states[wordID] ?? LearningState(group: .a)
            let correct = try AnswerEvaluator.isCorrect(saved.rawInput, expectedKey: row.text("expected_key"), version: Int(row.int("answer_version")))
            let expectedAfter = try GroupStateMachine.transition(expectedBefore, correct: correct)
            guard saved.before == expectedBefore, saved.correct == correct, saved.after == expectedAfter else { throw BackupError.invalidPackage }
            states[wordID] = expectedAfter
        }
    }
}
