import XCTest
import SwiftUI
@testable import DictationPersistence
@testable import DictationAppSupport

private actor StatisticsGate {
    var pending: [LearningStatisticsRange: CheckedContinuation<LearningHistoryStatistics, Error>] = [:]
    func wait(_ range: LearningStatisticsRange) async throws -> LearningHistoryStatistics {
        try await withCheckedThrowingContinuation { pending[range] = $0 }
    }
    func has(_ range: LearningStatisticsRange) -> Bool { pending[range] != nil }
    func finish(_ range: LearningStatisticsRange, _ value: LearningHistoryStatistics) { pending.removeValue(forKey: range)?.resume(returning: value) }
}
@MainActor final class LearningStatisticsUITests: XCTestCase {
    private func sample(_ range: LearningStatisticsRange, count: Int64 = 2) -> LearningHistoryStatistics {
        LearningHistoryStatistics(range: range, start: nil, through: Date(timeIntervalSince1970: 100), timeZoneIdentifier: "UTC", answers: count, correct: count / 2, completedSessions: 1)
    }
    private func eventually(_ check: @escaping @MainActor () async -> Bool) async {
        for _ in 0..<2000 { if await check() { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("Statistics did not settle")
    }
    func testQuickRangeChangeRejectsLateOldResult() async {
        let gate = StatisticsGate(), model = LearningStatisticsModel(load: { range, _ in try await gate.wait(range) })
        model.enter(); await eventually { await gate.has(.week) }
        model.range = .all; XCTAssertNil(model.snapshot)
        await eventually { await gate.has(.all) }
        await gate.finish(.all, sample(.all, count: 20)); await eventually { model.state == .loaded }
        await gate.finish(.week, sample(.week))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.snapshot?.answers, 20); XCTAssertEqual(model.snapshot?.range, .all)
        model.leave()
    }
    func testLeaveRejectsLateResultAndReentryLoadsAgain() async {
        let gate = StatisticsGate(), model = LearningStatisticsModel(load: { range, _ in try await gate.wait(range) })
        model.enter(); await eventually { await gate.has(.week) }
        model.leave(); await gate.finish(.week, sample(.week))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(model.snapshot)
        model.enter(); await eventually { await gate.has(.week) }
        await gate.finish(.week, sample(.week, count: 6)); await eventually { model.state == .loaded }
        XCTAssertEqual(model.snapshot?.answers, 6); model.leave()
    }
    func testFailureDoesNotMasqueradeAsEmptyStatistics() async {
        let model = LearningStatisticsModel(load: { _, _ in throw RestoreError.busy })
        model.enter(); await eventually { model.state == .failed }
        XCTAssertNil(model.snapshot); model.reload(); await eventually { model.state == .failed }
        model.leave()
    }
    func testMismatchedRangeFailsAndEmptyValidResultLoads() async {
        let wrong = sample(.all)
        let model = LearningStatisticsModel(load: { _, _ in wrong })
        model.enter(); await eventually { model.state == .failed }; XCTAssertNil(model.snapshot); model.leave()
        let empty = sample(.week, count: 0)
        let good = LearningStatisticsModel(load: { _, _ in empty })
        good.enter(); await eventually { good.state == .loaded }
        XCTAssertNil(good.snapshot?.accuracy); good.leave()
    }
    func testNavigationOnlyEntersFromHome() {
        let nav = LearningNavigation()
        nav.openPractice(); nav.openStatistics(); XCTAssertEqual(nav.page, .practice)
        nav.home(); nav.openStatistics(); XCTAssertEqual(nav.page, .statistics)
        nav.openPractice(); nav.openLibrary(); XCTAssertEqual(nav.page, .statistics)
        nav.home(); XCTAssertEqual(nav.page, .home)
    }
    func testViewBuildsForLoadedAndFailedStates() async {
        let value = sample(.week)
        let model = LearningStatisticsModel(load: { _, _ in value })
        model.enter(); await eventually { model.state == .loaded }
        let view = NSHostingView(rootView: LearningStatisticsView(model: model, leave: {}))
        XCTAssertGreaterThan(view.fittingSize.height, 0); model.leave()
        let failed = LearningStatisticsModel(load: { _, _ in throw RestoreError.busy })
        failed.enter(); await eventually { failed.state == .failed }
        let errorView = NSHostingView(rootView: LearningStatisticsView(model: failed, leave: {}))
        XCTAssertGreaterThan(errorView.fittingSize.height, 0); failed.leave()
    }
    func testServiceReopensAndReadsAuthoritativeStatistics() async throws {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        guard root.path == root.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let url = root.appendingPathComponent(UUID().uuidString).appendingPathComponent("learning.sqlite")
        let store = try LearningStore(databaseURL: url); _ = try await store.addWord("apple")
        let s = try await store.startOrResume()
        _ = try await store.submit(sessionID: s.id, position: 0, submissionID: UUID().uuidString, rawInput: "xyz")
        try await store.close()
        let service = StartupService(databaseURL: url)
        guard case .ready = await service.inspect() else { XCTFail(); return }
        let stats = try await service.fetchLearningStatistics(range: .all)
        XCTAssertEqual(stats.answers, 1); XCTAssertEqual(stats.incorrect, 1); XCTAssertEqual(stats.completedSessions, 0)
        try await service.close()
        do { _ = try await service.fetchLearningStatistics(range: .all); XCTFail() } catch {}
    }
}
