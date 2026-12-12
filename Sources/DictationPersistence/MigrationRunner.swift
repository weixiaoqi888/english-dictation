import Foundation
import CryptoKit

struct Migration: Sendable {
    let version: Int
    let name: String
    let sql: String
    var checksum: String { digest(sql) }
}
func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
enum MigrationRunner {
    static let applicationID: Int64 = 0x45444943 // EDIC
    static func productionPlan() throws -> [Migration] {
        try [(1, "001_initial", "initial"), (2, "002_import_and_library_metadata", "import_and_library_metadata")].map { version, filename, name in
            guard let url = Bundle.module.url(forResource: filename, withExtension: "sql", subdirectory: "Migrations") else { throw DatabaseError.invalidMigrationPlan }
            return Migration(version: version, name: name, sql: try String(contentsOf: url, encoding: .utf8))
        }
    }
    static func schemaHash(_ db: SQLiteConnection) throws -> String {
        let records = try db.rows("SELECT type,name,tbl_name,sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type,name")
        return digest(try records.map { try [$0.text("type"), $0.text("name"), $0.text("tbl_name"), $0.optional("sql") ?? ""].joined(separator: "\u{1f}") }.joined(separator: "\n"))
    }
    static func validate(_ db: SQLiteConnection, plan: [Migration], allowNew: Bool = false) throws -> Int {
        guard !plan.isEmpty, plan.map(\.version) == Array(1...plan.count) else { throw DatabaseError.invalidMigrationPlan }
        let version = Int(try db.scalar("PRAGMA user_version"))
        if version > plan.count { throw DatabaseError.futureVersion(version) }
        if version == 0 {
            guard allowNew, try db.scalar("SELECT count(*) FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%'") == 0,
                  try db.scalar("PRAGMA application_id") == 0 else { throw DatabaseError.unsafeExistingDatabase }
            return 0
        }
        guard try db.scalar("PRAGMA application_id") == applicationID else { throw DatabaseError.unsafeExistingDatabase }
        try db.checkIntegrity()
        let history = try db.rows("SELECT version,name,checksum,schema_hash FROM schema_migrations ORDER BY version")
        guard history.count == version else { throw DatabaseError.schemaMismatch }
        for (index, row) in history.enumerated() {
            guard try row.int("version") == Int64(index + 1), try row.text("name") == plan[index].name,
                  try row.text("checksum") == plan[index].checksum else { throw DatabaseError.schemaMismatch }
        }
        guard try history.last?.text("schema_hash") == schemaHash(db) else { throw DatabaseError.schemaMismatch }
        if version >= 2 {
            guard try db.scalar("SELECT count(*) FROM library_metadata") == 1 else { throw DatabaseError.schemaMismatch }
            for row in try db.rows("SELECT result_json,inserted_count,request_id,confirmation_sha256,activation_id,library_id FROM import_batches") {
                let result = try JSONDecoder().decode(ImportResult.self, from: Data(row.text("result_json").utf8))
                guard try result.wordIDs.count == Int(row.int("inserted_count")), Set(result.wordIDs).count == result.wordIDs.count,
                      try result.requestID == row.text("request_id"), try result.confirmationSHA256 == row.text("confirmation_sha256"),
                      try result.activationID == row.text("activation_id"), try result.libraryID == row.text("library_id") else { throw DatabaseError.schemaMismatch }
                for id in result.wordIDs {
                    guard try db.scalar("SELECT count(*) FROM words WHERE id=?", [.text(id)]) == 1 else { throw DatabaseError.schemaMismatch }
                }
            }
        }
        return version
    }
    static func open(_ url: URL, plan: [Migration]) throws -> SQLiteConnection {
        guard url.isFileURL else { throw DatabaseError.invalidLocation }
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: url.path)
        if exists {
            // No journal changes, schema creation or writable connection before validation.
            let preflight = try SQLiteConnection(url, readOnly: true)
            defer { try? preflight.close() }
            try preflight.readTransaction {
                _ = try validate(preflight, plan: plan)
                try LearningStore.validateLearningData(preflight)
            }
        } else {
            // Orphaned WAL/SHM files are evidence, not a new database to initialize over.
            guard !fm.fileExists(atPath: url.path + "-wal"), !fm.fileExists(atPath: url.path + "-shm") else { throw DatabaseError.unsafeExistingDatabase }
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try exclusivelyCreate(url)
        }
        let db = try SQLiteConnection(url)
        do {
            try db.transaction {
                let version = try validate(db, plan: plan, allowNew: !exists)
                if version > 0 {
                    try LearningStore.validateLearningData(db)
                }
                if version > 0 && version < plan.count {
                    // Hold the reserved write lock while a separate read connection takes the
                    // pre-migration snapshot. Other writers cannot slip between backup and migration.
                    let snapshotReader = try SQLiteConnection(url, readOnly: true)
                    defer { try? snapshotReader.close() }
                    let backup = url.deletingLastPathComponent().appendingPathComponent("pre-migration-v\(version)-\(UUID().uuidString).sqlite")
                    try DatabaseSnapshot.create(from: snapshotReader, at: backup)
                }
                for migration in plan.dropFirst(version) {
                    try db.executeScript(migration.sql)
                    try db.execute("PRAGMA application_id=\(applicationID)")
                    try db.execute("INSERT INTO schema_migrations(version,name,checksum,schema_hash,applied_at) VALUES(?,?,?,?,?)", [
                        .integer(Int64(migration.version)), .text(migration.name), .text(migration.checksum), .text(try schemaHash(db)), .integer(nowMilliseconds())
                    ])
                    try db.execute("PRAGMA user_version=\(migration.version)")
                }
                _ = try validate(db, plan: plan)
                try LearningStore.validateLearningData(db)
            }
            let mode = try db.rows("PRAGMA journal_mode=WAL").first?.optional("journal_mode")
            guard mode == "wal" else { throw DatabaseError.schemaMismatch }
            try db.execute("PRAGMA synchronous=FULL")
            return db
        } catch { try? db.close(); throw error }
    }
}
func nowMilliseconds() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
