import Foundation
import Combine
import DictationPersistence

@MainActor public final class LearningStatisticsModel: ObservableObject {
    public enum State: Equatable { case loading, loaded, failed }
    @Published public private(set) var state: State = .loading
    @Published public private(set) var snapshot: LearningHistoryStatistics?
    @Published public var range: LearningStatisticsRange = .week { didSet { if range != oldValue { reload() } } }
    private let load: @Sendable (LearningStatisticsRange, Date) async throws -> LearningHistoryStatistics
    private let now: @Sendable () -> Date
    private var active = false
    private var generation = UUID()
    private var task: Task<Void, Never>?

    public convenience init(service: StartupService) {
        self.init(load: { try await service.fetchLearningStatistics(range: $0, now: $1) })
    }
    init(load: @escaping @Sendable (LearningStatisticsRange, Date) async throws -> LearningHistoryStatistics,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.load = load; self.now = now
    }
    public func enter() { guard !active else { return }; active = true; reload() }
    public func reload() {
        guard active else { return }
        task?.cancel()
        let request = UUID(), range = range, date = now(); generation = request
        snapshot = nil; state = .loading
        task = Task { [weak self, load] in
            do {
                let value = try await load(range, date)
                guard let self, self.active, self.generation == request, !Task.isCancelled else { return }
                guard value.range == range else { self.state = .failed; return }
                self.snapshot = value; self.state = .loaded
            } catch {
                guard let self, self.active, self.generation == request, !Task.isCancelled else { return }
                self.snapshot = nil; self.state = .failed
            }
        }
    }
    public func leave() {
        active = false; generation = UUID(); task?.cancel(); task = nil
        snapshot = nil; state = .loading
    }
    deinit { task?.cancel() }
}
