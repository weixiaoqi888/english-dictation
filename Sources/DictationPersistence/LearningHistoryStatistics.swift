import Foundation

public enum LearningStatisticsRange: Int, CaseIterable, Sendable {
    case week = 7, month = 30, quarter = 90, all = 0

    /// Calendar days including today, not multiples of 24 hours (DST-safe).
    public func startDate(at now: Date, calendar: Calendar) throws -> Date? {
        guard self != .all else { return nil }
        guard let start = calendar.date(byAdding: .day, value: 1 - rawValue, to: calendar.startOfDay(for: now)) else {
            throw DatabaseError.invariantViolation("Invalid statistics date range")
        }
        return start
    }
}

public struct LearningHistoryStatistics: Equatable, Sendable {
    public let range: LearningStatisticsRange
    public let start: Date?
    public let through: Date
    public let timeZoneIdentifier: String
    public let answers: Int64
    public let correct: Int64
    public let completedSessions: Int64
    public var incorrect: Int64 { answers - correct }
    public var accuracy: Double? { answers == 0 ? nil : Double(correct) / Double(answers) }
}

extension LearningStore {
    /// Saved answers count even in unfinished sessions. Completion counts use completed_at.
    /// Reads one SQLite snapshot, never updates scores, groups or data_revision.
    public func fetchLearningStatistics(range: LearningStatisticsRange, now: Date = Date(), calendar: Calendar = .current) throws -> LearningHistoryStatistics {
        func milliseconds(_ date: Date) throws -> Int64 {
            guard let value = Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded(.down)) else {
                throw DatabaseError.invariantViolation("Invalid statistics timestamp")
            }
            return value
        }
        let start = try range.startDate(at: now, calendar: calendar)
        let end = try milliseconds(now)
        let lower = try start.map(milliseconds)
        let bounds: [SQLValue] = lower.map { [.integer($0), .integer(end)] } ?? [.integer(end)]
        let answerFilter = lower == nil ? "answered_at <= ?" : "answered_at BETWEEN ? AND ?"
        let completionFilter = lower == nil ? "completed_at <= ?" : "completed_at BETWEEN ? AND ?"
        return try db.readTransaction {
            guard let row = try db.rows("SELECT count(*) AS total, coalesce(sum(correct),0) AS correct FROM answer_events WHERE \(answerFilter)", bounds).first else {
                throw DatabaseError.invariantViolation("Missing statistics result")
            }
            let answers = try row.int("total"), correct = try row.int("correct")
            let sessions = try db.scalar("SELECT count(*) FROM sessions WHERE phase='completed' AND \(completionFilter)", bounds)
            guard answers >= 0, correct >= 0, correct <= answers, sessions >= 0 else {
                throw DatabaseError.invariantViolation("Invalid learning statistics")
            }
            return LearningHistoryStatistics(range: range, start: start, through: now,
                timeZoneIdentifier: calendar.timeZone.identifier, answers: answers, correct: correct, completedSessions: sessions)
        }
    }
}
