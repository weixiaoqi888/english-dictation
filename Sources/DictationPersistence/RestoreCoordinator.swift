import Foundation
import Darwin

public struct RestoreResult: Sendable {
    public let operationDirectory: URL
    public let protectionBackup: URL?
    public let activationID: String
    public let retainedBytes: Int64
}
struct RestoreHooks: Sendable {
    var available: Int64? = nil
    var point: @Sendable (RestorePoint) throws -> Void = { _ in }
    var journalPublication: @Sendable (RestorePoint, Bool) throws -> Void = { _, _ in }
    var protection = BackupHooks()
}
/// Entire replacement is synchronous under the process gate and an exclusive OS lease.
/// Closed LearningStore instances stay closed. Callers reopen after maintenance.
public enum RestoreCoordinator {
    public static func restore(from backup: URL, to database: URL) throws -> RestoreResult {
        try restore(from: backup, to: database, hooks: RestoreHooks())
    }
    static func restore(from backup: URL, to database: URL, hooks: RestoreHooks) throws -> RestoreResult {
        // Invalid backup must not even close/open the current database.
        let manifest = try BackupService.validate(at: backup)
        DatabaseAccessCoordinator.gate.lock(); defer { DatabaseAccessCoordinator.gate.unlock() }
        try DatabaseAccessCoordinator.prepareParent(database)
        try DatabaseAccessCoordinator.closeManaged(database)
        let lease = try AccessLease(DatabaseAccessCoordinator.lockURL(database), exclusive: true)
        defer { withExtendedLifetime(lease) {} }
        try recoverPending(database)
        let hadOld = RestoreFiles.exists(database)
        let stateURL = DatabaseAccessCoordinator.stateURL(database)
        let state = try StoreState.read(at: stateURL)
        let earlier = try operations(database)
        let retryFresh = !hadOld && state?.initialized == false && !earlier.isEmpty && earlier.allSatisfy { $0.phase == .RBdone && !$0.context.hadOld }
        if state != nil && !hadOld && !retryFresh { throw RestoreError.missingDatabase }
        if state?.initialized == false && !retryFresh { throw RestoreError.uncertainState }
        if !hadOld && state == nil && !earlier.isEmpty { throw RestoreError.uncertainState }
        var old: SQLiteConnection?
        defer { try? old?.close() }
        var oldState: StoreState?
        if hadOld {
            // Validates WAL-inclusive data without migrations or journal mode changes.
            let (identity, stats) = try BackupService.inspect(database)
            guard stats.activeSessionID == nil else { throw RestoreError.activeSession }
            if let state, let activation = state.activationID {
                guard activation == identity.activationID, state.libraryID == identity.libraryID else { throw RestoreError.incompatibleState }
            }
            old = try SQLiteConnection(database)
            oldState = try StoreState.current(old!)
        } else {
            for suffix in ["-wal", "-shm", "-journal"] where RestoreFiles.exists(URL(fileURLWithPath: database.path + suffix)) { throw RestoreError.uncertainState }
        }
        let parent = try BackupFiles.directory(database.deletingLastPathComponent()); defer { Darwin.close(parent) }
        let oldSize = try old.map { try $0.scalar("PRAGMA page_count") * $0.scalar("PRAGMA page_size") } ?? 0
        let total = oldSize.addingReportingOverflow(manifest.databaseBytes)
        guard !total.overflow, total.partialValue <= (Int64.max - 33554432) / 4 else { throw BackupError.insufficientSpace }
        guard try (hooks.available ?? BackupFiles.availableBytes(parent)) >= total.partialValue * 4 + 33554432 else { throw BackupError.insufficientSpace }
        let root = DatabaseAccessCoordinator.recoveryURL(database)
        if !RestoreFiles.exists(root) { try RestoreFiles.makeDirectory(root) }
        let id = UUID().uuidString, operation = root.appendingPathComponent(id + ".work")
        try RestoreFiles.makeDirectory(operation)
        let journalDir = operation.appendingPathComponent("journal")
        try RestoreFiles.makeDirectory(journalDir)
        var journal = RestoreJournal(directory: journalDir, context: RestoreContext(operationID: id, databaseName: database.lastPathComponent, hadOld: hadOld,
            oldState: oldState, newActivation: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()))
        func checkpoint(_ phase: RestorePoint) throws { try journal.append(phase, publication: { try hooks.journalPublication(phase, $0) }); try hooks.point(phase) }
        do {
            try checkpoint(.R0)
            let candidate = operation.appendingPathComponent("candidate.sqlite")
            try BackupFiles.copyStandalone(backup.appendingPathComponent("learning.sqlite"), to: candidate)
            guard try BackupFiles.digestFile(candidate).sha256 == manifest.databaseSHA256 else { throw BackupError.changedDuringValidation }
            _ = try BackupService.inspect(candidate)
            let candidateDB = try SQLiteConnection(candidate)
            do {
                _ = try candidateDB.transaction {
                    try candidateDB.execute("UPDATE library_metadata SET activation_id=? WHERE singleton=1", [.text(journal.context.newActivation)])
                }
                try candidateDB.close()
            } catch { try? candidateDB.close(); throw error }
            _ = try BackupService.inspect(candidate)
            try RestoreFiles.syncFile(candidate)
            journal.context.candidateSHA256 = try BackupFiles.digestFile(candidate).sha256
            try checkpoint(.candidateReady)
            try checkpoint(.R1)
            if let old {
                let protection = try BackupService.create(from: old, in: operation, backupID: UUID(), hooks: hooks.protection)
                _ = try BackupService.validate(at: protection)
                journal.context.protectionName = protection.lastPathComponent
            }
            try checkpoint(.R2)
            if let old {
                // No managed readers/writers remain; a bypassing external reader may still cause BUSY.
                let result = try old.rows("PRAGMA wal_checkpoint(TRUNCATE)").first
                if let result, try result.int("busy") != 0 { throw RestoreError.busy }
                guard try old.rows("PRAGMA journal_mode=DELETE").first?.optional("journal_mode") == "delete" else { throw RestoreError.busy }
                try old.close()
                _ = try BackupService.inspect(database)
                try RestoreFiles.syncFile(database)
                journal.context.oldSHA256 = try BackupFiles.digestFile(database).sha256
                try checkpoint(.oldQuiesced)
                // SQLite can leave SHM after conversion. The DELETE header and closed connections
                // establish it is not needed; quarantine auxiliaries, never pair them with the new DB.
                let header = try BackupFiles.smallFileHeader(database)
                guard header[18] == 1, header[19] == 1 else { throw RestoreError.uncertainState }
                for suffix in ["-wal", "-shm", "-journal"] {
                    let auxiliary = URL(fileURLWithPath: database.path + suffix)
                    if RestoreFiles.exists(auxiliary) {
                        let info = try BackupFiles.digestFile(auxiliary)
                        guard suffix == "-shm" || info.bytes == 0 else { throw RestoreError.uncertainState }
                        try RestoreFiles.move(auxiliary, operation.appendingPathComponent("retired-old" + suffix))
                    }
                }
                try hooks.point(.auxiliaryRetired)
                try ensureNoSidecars(database)
            }
            try checkpoint(.R3)
            if let name = journal.context.protectionName {
                let protection = operation.appendingPathComponent(name)
                _ = try BackupService.validate(at: protection)
                guard try logicalDigest(database) == logicalDigest(protection.appendingPathComponent("learning.sqlite")) else { throw RestoreError.uncertainState }
            }
            try checkpoint(.R4)
            if hadOld { try RestoreFiles.move(database, operation.appendingPathComponent("retired-old.sqlite")) }
            try hooks.point(.oldMoved)
            try checkpoint(.R4done)
            try checkpoint(.R5)
            try ensureNoSidecars(database)
            try RestoreFiles.move(candidate, database)
            try hooks.point(.candidateInstalled)
            try checkpoint(.R5done)
            try checkpoint(.R6)
            try verifyInstalled(database, context: journal.context)
            // Irreversible decision: any subsequent error must retain the new database.
            try checkpoint(.R7)
            try publishState(database)
            try checkpoint(.R7done)
            return RestoreResult(operationDirectory: operation, protectionBackup: journal.context.protectionName.map { operation.appendingPathComponent($0) },
                activationID: journal.context.newActivation, retainedBytes: try retainedBytes(operation))
        } catch {
            try? BackupFiles.write(Data(String(describing: error).utf8), at: operation.appendingPathComponent("failure-\(UUID().uuidString).txt"))
            try? old?.close()
            // Publication/fsync may have succeeded even when append did not return. Read disk before deciding.
            do { journal = try RestoreJournal.load(journalDir) }
            catch { throw RestoreError.uncertainState }
            if journal.records.contains(where: { $0.phase == RestorePoint.R7.rawValue }) { throw error }
            do { try rollback(database, journal: &journal, hooks: hooks) }
            catch {
                try? BackupFiles.write(Data(String(describing: error).utf8), at: operation.appendingPathComponent("rollback-failure-\(UUID().uuidString).txt"))
                try? journal.append(.RF)
                try hooks.point(.RF)
                throw RestoreError.uncertainState
            }
            throw error
        }
    }
    static func ensureNoSidecars(_ database: URL) throws {
        // Conservatively refuse unexpected auxiliaries; never unlink them or pair them with a candidate.
        for suffix in ["-wal", "-shm", "-journal"] where RestoreFiles.exists(URL(fileURLWithPath: database.path + suffix)) { throw RestoreError.uncertainState }
    }
    static func publishState(_ database: URL) throws {
        let db = try SQLiteConnection(database, readOnly: true)
        defer { try? db.close() }
        try StoreState.current(db).save(at: DatabaseAccessCoordinator.stateURL(database))
        try db.close()
    }
    static func verifyInstalled(_ database: URL, context: RestoreContext) throws {
        try ensureNoSidecars(database)
        guard try BackupFiles.digestFile(database).sha256 == context.candidateSHA256 else { throw RestoreError.uncertainState }
        let (identity, _) = try BackupService.inspect(database)
        guard identity.activationID == context.newActivation else { throw RestoreError.uncertainState }
    }
    static func operations(_ database: URL) throws -> [RestoreJournal] {
        let root = DatabaseAccessCoordinator.recoveryURL(database)
        guard RestoreFiles.exists(root) else { return [] }
        let fd = try BackupFiles.directory(root); Darwin.close(fd)
        return try FileManager.default.contentsOfDirectory(atPath: root.path).sorted().map { name in
            guard name.hasSuffix(".work"), UUID(uuidString: String(name.dropLast(5))) != nil else { throw RestoreError.uncertainState }
            let journal = try RestoreJournal.load(root.appendingPathComponent(name).appendingPathComponent("journal"))
            guard journal.context.databaseName == database.lastPathComponent, name == journal.context.operationID + ".work" else { throw RestoreError.uncertainState }
            return journal
        }
    }
    static func hasPending(_ database: URL) throws -> Bool {
        try operations(database).contains { $0.phase != .R7done && $0.phase != .RBdone }
    }
    static func recoverPending(_ database: URL) throws {
        let pending = try operations(database).filter { $0.phase != .R7done && $0.phase != .RBdone }
        guard pending.count <= 1 else { throw RestoreError.uncertainState }
        guard var journal = pending.first else { return }
        guard journal.phase != .RF else { throw RestoreError.uncertainState }
        do {
            if journal.records.contains(where: { $0.phase == "R7" }) {
                try verifyInstalled(database, context: journal.context)
                try publishState(database)
                try journal.append(.R7done)
            } else {
                try rollback(database, journal: &journal, hooks: RestoreHooks())
            }
        } catch {
            try? journal.append(.RF)
            throw RestoreError.uncertainState
        }
    }
    static func rollback(_ database: URL, journal: inout RestoreJournal, hooks: RestoreHooks) throws {
        let operation = journal.directory.deletingLastPathComponent()
        let retired = operation.appendingPathComponent("retired-old.sqlite")
        let failed = operation.appendingPathComponent("failed-candidate.sqlite")
        // Persist original progress before RB, so replay can distinguish pre-switch WAL from installed candidate.
        let movedIntent = journal.records.contains { $0.phase == "R4" }
        try journal.append(.RB, publication: { try hooks.journalPublication(.RB, $0) }); try hooks.point(.RB)
        if movedIntent {
            if RestoreFiles.exists(database) {
                let sha = try BackupFiles.digestFile(database).sha256
                if sha == journal.context.candidateSHA256 {
                    try ensureNoSidecars(database)
                    try RestoreFiles.move(database, failed)
                    try hooks.point(.candidateRetired)
                } else if sha != journal.context.oldSHA256 && sha != journal.context.rollbackSHA256 { throw RestoreError.uncertainState }
            }
            if journal.context.hadOld && !RestoreFiles.exists(database) {
                try ensureNoSidecars(database)
                if RestoreFiles.exists(retired), try BackupFiles.digestFile(retired).sha256 == journal.context.oldSHA256 {
                    try RestoreFiles.move(retired, database)
                } else {
                    guard let name = journal.context.protectionName else { throw RestoreError.uncertainState }
                    let protection = operation.appendingPathComponent(name)
                    let manifest = try BackupService.validate(at: protection)
                    journal.context.rollbackSHA256 = manifest.databaseSHA256
                    try journal.append(.RB)
                    let copy = operation.appendingPathComponent("rollback-\(UUID().uuidString).sqlite")
                    try BackupFiles.copyStandalone(protection.appendingPathComponent("learning.sqlite"), to: copy)
                    guard try BackupFiles.digestFile(copy).sha256 == manifest.databaseSHA256 else { throw RestoreError.uncertainState }
                    try RestoreFiles.move(copy, database)
                }
                try hooks.point(.oldRestored)
            }
        }
        if journal.context.hadOld {
            guard RestoreFiles.exists(database) else { throw RestoreError.missingDatabase }
            let (identity, _) = try BackupService.inspect(database)
            guard identity.activationID == journal.context.oldState?.activationID, identity.libraryID == journal.context.oldState?.libraryID else { throw RestoreError.uncertainState }
            if let protection = journal.context.protectionName {
                let protected = operation.appendingPathComponent(protection)
                _ = try BackupService.validate(at: protected)
                guard try logicalDigest(database) == logicalDigest(protected.appendingPathComponent("learning.sqlite")) else { throw RestoreError.uncertainState }
            }
            try publishState(database)
        } else {
            guard !RestoreFiles.exists(database) else { throw RestoreError.uncertainState }
            // A failed first restore is evidence, never authorization to auto-create an empty library.
            try StoreState(initialized: false, libraryID: nil, activationID: nil).save(at: DatabaseAccessCoordinator.stateURL(database))
        }
        try journal.append(.RBdone, publication: { try hooks.journalPublication(.RBdone, $0) }); try hooks.point(.RBdone)
    }
    static func logicalDigest(_ url: URL) throws -> String {
        let db = try SQLiteConnection(url, readOnly: true); defer { try? db.close() }
        return try db.readTransaction {
            let tables = try db.rows("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
            var entries: [[String]] = []
            for table in tables {
                let name = try table.text("name")
                // Table names come only from a validated production schema.
                guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw RestoreError.uncertainState }
                let rows = try db.rows("SELECT * FROM \(name)")
                var encodedRows: [String] = []
                for row in rows {
                    let fields = row.fields.keys.sorted().map { key -> [String] in
                        switch row.fields[key]! {
                        case .null: return [key, "null"]
                        case .integer(let value): return [key, "integer", String(value)]
                        case .text(let value): return [key, "text", value]
                        }
                    }
                    encodedRows.append(String(decoding: try BackupService.encoded(fields), as: UTF8.self))
                }
                entries.append([name] + encodedRows.sorted())
            }
            return BackupService.hash(try BackupService.encoded(entries))
        }
    }
    static func retainedBytes(_ directory: URL) throws -> Int64 {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
        var count: Int64 = 0
        while let url = files?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values.isRegularFile == true { count += Int64(values.fileSize ?? 0) }
        }
        return count
    }
