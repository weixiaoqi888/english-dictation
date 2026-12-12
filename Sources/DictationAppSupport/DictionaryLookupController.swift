import Foundation
import Combine
import CoreServices

public enum DictionaryLookupState: Sendable, Equatable {
    case idle, loading, available, noResult, failed, timedOut, busy
}

// Synchronous by design. Only DictionaryQuerySlot may invoke a provider.
protocol DictionaryDefinitionProvider: Sendable {
    func definition(for correctSpelling: String) throws -> String?
}

private struct SystemDictionaryProvider: DictionaryDefinitionProvider {
    func definition(for correctSpelling: String) throws -> String? {
        DCSCopyTextDefinition(nil, correctSpelling as CFString,
            CFRange(location: 0, length: (correctSpelling as NSString).length))?.takeRetainedValue() as String?
    }
}

protocol DictionaryWorkExecutor: Sendable {
    func execute(_ work: @escaping @Sendable () -> Void)
}
private final class DictionarySerialExecutor: DictionaryWorkExecutor, @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.englishdictation.dictionary")
    func execute(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }
}

struct DictionaryQueryResult: Sendable {
    let state: DictionaryLookupState
    let text: String
    let pieces: [DictionaryReadingPiece]
}

// The production instance is process-wide, including across separate controllers/windows.
// Timeout never releases this slot; only return from the synchronous call does.
final class DictionaryQuerySlot: @unchecked Sendable {
    static let system = DictionaryQuerySlot(provider: SystemDictionaryProvider(), executor: DictionarySerialExecutor())
    private let lock = NSLock()
    private var occupied = false
    private let provider: any DictionaryDefinitionProvider
    private let executor: any DictionaryWorkExecutor
    init(provider: any DictionaryDefinitionProvider, executor: any DictionaryWorkExecutor) {
        self.provider = provider; self.executor = executor
    }
    func start(word: String, completion: @escaping @Sendable (DictionaryQueryResult) -> Void) -> Bool {
        lock.lock()
        guard !occupied else { lock.unlock(); return false }
        occupied = true
        lock.unlock()
        executor.execute { [self] in
            let result: DictionaryQueryResult
            do {
                let text = try provider.definition(for: word) ?? ""
                result = DictionaryQueryResult(state: text.isEmpty ? .noResult : .available,
                    text: text, pieces: DictionaryReadingLayout.pieces(text))
            } catch {
                // Never publish arbitrary error descriptions: they may contain source text.
                result = DictionaryQueryResult(state: .failed, text: "", pieces: [])
            }
            lock.lock(); occupied = false; lock.unlock()
            completion(result)
        }
        return true
    }
}

@MainActor protocol DictionaryDeadline {
    func cancel()
}
@MainActor protocol DictionaryClock {
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> any DictionaryDeadline
}
@MainActor private final class SystemDictionaryDeadline: DictionaryDeadline {
    let task: Task<Void, Never>
    init(seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) {
        task = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            action()
        }
    }
    func cancel() { task.cancel() }
}
@MainActor private struct SystemDictionaryClock: DictionaryClock {
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> any DictionaryDeadline {
        SystemDictionaryDeadline(seconds: seconds, action: action)
    }
}

/// Transient display state only. No store, persistence, logging, or learning mutations.
/// The host must pass its committed question's correct spelling, never the submitted answer.
@MainActor public final class DictionaryLookupController: ObservableObject {
    @Published public private(set) var state: DictionaryLookupState = .idle
    @Published public private(set) var text = ""
    @Published public private(set) var pieces: [DictionaryReadingPiece] = []
    private let slot: DictionaryQuerySlot
    private let clock: any DictionaryClock
    private var deadline: (any DictionaryDeadline)?
    private var token: UUID?
    public init() { slot = .system; clock = SystemDictionaryClock() }
    init(slot: DictionaryQuerySlot, clock: any DictionaryClock) { self.slot = slot; self.clock = clock }

    public func lookup(correctSpelling: String) {
        lookup(correctSpelling: correctSpelling, completion: { _ in })
    }

    func lookup(correctSpelling: String, completion: @escaping @MainActor (DictionaryQueryResult) -> Void) {
        invalidate()
        let word = correctSpelling.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else {
            completion(DictionaryQueryResult(state: .noResult, text: "", pieces: [])); return
        }
        let request = UUID()
        token = request
        state = .loading
        let accepted = slot.start(word: word) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.token == request, self.state == .loading else { return }
                self.deadline?.cancel(); self.deadline = nil; self.token = nil
                self.text = result.text; self.pieces = result.pieces
                self.state = result.state
                completion(result)
            }
        }
        guard accepted else {
            token = nil; state = .busy
            completion(DictionaryQueryResult(state: .busy, text: "", pieces: [])); return
        }
        deadline = clock.schedule(after: 2) { [weak self] in
            guard let self, self.token == request, self.state == .loading else { return }
            self.token = nil; self.deadline = nil
            self.text = ""; self.pieces = []; self.state = .timedOut
            completion(DictionaryQueryResult(state: .timedOut, text: "", pieces: []))
        }
    }

    /// Call on next question, page removal, window close, or restored-library context change.
    /// Invalidates UI delivery without pretending to cancel an active system call.
    public func invalidate() {
        token = nil; deadline?.cancel(); deadline = nil
        text = ""; pieces = []; state = .idle
    }
}
