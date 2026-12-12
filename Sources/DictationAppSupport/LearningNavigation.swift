import Combine

/// Only home can open either destination; never overlay the active blind practice page.
@MainActor public final class LearningNavigation: ObservableObject {
    public enum Page: Equatable { case home, practice, review, library, statistics }
    @Published public private(set) var page: Page = .home
    public init() {}
    public func openPractice() { guard page == .home else { return }; page = .practice }
    public func openReview() { guard page == .home else { return }; page = .review }
    public func openLibrary() { guard page == .home else { return }; page = .library }
    public func openStatistics() { guard page == .home else { return }; page = .statistics }
    public func home() { page = .home }
}
