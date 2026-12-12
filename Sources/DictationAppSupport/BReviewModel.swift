import Foundation
import Combine
import DictationDomain
import DictationPersistence

public enum BReviewSort: String, CaseIterable, Sendable { case mistakes, alphabet }
public enum BReviewState: Equatable, Sendable { case loading, loaded, empty, noSearchResults, failed }

/// CPU-only projection; no connection, learning mutation or audio dependency.
actor BReviewProjector {
    func project(_ rows: [BReviewWord], query: String, sort: BReviewSort) -> [BReviewWord] {
        return rows.filter { WordIdentity.matchesSearch($0.spelling, query: query) }.sorted {
            if sort == .mistakes, $0.wrongCount != $1.wrongCount { return $0.wrongCount > $1.wrongCount }
            if $0.key != $1.key { return $0.key < $1.key }
            return $0.wordID < $1.wordID
        }
    }
}

@MainActor public final class BReviewModel: ObservableObject {
    @Published public private(set) var state: BReviewState = .loading
    @Published public private(set) var snapshot: BReviewSnapshot?
    @Published public private(set) var rows: [BReviewWord] = []
    @Published public var query = "" { didSet { project() } }
    @Published public var sort: BReviewSort = .mistakes { didSet { project() } }
    @Published public private(set) var isLoading = false
    private let load: @Sendable () async throws -> BReviewSnapshot
    private let projector = BReviewProjector()
    private var active = false
    private var generation = UUID()
    private var projectionID = UUID()
    private var projection: Task<Void, Never>?

    public init(service: StartupService) { load = { try await service.fetchBReviewSnapshot() } }
    init(load: @escaping @Sendable () async throws -> BReviewSnapshot) { self.load = load }

    public func enter() async {
        guard !active else { return }
        active = true; query = ""; sort = .mistakes
        await reload()
    }
    public func reload() async {
        guard active, !isLoading else { return }
        let request = UUID(); generation = request
        projection?.cancel(); projectionID = UUID()
        isLoading = true; state = .loading; snapshot = nil; rows = []
        do {
            let value = try await load()
            guard active, generation == request else { return }
            snapshot = value; isLoading = false; project()
        } catch {
            guard active, generation == request else { return }
            isLoading = false; state = .failed; snapshot = nil; rows = []
        }
    }
    public func leave() {
        active = false; generation = UUID(); projectionID = UUID()
        projection?.cancel(); projection = nil
        isLoading = false; snapshot = nil; rows = []; state = .loading
    }
    private func project() {
        guard active, let snapshot else { return }
        projection?.cancel()
        let token = UUID(), request = generation, query = query, sort = sort
        projectionID = token
        projection = Task { [weak self, projector] in
            guard !Task.isCancelled else { return }
            let result = await projector.project(snapshot.rows, query: query, sort: sort)
            guard let self, !Task.isCancelled, self.active,
                  self.generation == request, self.projectionID == token else { return }
            self.rows = result
            self.state = snapshot.rows.isEmpty ? .empty : (result.isEmpty ? .noSearchResults : .loaded)
        }
    }
}
