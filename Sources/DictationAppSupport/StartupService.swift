import Foundation
import DictationPersistence
import DictationDomain
import DictationImport

public enum StartupState: Equatable, Sendable {
    case welcome
    case ready(statistics: LibraryStatistics, hasSession: Bool)
    case blocked(String)
}

/// Owns the connection; UI never receives a mutable store or implements learning rules.
public actor StartupService {
    public let databaseURL: URL
    nonisolated let practiceExamples = PracticeExampleCache()
    private var store: LearningStore?
    private var maintenance = false
    private var libraryGeneration = UUID()
    private var libraryObservers: [UUID: AsyncStream<Void>.Continuation] = [:]
    public init(databaseURL: URL) { self.databaseURL = databaseURL }

    public static func resolvedURL(arguments: [String]) throws -> URL {
        #if DEBUG
        if let index = arguments.firstIndex(of: "--acceptance-root") {
            guard arguments.indices.contains(index + 1), arguments[index + 1].hasPrefix("/") else {
                throw DatabaseError.invalidLocation
            }
            let root = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            let real = try DatabaseLocation.userDatabaseURL().deletingLastPathComponent()
            guard root.standardizedFileURL == root.resolvingSymlinksInPath().standardizedFileURL,
                  !root.path.hasPrefix(real.path),
                  FileManager.default.fileExists(atPath: root.appendingPathComponent(".b3-acceptance-root").path) else {
                throw DatabaseError.invalidLocation
            }
            return root.appendingPathComponent("library/learning.sqlite")
        }
        #endif
        return try DatabaseLocation.userDatabaseURL()
    }

    private func isFresh() throws -> Bool {
        let fm = FileManager.default
        guard databaseURL.isFileURL,
              databaseURL.standardizedFileURL == databaseURL.resolvingSymlinksInPath().standardizedFileURL else {
            throw DatabaseError.invalidLocation
        }
        let parent = databaseURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) { return true }
        return try fm.contentsOfDirectory(atPath: parent.path).isEmpty
    }

    public func inspect() async -> StartupState {
        do {
            if try isFresh() { return .welcome }
            return try await open(allowCreation: false)
        } catch { return .blocked(String(describing: error)) }
    }

    public func createConfirmedLibrary() async -> StartupState {
        do {
            // Recheck at click time. Existing evidence is never treated as a fresh installation.
            guard try isFresh() else { throw RestoreError.uncertainState }
            return try await open(allowCreation: true)
        } catch { return .blocked(String(describing: error)) }
    }

    private func open(allowCreation: Bool) async throws -> StartupState {
        guard !maintenance else { throw RestoreError.busy }
        let opened: LearningStore
        if let store { opened = store }
        else {
            opened = try LearningStore(databaseURL: databaseURL, allowCreation: allowCreation)
            store = opened
        }
        let statistics = try await opened.fetchLibraryStatistics()
        let active = try await opened.activeSession()
        return .ready(statistics: statistics, hasSession: active != nil)
    }

    public func close() async throws {
        guard !maintenance else { throw RestoreError.busy }
        libraryGeneration = UUID()
        practiceExamples.clear()
        for observer in libraryObservers.values { observer.yield(()) }
        if let store { try await store.close() }
        store = nil
    }

    private func learningStore() throws -> LearningStore {
        guard !maintenance else { throw RestoreError.busy }
        guard let store else { throw CoreError.notFound }
        return store
    }

    public func startPractice() async throws -> SessionSnapshot {
        try await learningStore().startOrResume()
    }

    public func submitPractice(sessionID: String, position: Int, submissionID: String, input: String) async throws -> SessionSnapshot {
        let opened = try learningStore()
        _ = try await opened.submit(sessionID: sessionID, position: position, submissionID: submissionID, rawInput: input)
        return try await opened.session(id: sessionID)
    }

    public func advancePractice(sessionID: String, position: Int) async throws -> SessionSnapshot {
        try await learningStore().advance(sessionID: sessionID, expectedPosition: position)
    }

    public func fetchLearningStatistics(range: LearningStatisticsRange, now: Date = Date()) async throws -> LearningHistoryStatistics {
        let request = libraryGeneration
        let result = try await learningStore().fetchLearningStatistics(range: range, now: now)
        guard request == libraryGeneration else { throw CoreError.notFound }
        return result
    }

    public func fetchBReviewSnapshot() async throws -> BReviewSnapshot {
        try await learningStore().fetchBReviewSnapshot()
    }

    public func fetchLibrarySnapshot() async throws -> LibrarySnapshot {
        let request = libraryGeneration
        let snapshot = try await learningStore().fetchLibrarySnapshot()
        guard request == libraryGeneration else { throw CoreError.notFound }
        return snapshot
    }

    public func bindImportPreview(_ file: ImportPreview) async throws -> DatabaseImportPreview {
        let request = libraryGeneration
        let preview = try await learningStore().bindImportPreview(file)
        guard request == libraryGeneration else { throw DatabaseImportError.wrongDatabase }
        return preview
    }

    /// Data revisions may advance after export; changing library/activation invalidates it.
    func validateExportContext(_ identity: LibraryIdentity) async throws {
        let generation = libraryGeneration
        let current = try await learningStore().libraryIdentity()
        guard generation == libraryGeneration, current.libraryID == identity.libraryID,
              current.activationID == identity.activationID else { throw DatabaseImportError.wrongDatabase }
    }

    public func confirmImport(_ request: DatabaseImportRequest) async throws -> ImportResult {
        try await learningStore().confirmImport(request)
    }

    public func importReceipt(requestID: String, confirmationSHA256: String) async throws -> ImportResult? {
        try await learningStore().importReceipt(requestID: requestID, confirmationSHA256: confirmationSHA256)
    }

    /// Subscribe before reading. Closing the service invalidates every displayed library.
    /// Any future in-app restore/switch must invalidate this context before replacing it.
    func libraryInvalidations() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        libraryObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeLibraryObserver(id) }
        }
        return stream
    }

    private func removeLibraryObserver(_ id: UUID) { libraryObservers[id] = nil }

    public func practiceContent(id: String) async throws -> WordContent {
        try await learningStore().content(id: id)
    }

    public func createFullBackup(in directory: URL) async throws -> URL {
        let opened = try learningStore()
        maintenance = true; defer { maintenance = false }
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        let package = try await opened.createBackup(in: directory)
        _ = try BackupService.validate(at: package)
        return package
    }

    func prepareFullRestore(from package: URL) async throws -> RestoreSelection {
        let opened = try learningStore()
        maintenance = true; defer { maintenance = false }
        let scoped = package.startAccessingSecurityScopedResource()
        defer { if scoped { package.stopAccessingSecurityScopedResource() } }
        let manifest = try BackupService.validate(at: package)
        guard try await opened.activeSession() == nil else { throw RestoreError.activeSession }
        let current = try await opened.libraryIdentity()
        return RestoreSelection(url: package, manifest: manifest, current: current)
    }

    func restoreFullBackup(_ selection: RestoreSelection) async throws -> RestoreResult {
        let opened = try learningStore()
        maintenance = true; defer { maintenance = false }
        let scoped = selection.url.startAccessingSecurityScopedResource()
        defer { if scoped { selection.url.stopAccessingSecurityScopedResource() } }
        // Revalidate both sides at execution time, not merely while showing confirmation.
        guard try BackupService.validate(at: selection.url) == selection.manifest,
              try await opened.libraryIdentity() == selection.current else { throw DatabaseImportError.wrongDatabase }
        guard try await opened.activeSession() == nil else { throw RestoreError.activeSession }
        libraryGeneration = UUID()
        practiceExamples.clear()
        for observer in libraryObservers.values { observer.yield(()) }
        store = nil
        try await opened.close()
        // Runs on this service actor, not MainActor. Existing coordinator owns protection/rollback.
        return try RestoreCoordinator.restore(from: selection.url, to: databaseURL)
    }
}
