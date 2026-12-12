import Foundation

public struct BackupStatistics: Codable, Equatable, Sendable {
    public let a: Int64, b: Int64, c: Int64, total: Int64
    public let answers: Int64, sessions: Int64, sources: Int64, contents: Int64, pronunciationChecks: Int64, importBatches: Int64
    public let activeSessionID: String?, phase: String?, position: Int64?
}
public struct BackupManifest: Codable, Equatable, Sendable {
    public let formatVersion: Int
    public let backupID: String, applicationID: String
    public let createdAt: Int64, schemaVersion: Int
    public let libraryID: String, activationID: String, dataRevision: Int64
    public let databaseFilename: String, databaseBytes: Int64, databaseSHA256: String
    public let statistics: BackupStatistics
}
struct BackupComplete: Codable {
    let backupID: String
    let manifestSHA256: String
}
