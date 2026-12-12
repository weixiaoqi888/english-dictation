import DictationDomain

public struct BReviewWord: Sendable, Equatable {
    public let wordID: String
    public let spelling: String
    public let key: String
    public let wrongCount: Int64
    public let streak: Int
}

public struct BReviewSnapshot: Sendable, Equatable {
    public let statistics: LibraryStatistics
    public let rows: [BReviewWord]
}

extension LearningStore {
    // Internal so isolated tests can inspect the exact production query plan.
    static let bReviewSQL = """
    SELECT w.id, w.original_spelling, w.word_key, w.b_correct_streak,
           count(a.id) AS wrong_count
    FROM words w
    LEFT JOIN session_items i ON i.word_id = w.id
    LEFT JOIN answer_events a
      ON a.session_id = i.session_id AND a.position = i.position AND a.correct = 0
    WHERE w.group_code = 'B'
    GROUP BY w.id, w.original_spelling, w.word_key, w.b_correct_streak
    """

    /// One read snapshot; no separate connection, mutation, sorting or filtering policy.
    public func fetchBReviewSnapshot() throws -> BReviewSnapshot {
        try db.readTransaction {
            // Existing query is a single SELECT; it does not start another transaction.
            // Supported macOS targets have 64-bit Int, matching SQLite count's Int64.
            let statistics = try fetchLibraryStatistics()
            let (ab, overflowAB) = statistics.a.addingReportingOverflow(statistics.b)
            let (abc, overflowABC) = ab.addingReportingOverflow(statistics.c)
            guard statistics.a >= 0, statistics.b >= 0, statistics.c >= 0,
                  statistics.total >= 0, !overflowAB, !overflowABC, abc == statistics.total else {
                throw DatabaseError.invariantViolation("Invalid library statistics")
            }
            let rows = try db.rows(Self.bReviewSQL).map { row in
                let count = try row.int("wrong_count"), rawStreak = try row.int("b_correct_streak")
                guard count >= 1, let streak = Int(exactly: rawStreak), (0...1).contains(streak) else {
                    throw DatabaseError.invariantViolation("Invalid B review state")
                }
                return try BReviewWord(wordID: row.text("id"), spelling: row.text("original_spelling"),
                                       key: row.text("word_key"), wrongCount: count, streak: streak)
            }
            guard rows.count == statistics.b, Set(rows.map(\.wordID)).count == rows.count else {
                throw DatabaseError.invariantViolation("Inconsistent B review membership")
            }
            return BReviewSnapshot(statistics: statistics, rows: rows)
        }
    }
}
