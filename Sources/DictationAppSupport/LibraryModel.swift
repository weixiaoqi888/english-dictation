import Foundation
import Combine
import DictationDomain
import DictationPersistence

public enum LibraryState: Equatable, Sendable { case loading, loaded, empty, noSearchResults, failed }

/// A separate actor executor, not MainActor. Reuses the accepted in-memory query.
actor LibraryProjector {
    func project(_ snapshot: LibrarySnapshot, query: String) -> [WordRecord] {
        guard !Task.isCancelled else { return [] }
        return snapshot.wordsMatching(query)
    }
}

@MainActor public final class LibraryModel: ObservableObject {
    @Published public private(set) var state: LibraryState = .loading
    @Published public private(set) var snapshot: LibrarySnapshot?
    @Published public private(set) var rows: [WordRecord] = []
    @Published public var query = "" { didSet { project() } }
    @Published public private(set) var isLoading = false
    private let load: @Sendable () async throws -> LibrarySnapshot
    private let projectRows: @Sendable (LibrarySnapshot, String) async -> [WordRecord]
    private let invalidations: (@Sendable () async -> AsyncStream<Void>)?
    private var active = false
    private var generation = UUID()
    private var projectionID = UUID()
    private var projection: Task<Void, Never>?
    private var observation: Task<Void, Never>?

    public convenience init(service: StartupService) {
        self.init(load: { try await service.fetchLibrarySnapshot() },
                  invalidations: { await service.libraryInvalidations() })
    }

    init(load: @escaping @Sendable () async throws -> LibrarySnapshot,
         invalidations: (@Sendable () async -> AsyncStream<Void>)? = nil,
         project: (@Sendable (LibrarySnapshot, String) async -> [WordRecord])? = nil) {
        self.load = load
        self.invalidations = invalidations
        let projector = LibraryProjector()
        self.projectRows = project ?? { await projector.project($0, query: $1) }
    }

    public func enter() async {
        guard !active else { return }
        active = true
        let entry = UUID(); generation = entry
        query = ""
        if let invalidations {
            let stream = await invalidations()
            guard active, generation == entry, !Task.isCancelled else { return }
            observation = Task { [weak self] in
                for await _ in stream {
                    guard !Task.isCancelled else { return }
                    self?.invalidateLibraryContext()
                }
            }
        }
        guard active, generation == entry, !Task.isCancelled else { return }
        await reload()
    }

    public func reload() async {
        guard active, !isLoading else { return }
        resetResults()
        let request = generation
        isLoading = true
        do {
            let value = try await load()
            guard active, generation == request, !Task.isCancelled else { return }
            snapshot = value; isLoading = false; project()
        } catch {
            guard active, generation == request, !Task.isCancelled else { return }
            isLoading = false; state = .failed
        }
    }

    public func leave() {
        active = false
        observation?.cancel(); observation = nil
        resetResults()
    }

    /// Also rejects in-flight reads/projections from an earlier library or activation.
    func invalidateLibraryContext() {
        guard active else { return }
        resetResults(); state = .failed
    }

    private func resetResults() {
        generation = UUID(); projectionID = UUID()
        projection?.cancel(); projection = nil
        isLoading = false; snapshot = nil; rows = []; state = .loading
    }

    private func project() {
        guard active, let snapshot else { return }
        projection?.cancel()
        let token = UUID(), request = generation, query = query
        projectionID = token
        // Never label an earlier query's rows/count as the current result.
        rows = []; state = .loading
        projection = Task { [weak self, projectRows] in
            guard !Task.isCancelled else { return }
            let result = await projectRows(snapshot, query)
            guard let self, !Task.isCancelled, self.active,
                  self.generation == request, self.projectionID == token,
                  self.snapshot?.identity == snapshot.identity else { return }
            self.rows = result
            self.state = snapshot.words.isEmpty ? .empty : (result.isEmpty ? .noSearchResults : .loaded)
        }
    }
}
