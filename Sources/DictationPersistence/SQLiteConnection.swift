import Foundation
import CSQLite

public enum DatabaseError: Error, Equatable, Sendable {
    case sqlite(Int32, String), closed, unsafeExistingDatabase, futureVersion(Int), schemaMismatch
    case invalidMigrationPlan, existingDestination, invalidLocation, invariantViolation(String)
}
enum SQLValue: Sendable {
    case text(String), integer(Int64), null
    static func optional(_ value: String?) -> SQLValue { value.map(SQLValue.text) ?? .null }
}
struct SQLRow {
    let fields: [String: SQLValue]
    func optional(_ name: String) -> String? { if case let .text(v) = fields[name] { return v }; return nil }
    func text(_ name: String) throws -> String {
        guard let v = optional(name) else { throw DatabaseError.invariantViolation("Missing text: \(name)") }; return v
    }
    func int(_ name: String) throws -> Int64 {
        guard case let .integer(v) = fields[name] else { throw DatabaseError.invariantViolation("Missing integer: \(name)") }; return v
    }
}
// Internal only. An instance is owned by one LearningStore actor, or a single synchronous migration/test scope.
final class SQLiteConnection: @unchecked Sendable {
    private(set) var handle: OpaquePointer?
    var accessLease: AccessLease?
    let url: URL
    init(_ url: URL, readOnly: Bool = false) throws {
        self.url = url
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_FULLMUTEX
        var db: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &db, flags, nil)
        guard result == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open database"
            if let db { sqlite3_close_v2(db) }
            throw DatabaseError.sqlite(result, message)
        }
        handle = db
        sqlite3_extended_result_codes(db, 1)
        sqlite3_busy_timeout(db, 1500)
        try execute("PRAGMA foreign_keys=ON")
        guard try scalar("PRAGMA foreign_keys") == 1 else { throw DatabaseError.schemaMismatch }
    }
    deinit { if let handle { sqlite3_close_v2(handle) } }
    func close() throws {
        DatabaseAccessCoordinator.gate.lock(); defer { DatabaseAccessCoordinator.gate.unlock() }
        guard let handle else { return }
        let result = sqlite3_close(handle)
        guard result == SQLITE_OK else { throw failure(result) }
        self.handle = nil
        accessLease = nil
    }
    func failure(_ code: Int32) -> DatabaseError {
        .sqlite(code, handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Database closed")
    }
    func executeScript(_ sql: String) throws {
        DatabaseAccessCoordinator.gate.lock(); defer { DatabaseAccessCoordinator.gate.unlock() }
        guard let handle else { throw DatabaseError.closed }
        let result = sqlite3_exec(handle, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw failure(result) }
    }
    @discardableResult func execute(_ sql: String, _ values: [SQLValue] = []) throws -> Int {
        DatabaseAccessCoordinator.gate.lock(); defer { DatabaseAccessCoordinator.gate.unlock() }
        _ = try rows(sql, values)
        guard let handle else { throw DatabaseError.closed }
        return Int(sqlite3_changes(handle))
    }
    func rows(_ sql: String, _ values: [SQLValue] = []) throws -> [SQLRow] {
        DatabaseAccessCoordinator.gate.lock(); defer { DatabaseAccessCoordinator.gate.unlock() }
        guard let handle else { throw DatabaseError.closed }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw failure(result) }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_parameter_count(statement) == values.count else { throw DatabaseError.invariantViolation("Parameter count") }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case .null: code = sqlite3_bind_null(statement, index)
            case .integer(let v): code = sqlite3_bind_int64(statement, index, v)
            case .text(let v):
                code = v.withCString { sqlite3_bind_text(statement, index, $0, Int32(v.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            }
            guard code == SQLITE_OK else { throw failure(code) }
        }
        var output: [SQLRow] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw failure(step) }
            var fields: [String: SQLValue] = [:]
            for column in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, column))
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: fields[name] = .integer(sqlite3_column_int64(statement, column))
                case SQLITE_TEXT:
                    let bytes = sqlite3_column_text(statement, column)!
                    fields[name] = .text(String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self))
                case SQLITE_NULL: fields[name] = .null
                default: throw DatabaseError.invariantViolation("Unexpected SQL value type")
                }
            }
            output.append(SQLRow(fields: fields))
        }
        return output
    }
    func scalar(_ sql: String, _ values: [SQLValue] = []) throws -> Int64 {
        guard let row = try rows(sql, values).first, case let .integer(v) = row.fields.values.first else { throw DatabaseError.schemaMismatch }
        return v
    }
    func readTransaction<T>(_ work: () throws -> T) throws -> T {
        DatabaseAccessCoordinator.gate.lock(); defer { DatabaseAccessCoordinator.gate.unlock() }
        guard let handle else { throw DatabaseError.closed }
        if sqlite3_get_autocommit(handle) == 0 { return try work() }
        try execute("BEGIN DEFERRED")
        do {
            let result = try work()
            try execute("COMMIT")
            return result
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }
    func transaction<T>(_ work: () throws -> T) throws -> T {
        DatabaseAccessCoordinator.gate.lock(); defer { DatabaseAccessCoordinator.gate.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try work()
            try execute("COMMIT")
            return result
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }
    func checkIntegrity() throws {
        let check = try rows("PRAGMA integrity_check")
        guard check.count == 1, check[0].optional("integrity_check") == "ok",
              try rows("PRAGMA foreign_key_check").isEmpty else { throw DatabaseError.schemaMismatch }
    }
}
