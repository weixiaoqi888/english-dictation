public enum SpellingAssessment: Equatable, Sendable {
    /// A hint, never dictionary certification.
    case noIssueDetected
    case suspect(reason: String)
    case unavailable(reason: String)
}
/// Implementations must be local and must not mutate or correct input.
public protocol SpellingChecking: Sendable {
    func assess(_ spelling: String) async -> SpellingAssessment
}
/// Default path works without system dictionaries, network or AppKit.
public struct UnavailableSpellingChecker: SpellingChecking {
    public init() {}
    public func assess(_ spelling: String) async -> SpellingAssessment {
        .unavailable(reason: "未启用已验证的离线拼写检查器；可人工确认原样导入。")
    }
}
