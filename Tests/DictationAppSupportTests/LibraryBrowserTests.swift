import XCTest
import SwiftUI
import Darwin
import DictationDomain
@testable import DictationPersistence
@testable import DictationAppSupport

private actor LibraryLoader {
    var calls = 0
    private var pending: [Int: CheckedContinuation<LibrarySnapshot, Error>] = [:]
    func load() async throws -> LibrarySnapshot {
        calls += 1
        let id = calls
        return try await withCheckedThrowingContinuation { pending[id] = $0 }
    }
    func finish(_ id: Int, _ value: LibrarySnapshot?) {
        if let value { pending.removeValue(forKey: id)?.resume(returning: value) }
        else { pending.removeValue(forKey: id)?.resume(throwing: CoreError.notFound) }
    }
}

private actor DelayedLibraryProjection {
    private var pending: [String: CheckedContinuation<[WordRecord], Never>] = [:]
    func project(_ snapshot: LibrarySnapshot, _ query: String) async -> [WordRecord] {
        if query.isEmpty { return snapshot.wordsMatching() }
        return await withCheckedContinuation { pending[query] = $0 }
    }
    func waiting(_ query: String) -> Bool { pending[query] != nil }
    func finish(_ query: String, _ rows: [WordRecord]) { pending.removeValue(forKey: query)?.resume(returning: rows) }
}

extension LearningStore {
    fileprivate func browserSeed(_ count: Int) throws {
        try db.transaction {
            for n in 0..<count {
                var value = n, suffix = ""
                repeat { suffix = String(UnicodeScalar(97 + value % 26)!) + suffix; value /= 26 } while value > 0
                _ = try addWordInTransaction("Sample  " + suffix)
            }
        }
    }
    fileprivate func browserMeasuredRead() throws -> (LibrarySnapshot, Bool, Double) {
        let main = Thread.isMainThread, start = ContinuousClock.now
        let snapshot = try fetchLibrarySnapshot()
        let duration = start.duration(to: .now).components
        return (snapshot, main, Double(duration.seconds)*1000 + Double(duration.attoseconds)/1e15)
    }
    fileprivate func browserSetLegacyVersion() throws { try db.execute("UPDATE sessions SET answer_version=1") }
    fileprivate func browserAnswerVersion() throws -> Int64 { try db.rows("SELECT answer_version FROM sessions LIMIT 1")[0].int("answer_version") }
}

extension LibraryProjector {
    fileprivate func browserMeasuredProject(_ snapshot: LibrarySnapshot, query: String) -> ([WordRecord], Bool) {
        (project(snapshot, query: query), Thread.isMainThread)
    }
}

