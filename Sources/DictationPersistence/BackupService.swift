import Foundation
import Darwin
import CryptoKit

public enum BackupService {
    static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func inspect(_ url: URL) throws -> (LibraryIdentity, BackupStatistics) {
        // Immutable standalone file only; never migrate or open through LearningStore.
        let bytes = try BackupFiles.regular(url); Darwin.close(bytes)
        let db = try SQLiteConnection(url, readOnly: true)
        do {
            let result = try db.readTransaction { () -> (LibraryIdentity, BackupStatistics) in
                let version = try MigrationRunner.validate(db, plan: MigrationRunner.productionPlan())
                guard version == 2 else { throw BackupError.invalidPackage }
                try LearningStore.validateLearningData(db)
                try BackupValidation.checkHistory(db)
                guard let meta = try db.rows("SELECT * FROM library_metadata WHERE singleton=1").first else { throw BackupError.invalidPackage }
                let identity = try LibraryIdentity(libraryID: meta.text("library_id"), activationID: meta.text("activation_id"), schemaVersion: version, dataRevision: meta.int("data_revision"))
                func count(_ table: String) throws -> Int64 { try db.scalar("SELECT count(*) FROM \(table)") }
                let active = try db.rows("SELECT id,phase,current_position FROM sessions WHERE phase!='completed'").first
                let statistics = try BackupStatistics(
                    a: db.scalar("SELECT count(*) FROM words WHERE group_code='A'"), b: db.scalar("SELECT count(*) FROM words WHERE group_code='B'"),
                    c: db.scalar("SELECT count(*) FROM words WHERE group_code='C'"), total: count("words"), answers: count("answer_events"), sessions: count("sessions"),
                    sources: count("sources"), contents: count("word_content"), pronunciationChecks: count("pronunciation_checks"), importBatches: count("import_batches"),
                    activeSessionID: active?.text("id"), phase: active?.text("phase"), position: active?.int("current_position"))
                return (identity, statistics)
            }
            try db.close(); return result
        } catch { try? db.close(); throw error }
    }
    /// Read-only verification. Does not restore or migrate any file.
    public static func validate(at package: URL) throws -> BackupManifest {
        guard package.pathExtension == "edbackup" else { throw BackupError.incomplete }
        return try validatePackage(package)
    }
    static func validatePackage(_ package: URL) throws -> BackupManifest {
        let fd = try BackupFiles.directory(package); defer { Darwin.close(fd) }
        let names = try FileManager.default.contentsOfDirectory(atPath: package.path)
        guard Set(names) == Set(["learning.sqlite", "manifest.json", "COMPLETE"]) else { throw BackupError.invalidPackage }
        let manifestData = try BackupFiles.smallFile(package.appendingPathComponent("manifest.json"))
        let completeData = try BackupFiles.smallFile(package.appendingPathComponent("COMPLETE"))
        let complete = try JSONDecoder().decode(BackupComplete.self, from: completeData)
        let manifest = try JSONDecoder().decode(BackupManifest.self, from: manifestData)
        guard manifest.formatVersion == 1, UUID(uuidString: manifest.backupID) != nil,
              manifest.applicationID == DatabaseLocation.applicationIdentifier, manifest.databaseFilename == "learning.sqlite",
              manifest.schemaVersion == 2, manifest.createdAt >= 0,
              complete.backupID == manifest.backupID, complete.manifestSHA256 == hash(manifestData) else { throw BackupError.invalidPackage }
        let url = package.appendingPathComponent("learning.sqlite")
        let before = try BackupFiles.digestFile(url)
        guard before.bytes == manifest.databaseBytes, before.sha256 == manifest.databaseSHA256 else { throw BackupError.invalidPackage }
        // Header versions 1/1 establish no dependence on a missing WAL.
        let handle = try BackupFiles.regular(url); var header = [UInt8](repeating: 0, count: 100)
        let count = Darwin.read(handle, &header, 100); Darwin.close(handle)
        guard count == 100, header[18] == 1, header[19] == 1 else { throw BackupError.invalidPackage }
        let (identity, stats) = try inspect(url)
        guard identity.libraryID == manifest.libraryID, identity.activationID == manifest.activationID,
              identity.dataRevision == manifest.dataRevision, stats == manifest.statistics else { throw BackupError.invalidPackage }
        let after = try BackupFiles.digestFile(url)
        guard before.sha256 == after.sha256, before.bytes == after.bytes,
              try manifestData == BackupFiles.smallFile(package.appendingPathComponent("manifest.json")),
              try completeData == BackupFiles.smallFile(package.appendingPathComponent("COMPLETE")),
              Set(try FileManager.default.contentsOfDirectory(atPath: package.path)) == Set(names) else { throw BackupError.changedDuringValidation }
        return manifest
    }
}

