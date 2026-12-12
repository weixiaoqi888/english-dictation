import Foundation
import Darwin

public enum RestoreError: Error, Equatable, Sendable {
    case busy, activeSession, uncertainState, missingDatabase, incompatibleState
}
// One recursive gate covers synchronous operations, whole transactions and connection close.
// OS leases cover the lifetime of managed connections in other processes.
final class AccessLease: @unchecked Sendable {
    let fd: Int32
    init(_ url: URL, exclusive: Bool) throws {
        fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw BackupError.io(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(fd); throw BackupError.unsafePath
        }
        guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            Darwin.close(fd); throw RestoreError.busy
        }
    }
    deinit { flock(fd, LOCK_UN); Darwin.close(fd) }
}
private final class WeakConnection {
    weak var value: SQLiteConnection?
    init(_ value: SQLiteConnection) { self.value = value }
}
enum DatabaseAccessCoordinator {
    static let gate = NSRecursiveLock()
    nonisolated(unsafe) private static var connections: [WeakConnection] = [] // protected by gate
    static func directory(_ url: URL) -> URL { url.deletingLastPathComponent() }
    static func lockURL(_ url: URL) -> URL { directory(url).appendingPathComponent(".\(url.lastPathComponent).access.lock") }
    static func stateURL(_ url: URL) -> URL { directory(url).appendingPathComponent(".\(url.lastPathComponent).store-state.json") }
    static func recoveryURL(_ url: URL) -> URL { directory(url).appendingPathComponent(".\(url.lastPathComponent).recovery") }
    static func prepareParent(_ url: URL) throws {
        guard url.isFileURL, url.standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path else { throw BackupError.unsafePath }
        try FileManager.default.createDirectory(at: directory(url), withIntermediateDirectories: true)
        let fd = try BackupFiles.directory(directory(url)); Darwin.close(fd)
    }
    static func closeManaged(_ url: URL) throws {
        connections = connections.filter { $0.value != nil }
        for connection in connections.compactMap(\.value) where connection.url.standardizedFileURL == url.standardizedFileURL {
            try connection.close()
        }
    }
    static func open(_ url: URL, plan: [Migration], beforeInitialization: () throws -> Void = {}) throws -> SQLiteConnection {
        gate.lock(); defer { gate.unlock() }
        try prepareParent(url)
        // Creation and its state publication must have one owner across processes.
        // Recheck existence/state below after taking the lease; a competing creator may
        // have completed between this observation and lock acquisition.
        var lease: AccessLease? = try AccessLease(lockURL(url), exclusive: !RestoreFiles.exists(url))
        if try RestoreCoordinator.hasPending(url) {
            lease = nil
            try closeManaged(url)
            lease = try AccessLease(lockURL(url), exclusive: true)
            try RestoreCoordinator.recoverPending(url)
            // Keep the exclusive lease through opening/validation, then downgrade.
        }
        let fm = FileManager.default
        let statePath = stateURL(url)
        let exists = fm.fileExists(atPath: url.path)
        let prior = try StoreState.read(at: statePath)
        let hasRecoveryEvidence = !(try RestoreCoordinator.operations(url)).isEmpty
        if !exists && (prior != nil || hasRecoveryEvidence) { throw RestoreError.missingDatabase }
        if prior?.initialized == false { throw RestoreError.uncertainState }
        // First-creation intent prevents automatic reinitialization after a partial initialization.
        if prior == nil && !exists {
            try beforeInitialization()
            try StoreState(initialized: false, libraryID: nil, activationID: nil).save(at: statePath)
        }
        let db = try MigrationRunner.open(url, plan: plan)
        do {
            let state = try StoreState.current(db)
            if let prior, let activation = prior.activationID {
                guard activation == state.activationID, prior.libraryID == state.libraryID else { throw RestoreError.incompatibleState }
            }
            try state.save(at: statePath)
            guard let lease, flock(lease.fd, LOCK_SH | LOCK_NB) == 0 else { throw RestoreError.busy }
            db.accessLease = lease
            connections.append(WeakConnection(db))
            return db
        } catch { try? db.close(); throw error }
    }
}
#if DEBUG
extension LearningStore {
    @_spi(Testing) public static func testHoldInitialization(at url: URL, action: () throws -> Void) throws {
        guard let path = ProcessInfo.processInfo.environment["B1_TEST_ROOT"] else { throw DatabaseError.invalidLocation }
        let base = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: base.appendingPathComponent(".b1-test-root").path),
              url.resolvingSymlinksInPath().path.hasPrefix(base.path + "/") else { throw DatabaseError.invalidLocation }
        let db = try DatabaseAccessCoordinator.open(url, plan: MigrationRunner.productionPlan(), beforeInitialization: action)
        try db.close()
    }
}
#endif
struct StoreState: Codable {
    var formatVersion = 1
    let initialized: Bool
    let libraryID: String?
    let activationID: String?
    static func read(at url: URL) throws -> StoreState? {
        guard RestoreFiles.exists(url) else { return nil }
        let value = try JSONDecoder().decode(Self.self, from: BackupFiles.smallFile(url))
        guard value.formatVersion == 1 else { throw RestoreError.uncertainState }
        return value
    }
    static func current(_ db: SQLiteConnection) throws -> StoreState {
        if try db.scalar("PRAGMA user_version") < 2 { return StoreState(initialized: true, libraryID: nil, activationID: nil) }
        guard let row = try db.rows("SELECT library_id,activation_id FROM library_metadata").first else { throw RestoreError.uncertainState }
        return try StoreState(initialized: true, libraryID: row.text("library_id"), activationID: row.text("activation_id"))
    }
    func save(at url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".state-\(UUID().uuidString).tmp")
        try BackupFiles.write(BackupService.encoded(self), at: temp)
        // Atomic state pointer replacement; immutable recovery decisions remain authoritative.
        guard rename(temp.path, url.path) == 0 else { throw BackupError.io(errno) }
        try RestoreFiles.syncDirectory(url.deletingLastPathComponent())
    }
}
