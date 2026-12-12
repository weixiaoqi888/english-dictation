import DictationDomain

extension LearningStore {
    public func fetchLibraryStatistics() throws -> LibraryStatistics {
        guard let row = try db.rows("""
        SELECT count(*) AS total,
        coalesce(sum(CASE WHEN group_code='A' THEN 1 ELSE 0 END),0) AS a,
        coalesce(sum(CASE WHEN group_code='B' THEN 1 ELSE 0 END),0) AS b,
        coalesce(sum(CASE WHEN group_code='C' THEN 1 ELSE 0 END),0) AS c FROM words
        """).first else { throw DatabaseError.schemaMismatch }
        return try LibraryStatistics(a: Int(row.int("a")), b: Int(row.int("b")), c: Int(row.int("c")), total: Int(row.int("total")))
    }
    public func answerCount() throws -> Int { Int(try db.scalar("SELECT count(*) FROM answer_events")) }
}