enum BackupPoint: String, Sendable, CaseIterable { case partialCreated, snapshotComplete, manifestWritten, completeWritten, beforePublish, afterPublish }
struct BackupHooks: Sendable {
    var available: Int64? = nil
    var point: @Sendable (BackupPoint) throws -> Void = { _ in }
}
extension LearningStore {
    /// Creates a new package in an existing local destination directory. Never overwrites.
    public func createBackup(in directory: URL, backupID: UUID = UUID()) throws -> URL {
        try createBackup(in: directory, backupID: backupID, hooks: BackupHooks())
    }
    func createBackup(in directory: URL, backupID: UUID, hooks: BackupHooks) throws -> URL {
        try BackupService.create(from: db, in: directory, backupID: backupID, hooks: hooks)
    }
#if DEBUG
    @_spi(Testing) public func testBackupProcessExit(in directory: URL, backupID: UUID, phase: String, action: @escaping @Sendable () -> Void) throws -> URL {
        guard let root = ProcessInfo.processInfo.environment["B1_TEST_ROOT"], let point = BackupPoint(rawValue: phase) else { throw DatabaseError.invalidLocation }
        let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL
        guard db.url.resolvingSymlinksInPath().path.hasPrefix(base.path + "/"), directory.resolvingSymlinksInPath().path.hasPrefix(base.path + "/"),
              FileManager.default.fileExists(atPath: base.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        return try createBackup(in: directory, backupID: backupID, hooks: BackupHooks(point: { if $0 == point { action() } }))
    }
#endif
}

extension BackupService {
    static func create(from db: SQLiteConnection, in directory: URL, backupID: UUID, hooks: BackupHooks = BackupHooks()) throws -> URL {
        let parent = try BackupFiles.directory(directory); defer { Darwin.close(parent) }
        let id = backupID.uuidString
        let finalName = "EnglishDictation-\(id).edbackup"
        let final = directory.appendingPathComponent(finalName)
        // No pre-existing package is ever replaced, including retries.
        var statBuffer = stat()
        guard fstatat(parent, finalName, &statBuffer, AT_SYMLINK_NOFOLLOW) != 0 else { throw BackupError.conflict }
        guard errno == ENOENT else { throw BackupError.io(errno) }
        let stamp = UUID().uuidString
        let partialName = ".EnglishDictation-\(id)-\(stamp).partial"
        let workName = ".EnglishDictation-\(id)-\(stamp).work"
        let partial = directory.appendingPathComponent(partialName), work = directory.appendingPathComponent(workName)
        return try db.readTransaction {
            let pages = try db.scalar("PRAGMA page_count"), pageSize = try db.scalar("PRAGMA page_size")
            let size = pages.multipliedReportingOverflow(by: pageSize)
            guard !size.overflow, size.partialValue <= (Int64.max - 16777216) / 2 else { throw BackupError.insufficientSpace }
            let required = size.partialValue * 2 + 16777216
            let available = try hooks.available ?? BackupFiles.availableBytes(parent)
            guard available >= required else { throw BackupError.insufficientSpace }
            try BackupFiles.createDirectory(parent: parent, name: partialName)
            try hooks.point(.partialCreated)
            try BackupFiles.createDirectory(parent: parent, name: workName)
            // Keep SQLite's possible auxiliary artifacts outside the published three-file package.
            let scratch = work.appendingPathComponent("snapshot.sqlite")
            try DatabaseSnapshot.create(from: db, at: scratch)
            try BackupFiles.copyStandalone(scratch, to: partial.appendingPathComponent("learning.sqlite"))
            try hooks.point(.snapshotComplete)
            let database = partial.appendingPathComponent("learning.sqlite")
            let (identity, stats) = try BackupService.inspect(database)
            let digest = try BackupFiles.digestFile(database)
            let manifest = BackupManifest(formatVersion: 1, backupID: id, applicationID: DatabaseLocation.applicationIdentifier,
                                          createdAt: nowMilliseconds(), schemaVersion: identity.schemaVersion, libraryID: identity.libraryID,
                                          activationID: identity.activationID, dataRevision: identity.dataRevision, databaseFilename: "learning.sqlite",
                                          databaseBytes: digest.bytes, databaseSHA256: digest.sha256, statistics: stats)
            let data = try BackupService.encoded(manifest)
            try BackupFiles.write(data, at: partial.appendingPathComponent("manifest.json"))
            try hooks.point(.manifestWritten)
            try BackupFiles.write(BackupService.encoded(BackupComplete(backupID: id, manifestSHA256: BackupService.hash(data))), at: partial.appendingPathComponent("COMPLETE"))
            try hooks.point(.completeWritten)
            _ = try BackupService.validatePackage(partial)
            let dir = try BackupFiles.directory(partial)
            do { try BackupFiles.sync(dir); Darwin.close(dir) } catch { Darwin.close(dir); throw error }
            try hooks.point(.beforePublish)
            try BackupFiles.publish(parent: parent, partial: partialName, final: finalName)
            try BackupFiles.sync(parent)
            try hooks.point(.afterPublish)
            return final
        }
    }
}