#if DEBUG
    @_spi(Testing) public static func testProcessExit(from backup: URL, to database: URL, phase: String, action: @escaping @Sendable () -> Void) throws {
        guard let path = ProcessInfo.processInfo.environment["B1_TEST_ROOT"] else { throw DatabaseError.invalidLocation }
        let prefix = phase.hasPrefix("temp-") ? "temp-" : phase.hasPrefix("published-") ? "published-" : ""
        guard let point = RestorePoint(rawValue: String(phase.dropFirst(prefix.count))) else { throw DatabaseError.invalidLocation }
        let base = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: base.appendingPathComponent(".b1-test-root").path),
              [backup, database].allSatisfy({ $0.resolvingSymlinksInPath().path.hasPrefix(base.path + "/") }) else { throw DatabaseError.invalidLocation }
        _ = try restore(from: backup, to: database, hooks: RestoreHooks(point: { p in
            if prefix.isEmpty && p == point { action() }
            if [.RB, .candidateRetired, .oldRestored, .RBdone, .RF].contains(point), p == .R6 { throw BackupError.io(EIO) }
            if point == .RF && p == .RB { throw BackupError.io(ENOSPC) }
        }, journalPublication: { p, published in
            if p == point && ((!published && prefix == "temp-") || (published && prefix == "published-")) { action() }
        }))
    }
#endif
}
