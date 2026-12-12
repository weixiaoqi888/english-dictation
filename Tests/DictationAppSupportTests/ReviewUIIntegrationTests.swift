import XCTest
import SwiftUI
import DictationDomain
@testable import DictationPersistence
@testable import DictationAppSupport

private actor ReviewLoader {
    var calls = 0
    var pending: [Int: CheckedContinuation<BReviewSnapshot, Error>] = [:]
    func load() async throws -> BReviewSnapshot {
        calls += 1
        let id = calls
        return try await withCheckedThrowingContinuation { pending[id] = $0 }
    }
    func finish(_ id: Int, _ value: BReviewSnapshot?) {
        if let value { pending.removeValue(forKey: id)?.resume(returning: value) }
        else { pending.removeValue(forKey: id)?.resume(throwing: CoreError.notFound) }
    }
}

@MainActor final class ReviewUIIntegrationTests: XCTestCase {
    private func row(_ id: String, _ word: String, _ count: Int64 = 1, _ streak: Int = 0) -> BReviewWord {
        BReviewWord(wordID: id, spelling: word, key: WordIdentity.comparisonKey(word), wrongCount: count, streak: streak)
    }
    private func snapshot(_ rows: [BReviewWord]) -> BReviewSnapshot {
        BReviewSnapshot(statistics: LibraryStatistics(a: 0, b: rows.count, c: 0, total: rows.count), rows: rows)
    }
    private func eventually(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<1000 { if condition() { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("State did not settle")
    }
    private func loaded(_ rows: [BReviewWord]) async -> BReviewModel {
        let value = snapshot(rows), model = BReviewModel(load: { value })
        await model.enter(); await eventually { model.state != .loading }; return model
    }
    func testCompleteListAndDefaultStableOrder() async {
        let model = await loaded([row("z","Apple",2),row("a","apple",2),row("c","window",4),row("b","banana",2)])
        XCTAssertEqual(model.rows.map(\.wordID), ["c","a","z","b"])
        XCTAssertEqual(model.snapshot?.statistics.b, 4)
    }
    func testEmptyDistinctFromNoMatches() async {
        let model = await loaded([]); XCTAssertEqual(model.state, .empty)
        model.query = "none"; await Task.yield(); XCTAssertEqual(model.state, .empty)
    }
    func testSearchCaseWhitespaceAndClear() async {
        let model = await loaded([row("a","Apple"),row("b","Pineapple"),row("c","window")])
        model.query = "  APPLE \n"; await eventually { model.rows.count == 2 }
        XCTAssertEqual(model.rows.map(\.wordID), ["a","b"])
        model.query = ""; await eventually { model.rows.count == 3 }
    }
    func testLiteralSearchDoesNotInterpretPattern() async {
        let model = await loaded([row("a","apple"),row("b","a.b")])
        model.query = "."; await eventually { model.rows.count == 1 }; XCTAssertEqual(model.rows.first?.wordID, "b")
        model.query = ".*"; await eventually { model.state == .noSearchResults }
    }
    func testAlphabetOrderAndStreakPreserved() async {
        let model = await loaded([row("c","window",9,1),row("b","Apple",2),row("a","apple",1)])
        model.sort = .alphabet; await eventually { model.rows.first?.wordID == "a" }
        XCTAssertEqual(model.rows.map(\.wordID), ["a","b","c"]); XCTAssertEqual(model.rows.last?.streak, 1)
    }
    func testFailureRetryAndDuplicateEnter() async {
        let loader = ReviewLoader(), model = BReviewModel(load: { try await loader.load() })
        let first = Task { await model.enter() }
        while await loader.calls < 1 { await Task.yield() }
        await model.enter(); await loader.finish(1,nil); await first.value
        XCTAssertEqual(model.state,.failed); XCTAssertNil(model.snapshot)
        let retry = Task { await model.reload() }
        while await loader.calls < 2 { await Task.yield() }
        await loader.finish(2,snapshot([])); await retry.value; await eventually { model.state == .empty }
        let calls = await loader.calls; XCTAssertEqual(calls,2)
    }
    func testLeaveDropsLateResultAndReentryRefreshes() async {
        let loader = ReviewLoader(), model = BReviewModel(load: { try await loader.load() })
        let first = Task { await model.enter() }; while await loader.calls < 1 { await Task.yield() }
        model.leave()
        let next = Task { await model.enter() }; while await loader.calls < 2 { await Task.yield() }
        await loader.finish(2,snapshot([row("new","window")])); await next.value
        await eventually { model.state == .loaded }
        await loader.finish(1,snapshot([row("old","apple")])); await first.value
        XCTAssertEqual(model.rows.map(\.wordID),["new"])
        model.leave(); XCTAssertNil(model.snapshot); XCTAssertTrue(model.rows.isEmpty)
    }
    func testLatestSearchWinsWithoutReload() async {
        let model = await loaded((0..<10000).map { row(String($0),"word\($0)") })
        for query in ["word","9999","missing","word42"] { model.query = query }
        await eventually { model.rows.count == 111 }
        XCTAssertTrue(model.rows.allSatisfy { $0.key.contains("word42") })
    }
    func testNavigationOnlyOpensReviewFromHome() {
        let nav = LearningNavigation(); nav.openPractice(); nav.openReview(); XCTAssertEqual(nav.page,.practice)
        nav.home(); nav.openReview(); nav.openPractice(); XCTAssertEqual(nav.page,.review)
        nav.home(); XCTAssertEqual(nav.page,.home)
    }
    private func completed(_ n: Int, _ correct: Int) throws -> SessionSnapshot {
        let state = try LearningState(group: .a)
        return SessionSnapshot(id:"r",answerVersion:1,phase:.completed,currentPosition:n,
          questions:(0..<n).map { Question(position:$0,wordID:"w\($0)",spelling:"sample",expectedKey:"sample",groupAtSelection:.a,contentID:nil) },
          answers:(0..<n).map { AnswerRecord(id:"e\($0)",sessionID:"r",submissionID:"s\($0)",rawInput:"synthetic",position:$0,correct:$0<correct,before:state,after:state,answeredAt:0) })
    }
    func testSummaryDisplayValuesAndUnroundedProgress() throws {
        for (n,c,text) in [(30,16,"53.3%"),(6,4,"66.7%"),(6,6,"100.0%"),(6,0,"0.0%")] {
            let display = SessionSummaryPresentation(summary:try .make(from:completed(n,c)))
            XCTAssertEqual(display.fraction,"\(c)/\(n)"); XCTAssertEqual(display.percentage,text)
            XCTAssertEqual(display.summary.ratio,Double(c)/Double(n))
        }
    }
    func testHostingAtWindowSizesWithoutAudio() async throws {
        let model = await loaded((0..<1000).map { row(String($0),"sample\($0)") })
        let summarySnapshot = try completed(6,4)
        for size in [NSSize(width:680,height:600),NSSize(width:800,height:700),NSSize(width:1024,height:768)] {
            let host = NSHostingView(rootView: ScrollView { VStack {
                HomeStatisticsView(statistics:LibraryStatistics(a:1,b:1000,c:2,total:1003),review:{})
                SessionResultSummaryView(snapshot:summarySnapshot)
                BReviewView(model:model,leave:{})
            } })
            host.frame = NSRect(origin:.zero,size:size); host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width,0)
        }
        model.leave()
    }
    func testSearchSortPerformance() async throws {
        let projector = BReviewProjector()
        var results: [[String:Any]] = []
        for n in [1000,10000] {
            let rows = (0..<n).map { row(String($0),"sample\($0)",Int64($0 % 17 + 1)) }
            for query in ["","sample1","not-found"] { for sort in [BReviewSort.mistakes,.alphabet] {
                let start = ContinuousClock.now
                let output = await projector.project(rows,query:query,sort:sort)
                let elapsed = start.duration(to:.now).components
                let ms = Double(elapsed.seconds)*1000 + Double(elapsed.attoseconds)/1e15
                results.append(["count":n,"queryClass":query.isEmpty ? "empty" : query == "not-found" ? "missing":"common","sort":sort.rawValue,"milliseconds":ms,"matches":output.count])
                XCTAssertLessThan(ms,100)
            } }
        }
        if let folder = ProcessInfo.processInfo.environment["B35C_EVIDENCE"] {
            let data = try JSONSerialization.data(withJSONObject:results,options:[.prettyPrinted,.sortedKeys])
            try data.write(to:URL(fileURLWithPath:folder).appendingPathComponent("search-performance.json"),options:.withoutOverwriting)
        }
    }
}

extension LearningStore {
    fileprivate func uiDigest() throws -> String {
        try db.readTransaction {
            var result = try db.rows("SELECT * FROM sqlite_schema ORDER BY name").map { String(describing:$0.fields.sorted { $0.key < $1.key }) }
            for row in try db.rows("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name") {
                let name = try row.text("name")
                guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { throw DatabaseError.schemaMismatch }
                result += try db.rows("SELECT * FROM \(name) ORDER BY rowid").map { String(describing:$0.fields.sorted { $0.key < $1.key }) }
            }
            return BackupService.hash(Data(result.joined(separator:"\n").utf8))
        }
    }
    fileprivate func uiValidate() throws {
        guard try db.rows("PRAGMA integrity_check").first?.text("integrity_check") == "ok",
              try db.rows("PRAGMA foreign_key_check").isEmpty else { throw DatabaseError.schemaMismatch }
        try Self.validateLearningData(db); try BackupValidation.checkHistory(db)
    }
}

extension ReviewUIIntegrationTests {
    private func fresh(_ name: String) throws -> (URL,LearningStore) {
        let root = URL(fileURLWithPath:try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        var p = root
        while p.path != "/" {
            guard p.standardizedFileURL.path == p.resolvingSymlinksInPath().path else { throw DatabaseError.invalidLocation }
            p.deleteLastPathComponent()
        }
        guard FileManager.default.fileExists(atPath:root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder.appendingPathComponent("library"),withIntermediateDirectories:true)
        try Data(name.utf8).write(to:folder.appendingPathComponent(".b3-acceptance-root"),options:.withoutOverwriting)
        try Data(name.utf8).write(to:folder.appendingPathComponent("scenario.txt"),options:.withoutOverwriting)
        return (folder,try LearningStore(databaseURL:folder.appendingPathComponent("library/learning.sqlite")))
    }
    private func finish(_ store: LearningStore, correct: (Question)->Bool) async throws -> SessionSnapshot {
        var s = try await store.startOrResume()
        while let q = s.currentQuestion {
            if s.phase == .answering {
                _ = try await store.submit(sessionID:s.id,position:q.position,submissionID:UUID().uuidString,rawInput:correct(q) ? q.spelling : "incorrect answer")
                let feedback = try await store.session(id:s.id)
                XCTAssertEqual(feedback.phase,.feedback)
                XCTAssertThrowsError(try SessionResultSummary.make(from:feedback))
            }
            s = try await store.advance(sessionID:s.id,expectedPosition:q.position)
        }
        return s
    }
    func testServiceRefreshSummaryAndReadOnlyProjection() async throws {
        let (folder,store) = try fresh("integration")
        for word in ["apple","window","read","lead","record","queue"] { _ = try await store.addWord(word) }
        let service = StartupService(databaseURL:folder.appendingPathComponent("library/learning.sqlite"))
        let initial = await service.inspect()
        XCTAssertEqual(initial,.ready(statistics:LibraryStatistics(a:6,b:0,c:0,total:6),hasSession:false))
        let completed = try await finish(store,correct:{ $0.position < 4 })
        let digest = try await store.uiDigest()
        let state = await service.inspect()
        XCTAssertEqual(state,.ready(statistics:LibraryStatistics(a:0,b:2,c:4,total:6),hasSession:false))
        let model = BReviewModel(service:service); await model.enter(); await eventually { model.state == .loaded }
        XCTAssertEqual(model.rows.count,2)
        for query in [""," APP ","not-present"] { model.query = query; model.sort = .alphabet; await Task.yield() }
        model.leave()
        for _ in 0..<20 { XCTAssertEqual(try SessionResultSummary.make(from:completed).correct,4) }
        let after = try await store.uiDigest(); XCTAssertEqual(after,digest)
        // Two correct rounds move B into C; a new page entry must read fresh membership.
        _ = try await finish(store,correct:{ _ in true }); _ = try await finish(store,correct:{ _ in true })
        await model.enter(); await eventually { model.state == .empty }
        let refreshed = await service.inspect()
        XCTAssertEqual(refreshed,.ready(statistics:LibraryStatistics(a:0,b:0,c:6,total:6),hasSession:false))
        try await store.uiValidate(); model.leave(); try await service.close(); try await store.close()
    }
    func testPrepareIndependentManualScenarios() async throws {
        guard let destination = ProcessInfo.processInfo.environment["B35C_EVIDENCE"] else { throw DatabaseError.invalidLocation }
        var manifest: [[String:Any]] = []
        let ordinary = ["apple","window","read","lead","record","queue","spare","effect","medium","expect","sustainable","substantial","reasonably","garden","river","table","chair","paper","book","water","light","sound","close","wind","does","sanction","travel","learn","write","listen"]
        for name in ["six","thirty","mixed","empty","large"] {
            let (folder,store) = try fresh(name)
            let source = SourceRecord(kind:"synthetic",name:"B3.5c isolated fixture")
            try await store.saveSource(source)
            let count = name == "large" ? 1000 : name == "thirty" ? 30 : 6
            for index in 0..<count {
                var number = index, suffix = ""
                repeat { suffix = String(UnicodeScalar(97 + number % 26)!) + suffix; number /= 26 } while number > 0
                let spelling = name == "large" ? "sample" + suffix : ordinary[index]
                let word = try await store.addWord(spelling).word
                if name != "large", index % 2 == 0 {
                    _ = try await store.appendContent(wordID:word.id,sentence:ContentField("Please write the word \(spelling).",sourceID:source.id))
                }
            }
            if name == "mixed" {
                _ = try await finish(store,correct:{ $0.spelling == "apple" || $0.spelling == "window" })
                _ = try await finish(store,correct:{ $0.spelling == "apple" || $0.spelling == "window" || $0.spelling == "read" })
                _ = try await store.addWord("untouched")
            }
            if name == "large" {
                while try await store.fetchLibraryStatistics().a > 0 { _ = try await finish(store,correct:{ _ in false }) }
            }
            try await store.uiValidate()
            let stats = try await store.fetchLibraryStatistics(), b = try await store.fetchBReviewSnapshot()
            let events = try await store.answerCount()
            manifest.append(["scenario":name,"root":folder.path,"database":folder.appendingPathComponent("library/learning.sqlite").path,"total":stats.total,"a":stats.a,"b":stats.b,"c":stats.c,"events":events,"rows":b.rows.count,"integrity":"ok","historyValidated":true])
            try await store.close()
        }
        try JSONSerialization.data(withJSONObject:manifest,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:destination).appendingPathComponent("manual-scenarios.json"),options:.withoutOverwriting)
    }
}
