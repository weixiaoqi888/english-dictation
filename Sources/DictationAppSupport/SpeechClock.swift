import Foundation

@MainActor public protocol SpeechScheduledAction: AnyObject { func cancel() }

@MainActor public protocol SpeechClock {
    /// Must enqueue, never invoke inline, including when seconds == 0.
    func schedule(after seconds: TimeInterval,
                  action: @escaping @MainActor @Sendable () -> Void) -> any SpeechScheduledAction
}

@MainActor struct SystemSpeechClock: SpeechClock {
    func schedule(after seconds: TimeInterval,
                  action: @escaping @MainActor @Sendable () -> Void) -> any SpeechScheduledAction {
        SystemSpeechAction(seconds: seconds, action: action)
    }
}

@MainActor private final class SystemSpeechAction: SpeechScheduledAction {
    private let task: Task<Void, Never>
    init(seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) {
        task = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            action()
        }
    }
    func cancel() { task.cancel() }
}