@MainActor final class LibraryBrowserTests: XCTestCase {
    private func row(_ spelling: String, group: WordGroup = .a, streak: Int = 0) throws -> WordRecord {
        WordRecord(id: UUID().uuidString, spelling: spelling, key: WordIdentity.identityKey(spelling), state: try LearningState(group: group, streak: streak))
    }
    private func snapshot(_ words: [WordRecord], library: String = "library", activation: String = "activation", revision: Int64 = 7) throws -> LibrarySnapshot {
        try LibrarySnapshot(identity: LibraryIdentity(libraryID: library, activationID: activation, schemaVersion: 2, dataRevision: revision),
            statistics: LibraryStatistics(a: words.filter { $0.state.group == .a }.count, b: words.filter { $0.state.group == .b }.count, c: words.filter { $0.state.group == .c }.count, total: words.count), words: words)
    }
    private func eventually(_ condition: @escaping @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<3000 { if condition() { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("State did not settle", file: file, line: line)
    }
    private func loaded(_ value: LibrarySnapshot) async -> LibraryModel {
        let model = LibraryModel(load: { value }); await model.enter()
        await eventually { model.state != .loading }; return model
    }
    private func waitFor(_ loader: LibraryLoader, _ calls: Int) async {
        for _ in 0..<3000 { if await loader.calls >= calls { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("Loader did not start")
    }
    private func waitFor(_ projector: DelayedLibraryProjection, _ query: String) async {
        for _ in 0..<3000 { if await projector.waiting(query) { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("Projection did not start")
    }
    private func fresh() throws -> URL {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        var p = root
        while p.path != "/" {
            guard p.standardizedFileURL.path == p.resolvingSymlinksInPath().path else { throw DatabaseError.invalidLocation }
            p.deleteLastPathComponent()
        }
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("learning.sqlite")
    }

    func testLoadingAndCompleteABCStatisticsAndStreaks() async throws {
        let words = try [row("Zebra"), row("Net  Worth", group: .b, streak: 1), row("don't", group: .b), row("Apple", group: .c)]
        let value = try snapshot(words), loader = LibraryLoader()
        let model = LibraryModel(load: { try await loader.load() })
        let task = Task { await model.enter() }; await waitFor(loader, 1)
        XCTAssertEqual(model.state, .loading); XCTAssertNil(model.snapshot)
        await loader.finish(1, value); await task.value; await eventually { model.state == .loaded }
        XCTAssertEqual(model.snapshot, value)
        XCTAssertEqual(model.snapshot?.statistics, LibraryStatistics(a: 1, b: 2, c: 1, total: 4))
        XCTAssertEqual(model.rows.map(\.spelling), ["Apple", "don't", "Net  Worth", "Zebra"])
        XCTAssertEqual(model.rows.filter { $0.state.group == .b }.map(\.state.streak), [0, 1])
        XCTAssertEqual(Set(model.rows.map(\.id)), Set(words.map(\.id)))
        model.leave()
    }
    func testEmptyLibraryRemainsEmptyWhenSearching() async throws {
        let model = await loaded(try snapshot([]))
        XCTAssertEqual(model.state, .empty); XCTAssertEqual(model.snapshot?.statistics.total, 0)
        model.query = "missing"; await eventually { model.state == .empty }; model.leave()
    }
    func testFailureRetryAndDuplicateEnter() async throws {
        let loader = LibraryLoader(), model = LibraryModel(load: { try await loader.load() })
        let first = Task { await model.enter() }; await waitFor(loader, 1)
        await model.enter(); await model.reload(); await loader.finish(1, nil); await first.value
        XCTAssertEqual(model.state, .failed); XCTAssertNil(model.snapshot); XCTAssertTrue(model.rows.isEmpty)
        let retry = Task { await model.reload() }; await waitFor(loader, 2)
        await loader.finish(2, try snapshot([row("Apple")])); await retry.value
        await eventually { model.state == .loaded }
        let calls = await loader.calls; XCTAssertEqual(calls, 2); model.leave()
    }
    func testNoMatchesAndClearRestoresFullSnapshot() async throws {
        let value = try snapshot([row("Apple"), row("Zebra")]), model = await loaded(value)
        model.query = "absent"; await eventually { model.state == .noSearchResults }
        XCTAssertEqual(model.snapshot, value); XCTAssertTrue(model.rows.isEmpty)
        model.query = ""; await eventually { model.state == .loaded }
        XCTAssertEqual(model.rows.count, 2); model.leave()
    }
    func testCaseWhitespaceRepeatedSpacesAndLiteralSubstring() async throws {
        let model = await loaded(try snapshot([row("Net  Worth"), row("networth"), row("Apple"), row("Pineapple"), row("take it easy")]))
        for (query, expected) in [("\t NET   W \n", ["Net  Worth"]), ("APPLE", ["Apple", "Pineapple"]), ("it ea", ["take it easy"]), ("net\tworth", []), ("  \n", ["Apple", "Net  Worth", "networth", "Pineapple", "take it easy"])] {
            model.query = query; await eventually { model.state != .loading }
            XCTAssertEqual(model.rows.map(\.spelling), expected)
        }
        model.leave()
    }
    func testSpecialSearchInputIsNeverRegexOrWildcard() async throws {
        let model = await loaded(try snapshot([row("don't"), row("self-control"), row("Apple")]))
        for query in [".*", "[", "a|d", "%", "_", "^", "a?", "\\"] {
            model.query = query; await eventually { model.state == .noSearchResults }; XCTAssertTrue(model.rows.isEmpty)
        }
        model.query = "'"; await eventually { model.state == .loaded }; XCTAssertEqual(model.rows.first?.spelling, "don't")
        model.query = "-"; await eventually { model.state == .loaded }; XCTAssertEqual(model.rows.first?.spelling, "self-control")
        model.leave()
    }
    func testOriginalSpellingLongPhraseAndStableOrderPreserved() async throws {
        let long = String(repeating: "Long  ", count: 80) + "Phrase"
        let value = try snapshot([row(long), row("don't"), row("Self-control"), row("Apple")])
        let model = await loaded(value)
        XCTAssertEqual(model.rows, value.wordsMatching())
        XCTAssertEqual(model.rows.first { $0.spelling == long }?.spelling.utf8.count, long.utf8.count)
        for _ in 0..<3 {
            model.query = "o"; await eventually { model.state != .loading }
            XCTAssertEqual(model.rows, value.wordsMatching("o"))
        }
        XCTAssertEqual(model.snapshot, value); model.leave()
    }
    func testLeaveDiscardsLateSuccessAndFailure() async throws {
        for success in [true, false] {
            let loader = LibraryLoader(), model = LibraryModel(load: { try await loader.load() })
            let task = Task { await model.enter() }; await waitFor(loader, 1); model.leave()
            await loader.finish(1, success ? try snapshot([row("Apple")]) : nil); await task.value
            XCTAssertNil(model.snapshot); XCTAssertTrue(model.rows.isEmpty); XCTAssertEqual(model.state, .loading)
        }
    }
    func testRapidReentryRejectsOldLibraryAndActivation() async throws {
        let loader = LibraryLoader(), model = LibraryModel(load: { try await loader.load() })
        let first = Task { await model.enter() }; await waitFor(loader, 1); model.leave()
        let next = Task { await model.enter() }; await waitFor(loader, 2)
        let latest = try snapshot([row("Zebra")], library: "new", activation: "new", revision: 8)
        await loader.finish(2, latest); await next.value; await eventually { model.state == .loaded }
        await loader.finish(1, try snapshot([row("Apple")])); await first.value
        XCTAssertEqual(model.snapshot, latest); XCTAssertEqual(model.rows, latest.wordsMatching()); model.leave()
    }
    func testContextInvalidationClearsLoadedSnapshot() async throws {
        let model = await loaded(try snapshot([row("Apple")]))
        model.invalidateLibraryContext()
        XCTAssertNil(model.snapshot); XCTAssertTrue(model.rows.isEmpty); XCTAssertEqual(model.state, .failed)
        model.leave()
    }
    func testContextInvalidationRejectsInFlightRead() async throws {
        let loader = LibraryLoader(), model = LibraryModel(load: { try await loader.load() })
        let task = Task { await model.enter() }; await waitFor(loader, 1)
        model.invalidateLibraryContext(); await loader.finish(1, try snapshot([row("Apple")])); await task.value
        XCTAssertNil(model.snapshot); XCTAssertEqual(model.state, .failed); model.leave()
    }
    func testOlderSearchCannotOverwriteLatestEvenWhenFinishingLast() async throws {
        let value = try snapshot([row("Apple"), row("Zebra")]), projector = DelayedLibraryProjection()
        let model = LibraryModel(load: { value }, project: { await projector.project($0, $1) })
        await model.enter(); await eventually { model.state == .loaded }
        model.query = "apple"; await waitFor(projector, "apple")
        model.query = "zebra"; await waitFor(projector, "zebra")
        await projector.finish("zebra", value.wordsMatching("zebra")); await eventually { model.state == .loaded }
        await projector.finish("apple", value.wordsMatching("apple"))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(model.rows.map(\.spelling), ["Zebra"]); model.leave()
    }
    func testOldActivationProjectionCannotOverwriteReload() async throws {
        let loader = LibraryLoader(), projector = DelayedLibraryProjection()
        let model = LibraryModel(load: { try await loader.load() }, project: { await projector.project($0, $1) })
        let first = Task { await model.enter() }; await waitFor(loader, 1)
        let old = try snapshot([row("Apple")]); await loader.finish(1, old); await first.value
        await eventually { model.state == .loaded }; model.query = "apple"; await waitFor(projector, "apple")
        model.invalidateLibraryContext(); model.query = ""
        let retry = Task { await model.reload() }; await waitFor(loader, 2)
        let new = try snapshot([row("Zebra")], activation: "reactivated")
        await loader.finish(2, new); await retry.value; await eventually { model.state == .loaded }
        await projector.finish("apple", old.wordsMatching("apple")); for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(model.snapshot, new); XCTAssertEqual(model.rows, new.wordsMatching()); model.leave()
    }
    func testNavigationOnlyAllowsLibraryFromHome() {
        let nav = LearningNavigation(); nav.openPractice(); nav.openLibrary(); XCTAssertEqual(nav.page, .practice)
        nav.home(); nav.openReview(); nav.openLibrary(); XCTAssertEqual(nav.page, .review)
        nav.home(); nav.openLibrary(); nav.openPractice(); nav.openReview(); XCTAssertEqual(nav.page, .library)
        nav.home(); XCTAssertEqual(nav.page, .home)
    }
    func testServiceCloseInvalidatesAndReentryReadsLatest() async throws {
        let url = try fresh(), seed = try LearningStore(databaseURL: url)
        _ = try await seed.addWord("Apple"); try await seed.close()
        let service = StartupService(databaseURL: url); _ = await service.inspect()
        let model = LibraryModel(service: service); await model.enter(); await eventually { model.state == .loaded }
        try await service.close(); await eventually { model.state == .failed }
        XCTAssertNil(model.snapshot); model.leave()
        let writer = try LearningStore(databaseURL: url, allowCreation: false)
        _ = try await writer.addWord("Zebra"); try await writer.close()
        _ = await service.inspect(); await model.enter(); await eventually { model.state == .loaded }
        XCTAssertEqual(model.rows.count, 2); model.leave(); try await service.close()
    }
    func testClosedServiceFailureIsNotEmptyLibrary() async throws {
        let service = StartupService(databaseURL: try fresh()), model = LibraryModel(service: service)
        await model.enter(); XCTAssertEqual(model.state, .failed); XCTAssertNil(model.snapshot); model.leave()
    }
    func testBrowsingPreservesV1V2AnsweringFeedbackAndAllBusinessData() async throws {
        for version in [1, 2] { for feedback in [false, true] {
            let url = try fresh(), seed = try LearningStore(databaseURL: url)
            let word = try await seed.addWord("Apple").word
            let source = SourceRecord(kind: "synthetic", name: "B3.6c1 isolated fixture")
            try await seed.saveSource(source)
            _ = try await seed.appendContent(wordID: word.id, meaning: ContentField("合成中文释义", sourceID: source.id))
            let session = try await seed.startOrResume()
            if version == 1 { try await seed.browserSetLegacyVersion() }
            if feedback { _ = try await seed.submit(sessionID: session.id, position: 0, submissionID: UUID().uuidString, rawInput: "wrong") }
            try await seed.close()
            let service = StartupService(databaseURL: url); _ = await service.inspect()
            let audit = try LearningStore(databaseURL: url, allowCreation: false)
            let beforeSession = try await audit.activeSession(), beforeIdentity = try await audit.libraryIdentity()
            let before = try RestoreCoordinator.logicalDigest(url)
            let model = LibraryModel(service: service); await model.enter(); await eventually { model.state == .loaded }
            for query in [" APP ", "missing", ""] { model.query = query; await eventually { model.state != .loading } }
            model.leave(); await model.enter(); await eventually { model.state == .loaded }; model.leave()
            let afterSession = try await audit.activeSession(), afterIdentity = try await audit.libraryIdentity()
            let answerVersion = try await audit.browserAnswerVersion()
            XCTAssertEqual(afterSession, beforeSession); XCTAssertEqual(afterIdentity, beforeIdentity)
            XCTAssertEqual(answerVersion, Int64(version)); XCTAssertEqual(try RestoreCoordinator.logicalDigest(url), before)
            try await service.close(); try await audit.close()
        } }
    }
    func testHostingLongPhrasesAndAllStatesWithoutAudioOrDictionary() async throws {
        let values = try [snapshot([]), snapshot([row(String(repeating: "Long  ", count: 80) + "Phrase"), row("don't"), row("self-control", group: .b, streak: 1)])]
        for value in values {
            let model = await loaded(value)
            for size in [NSSize(width: 680, height: 600), NSSize(width: 800, height: 700), NSSize(width: 1024, height: 768)] {
                let host = NSHostingView(rootView: PracticePageScroll { LibraryView(model: model, leave: {}) })
                host.frame = NSRect(origin: .zero, size: size); host.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(host.fittingSize.width, 0)
            }
            model.leave()
        }
        for fail in [false, true] {
            let empty = try snapshot([])
            let model = LibraryModel(load: { if fail { throw CoreError.notFound }; return empty })
            if fail { await model.enter() }
            let host = NSHostingView(rootView: PracticePageScroll { LibraryView(model: model, leave: {}) })
            host.frame = NSRect(x: 0, y: 0, width: 680, height: 600); host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0); model.leave()
        }
    }
    func testIsolatedPerformanceFullListAndRapidInputAtOneAndTenThousand() async throws {
        let evidence = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B36C1_EVIDENCE"]))
        var measurements: [[String: Any]] = []
        for count in [1000, 10000] {
            let url = try fresh(), seed = try LearningStore(databaseURL: url)
            try await seed.browserSeed(count); try await seed.close()
            let store = try LearningStore(databaseURL: url, allowCreation: false)
            let before = try RestoreCoordinator.logicalDigest(url)
            var usage = rusage(); getrusage(RUSAGE_SELF, &usage); let rss = usage.ru_maxrss
            var reads: [Double] = [], searches: [[String: Any]] = []
            let projector = LibraryProjector()
            for iteration in 0..<6 {
                let (value, main, ms) = try await store.browserMeasuredRead()
                XCTAssertFalse(main); XCTAssertEqual(value.words.count, count); reads.append(ms)
                for query in ["", " SAMPLE   A ", "absent.*"] {
                    let start = ContinuousClock.now
                    let (rows, projectionOnMain) = await projector.browserMeasuredProject(value, query: query)
                    XCTAssertFalse(projectionOnMain)
                    let d = start.duration(to: .now).components
                    let elapsed = Double(d.seconds)*1000 + Double(d.attoseconds)/1e15
                    XCTAssertEqual(rows, value.wordsMatching(query))
                    searches.append(["iteration": iteration, "query": query, "milliseconds": elapsed, "matches": rows.count])
                }
            }
            let loader = LibraryLoader(), model = LibraryModel(load: { try await loader.load() })
            let task = Task { await model.enter() }; await waitFor(loader, 1)
            let value = try await store.fetchLibrarySnapshot(); await loader.finish(1, value); await task.value
            await eventually { model.state == .loaded }; XCTAssertEqual(model.rows.count, count)
            for _ in 0..<20 { for query in ["sample", "absent", "a", " SAMPLE   A "] { model.query = query } }
            await eventually { model.state == .loaded }
            XCTAssertEqual(model.rows, value.wordsMatching("sample a"))
            let calls = await loader.calls; XCTAssertEqual(calls, 1)
            model.query = ""; await eventually { model.state == .loaded }; XCTAssertEqual(model.rows.count, count)
            model.leave(); XCTAssertEqual(try RestoreCoordinator.logicalDigest(url), before)
            getrusage(RUSAGE_SELF, &usage)
            measurements.append(["records": count, "queryMilliseconds": reads, "searches": searches, "rssBeforeBytes": rss, "rssAfterBytes": usage.ru_maxrss, "rapidInputCount": 80, "databaseLoadsDuringModelBrowsing": calls, "readOnMainThread": false, "projectionOnMainThread": false])
            try await store.close()
        }
        let result: [String: Any] = ["measurements": measurements, "os": ProcessInfo.processInfo.operatingSystemVersionString, "processors": ProcessInfo.processInfo.processorCount, "cache": "First query after reopen plus five repeats; OS caches not cleared; open validation excluded", "boundaries": "SQLite read on LearningStore actor (thread assertion); projection on separate LibraryProjector actor; await overhead included in projection timing; UI render excluded", "memory": "Whole-process peak RSS in bytes on macOS, not per-operation allocations", "uiScrollingMeasured": false]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: evidence.appendingPathComponent("library-browser-performance.json"), options: .withoutOverwriting)
    }
}
