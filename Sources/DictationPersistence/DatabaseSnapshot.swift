import Foundation
import CSQLite

// Internal migration-safety primitive. This is not the B2 complete backup/export workflow.
enum DatabaseSnapshot {
    static func create(from source: SQLiteConnection, at destination: URL) throws {
        try exclusivelyCreate(destination)
        let target = try SQLiteConnection(destination)
        defer { try? target.close() }
        guard let sourceHandle = source.handle, let targetHandle = target.handle,
              let backup = sqlite3_backup_init(targetHandle, "main", sourceHandle, "main") else {
            throw DatabaseError.invariantViolation("Cannot initialize SQLite backup")
        }
        var result: Int32 = SQLITE_OK
        var retries = 0
        repeat {
            result = sqlite3_backup_step(backup, 128)
            if result == SQLITE_BUSY || result == SQLITE_LOCKED {
                retries += 1
                if retries < 20 { Thread.sleep(forTimeInterval: 0.05) }
            }
        } while result == SQLITE_OK || ((result == SQLITE_BUSY || result == SQLITE_LOCKED) && retries < 20)
        let finish = sqlite3_backup_finish(backup)
        guard result == SQLITE_DONE, finish == SQLITE_OK else { throw target.failure(finish == SQLITE_OK ? result : finish) }
        // Finalize a standalone snapshot, even if the source database uses WAL.
        guard try target.rows("PRAGMA journal_mode=DELETE").first?.optional("journal_mode") == "delete" else {
            throw DatabaseError.schemaMismatch
        }
        try target.checkIntegrity()
        try target.close() // Success includes a checked close; defer handles failure paths.
    }
}
