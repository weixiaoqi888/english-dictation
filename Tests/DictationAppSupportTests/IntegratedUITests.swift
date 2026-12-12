import XCTest
import SwiftUI
import AppKit
import DictationDomain
import DictationImport
@testable import DictationPersistence
@testable import DictationAppSupport

@MainActor private final class IntegratedClock: DictionaryClock, DictionaryDeadline {
    func cancel() {}
    func schedule(after seconds: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> any DictionaryDeadline { self }
}
private struct IntegratedDictionary: DictionaryDefinitionProvider {
    func definition(for correctSpelling: String) throws -> String? { nil }
}
private struct IntegratedExecutor: DictionaryWorkExecutor {
    func execute(_ work: @escaping @Sendable () -> Void) { work() }
}
extension LearningStore {
    // Construct a NEW historical-format synthetic session; never update a persisted version.
    fileprivate func integratedLegacy(version: Int = 1) throws -> String {
        let words = try allWords(), id = UUID().uuidString
        try db.transaction {
            try db.execute("INSERT INTO sessions(id,phase,item_count,current_position,rule_version,answer_version,created_at,updated_at) VALUES(?,'answering',?,0,1,?,1,1)", [.text(id), .integer(Int64(words.count)), .integer(Int64(version))])
            for (i, word) in words.enumerated() {
                let content = try db.rows("SELECT id FROM word_content WHERE word_id=? ORDER BY revision DESC LIMIT 1", [.text(word.id)]).first?.text("id")
                try db.execute("INSERT INTO session_items(session_id,position,word_id,spelling_snapshot,expected_key,group_at_selection,content_id) VALUES(?,?,?,?,?,?,?)", [.text(id), .integer(Int64(i)), .text(word.id), .text(word.spelling), .text(word.key), .text(word.state.group.rawValue), .optional(content)])
            }
        }
        return id
    }
    fileprivate func integratedValidate() throws {
        guard try db.rows("PRAGMA integrity_check").first?.text("integrity_check") == "ok",
              try db.rows("PRAGMA foreign_key_check").isEmpty else { throw DatabaseError.schemaMismatch }
        try LearningStore.validateLearningData(db); try BackupValidation.checkHistory(db)
    }
    fileprivate func integratedVersion(_ id: String) throws -> Int {
        Int(try db.scalar("SELECT answer_version FROM sessions WHERE id=?", [.text(id)]))
    }
    fileprivate func integratedSeed(_ count: Int) throws {
        try db.transaction {
            for i in 0..<count {
                var n = i, suffix = ""
                repeat { suffix = String(UnicodeScalar(97 + n % 26)!) + suffix; n /= 26 } while n > 0
                _ = try addWordInTransaction("Sample  " + suffix)
            }
        }
    }
}

extension FeedbackDifferenceProjector {
    fileprivate func measured(_ s: SessionSnapshot) -> (FeedbackDifference?, Bool) { (project(s), Thread.isMainThread) }
}
@MainActor final class IntegratedUITests: XCTestCase {
    private func eq<T: Equatable>(_ a: T, _ b: T, file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual(a, b, file: file, line: line) }
    private func folder() throws -> URL {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"]))
        guard root.path == root.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        let result = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: result.appendingPathComponent("library"), withIntermediateDirectories: true)
        try Data("B3.6c5-R1 synthetic only".utf8).write(to: result.appendingPathComponent(".b3-acceptance-root"), options: .withoutOverwriting)
        return result
    }
    private func fresh() throws -> (URL, LearningStore) {
        let url = try folder().appendingPathComponent("library/learning.sqlite")
        return (url, try LearningStore(databaseURL: url))
    }
    private func dictionary() -> DictionaryLookupController {
        DictionaryLookupController(slot: DictionaryQuerySlot(provider: IntegratedDictionary(), executor: IntegratedExecutor()), clock: IntegratedClock())
    }
    private func eventually(_ predicate: @escaping @MainActor () -> Bool) async {
        for _ in 0..<5000 { if predicate() { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("State did not settle")
    }
    private func write(_ name: String, _ value: Any) throws {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["B36C5_EVIDENCE"]))
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent(name), options: .withoutOverwriting)
    }
    private func importData(_ csv: String, store: LearningStore) async throws {
        let file = try await ImportValidator.prepare(Data(csv.utf8), checker: UnavailableSpellingChecker())
        let bound = try await store.bindImportPreview(file)
        let ids = Set(file.rows.filter { $0.candidate != nil && $0.disposition != .duplicate }.map(\.recordNumber))
        _ = try await store.confirmImport(bound.review(requestID: UUID().uuidString, selected: ids, acknowledged: ids))
    }
    private func prepare(_ importer: CSVImportModel, csv: String, url: URL) async throws {
        try Data(csv.utf8).write(to: url, options: .withoutOverwriting)
        importer.open(); let token = importer.beginSelecting(); importer.receiveSelection([url], selectionID: token)
        await eventually { importer.state == .preview || importer.state == .failed }
        eq(importer.state, .preview)
    }
    private func accept(_ importer: CSVImportModel) async {
        await importer.choose(allUncontested: true); await importer.acknowledgeSelection()
        XCTAssertTrue(importer.canSubmit); importer.submit()
        await eventually { importer.state == .succeeded || importer.state == .failed || importer.state == .outcomeUnknown }
        eq(importer.state, .succeeded)
        await eventually { !importer.isRefreshing }
    }
    private func finish(_ store: LearningStore, correct: (Question) -> Bool) async throws -> SessionSnapshot {
        var s = try await store.startOrResume()
        while let q = s.currentQuestion {
            if s.phase == .answering { _ = try await store.submit(sessionID: s.id, position: q.position, submissionID: UUID().uuidString, rawInput: correct(q) ? q.spelling : "wrong") }
            s = try await store.advance(sessionID: s.id, expectedPosition: q.position)
        }
        return s
    }
    private func feedback(target: String, input: String, version: Int) async throws -> (URL, LearningStore, SessionSnapshot) {
        let (url, store) = try fresh(); _ = try await store.addWord(target)
        if version == 1 { _ = try await store.integratedLegacy() }
        let s = try await store.startOrResume()
        eq(s.answerVersion, version)
        _ = try await store.submit(sessionID: s.id, position: 0, submissionID: UUID().uuidString, rawInput: input)
        return (url, store, try await store.session(id: s.id))
    }
    private func marked(_ pieces: [FeedbackDifference.Piece]) -> String { pieces.filter(\.differs).map(\.text).joined() }

    func testPersistedVersionEveryPathBackupRestoreAndNoReadWrites() async throws {
        var records: [[String: Any]] = []
        for version in [1, 2] {
            let (url, store) = try fresh()
            try await importData("word,meaning_zh\nkite,风筝\napple,苹果\n", store: store)
            if version == 1 { _ = try await store.integratedLegacy() }
            let initial = try await store.startOrResume(); eq(initial.answerVersion, version)
            eq(try await store.integratedVersion(initial.id), version)
            let before = try RestoreCoordinator.logicalDigest(url), identity = try await store.libraryIdentity()
            for _ in 0..<3 { eq(try await store.startOrResume(), initial); eq(try await store.session(id: initial.id), initial) }
            eq(try RestoreCoordinator.logicalDigest(url), before); eq(try await store.libraryIdentity(), identity)
            _ = try await store.submit(sessionID: initial.id, position: 0, submissionID: "first", rawInput: "wrong")
            let saved = try await store.session(id: initial.id); eq(saved.answerVersion, version)
            let difference = FeedbackDifference.make(from: saved), committed = try RestoreCoordinator.logicalDigest(url)
            for _ in 0..<4 { eq(FeedbackDifference.make(from: saved), difference) }
            eq(try RestoreCoordinator.logicalDigest(url), committed)
            let backup = try await store.createBackup(in: url.deletingLastPathComponent())
            _ = try BackupService.validate(at: backup)
            let restoredURL = try folder().appendingPathComponent("library/learning.sqlite")
            _ = try RestoreCoordinator.restore(from: backup, to: restoredURL)
            let restored = try LearningStore(databaseURL: restoredURL)
            eq(try await restored.startOrResume(), saved)
            eq(FeedbackDifference.make(from: try await restored.startOrResume()), difference)
            eq(try await restored.integratedVersion(saved.id), version)
            try await restored.integratedValidate(); try await restored.close()
            try await store.close()
            let reopened = try LearningStore(databaseURL: url)
            eq(try await reopened.startOrResume(), saved)
            let next = try await reopened.advance(sessionID: saved.id, expectedPosition: 0)
            eq(next.answerVersion, version); eq(next.currentPosition, 1)
            let done = try await finish(reopened, correct: { _ in true }); eq(done.answerVersion, version)
            eq(try await reopened.startOrResume().answerVersion, 2)
            try await reopened.integratedValidate(); try await reopened.close()
            records.append(["version":version,"database":url.path,"readBefore":before,"readAfter":before,"feedbackDigest":committed,"restoredDatabase":restoredURL.path,"originalSession":initial.id,"integrity":"ok","foreignKeys":0])
        }
        try write("version-protection.json", records)
    }

    func testUnknownPersistedVersionRejectedWithoutFallback() async throws {
        let (url, store) = try fresh(); _ = try await store.addWord("kite")
        let id = try await store.integratedLegacy(version: 99), before = try RestoreCoordinator.logicalDigest(url)
        do { _ = try await store.session(id: id); XCTFail("Unknown version accepted") } catch { }
        eq(try RestoreCoordinator.logicalDigest(url), before); try await store.close()
        do { let bad = try LearningStore(databaseURL: url); try await bad.close(); XCTFail("Unknown persisted version opened") } catch { }
    }

    func testKelvinWrongAndCorrectVerdictsUseActualVersion() async throws {
        var records: [[String: Any]] = []
        for version in [1, 2] {
            let (url, store, s) = try await feedback(target: "kite", input: "Kitx", version: version)
            eq(s.feedback?.correct, false); let d = try XCTUnwrap(FeedbackDifference.make(from: s))
            eq(marked(d.input), version == 1 ? "x" : "Kx"); eq(marked(d.target), version == 1 ? "e" : "ke")
            eq(s.feedback?.rawInput, "Kitx"); eq(s.currentQuestion?.spelling, "kite")
            let before = try RestoreCoordinator.logicalDigest(url)
            let service = StartupService(databaseURL: url); _ = await service.inspect()
            let model = PracticeModel(service: service, dictionary: dictionary()); await model.appear()
            eq(model.feedbackDifference, d); model.leave(); await model.appear(); eq(model.feedbackDifference, d)
            await model.submit(); eq(try await store.answerCount(), 1)
            eq(try RestoreCoordinator.logicalDigest(url), before)
            records.append(["version":version,"raw":"Kitx","target":"kite","markedInput":marked(d.input),"markedTarget":marked(d.target),"database":url.path])
            model.leave(); try await service.close(); try await store.close()
            let (_, single, one) = try await feedback(target: "k", input: "K", version: version)
            eq(one.feedback?.correct, version == 1)
            if version == 1 { XCTAssertNil(FeedbackDifference.make(from: one)) }
            else { eq(marked(try XCTUnwrap(FeedbackDifference.make(from: one)).input), "K") }
            try await single.close()
        }
        try write("version-differences.json", records)
    }

    func testCharacterAlignmentCasesAndOriginalStrings() async throws {
        let cases = [("cat","cot","o","a"),("cat","caat","a",""),("cat","ct","","a"),
                     ("letter","leter","","t"),("cat","xat","x","c"),("cat","cax","x","t"),
                     ("abcd","xbcy","xy","ad"),("net worth","net werth","e","o"),
                     ("don't","dont","","'"),("well-known","well known","·","-")]
        for (target, raw, left, right) in cases {
            let (_, store, s) = try await feedback(target: target, input: raw, version: 2)
            let d = try XCTUnwrap(FeedbackDifference.make(from: s)); eq(marked(d.input), left); eq(marked(d.target), right)
            eq(FeedbackDifference.make(from: s), d); eq(s.feedback?.rawInput, raw); eq(s.currentQuestion?.spelling, target)
            try await store.close()
        }
    }

    func testVersionWhitespaceUnicodeAndCorrectHasNoMarkers() async throws {
        for (target, raw, version, correct) in [("Apple"," \tAPPLE\n",1,true),("Apple"," \tAPPLE\n",2,true),
            ("Net   Worth"," NET WORTH ",2,true),("Net Worth","net\tworth",2,false),
            ("Net Worth","net\u{a0}worth",2,false),("don't","don’t",2,false),("kite","kİte",1,false),
            ("kite","kİte",2,false),("apple","ap ple",1,false),("apple","ap  ple",2,false)] {
            let (_, store, s) = try await feedback(target: target, input: raw, version: version)
            eq(s.feedback?.correct, correct)
            if correct { XCTAssertNil(FeedbackDifference.make(from: s)) }
            else { XCTAssertNotNil(FeedbackDifference.make(from: s)) }
            eq(s.feedback?.rawInput, raw); try await store.close()
        }
    }

    func testLongInputHistoricalTargetAndBoundedDifferencePerformance() async throws {
        var values: [[String: Any]] = []
        for (target, raw) in [(String(repeating:"a",count:65537),"wrong"),("cat",String(repeating:"x",count:100000)),
                              ("cat","a" + String(repeating:"\u{301}",count:100000)),
                              (String(repeating:"a",count:512),String(repeating:"b",count:512))] {
            let (_, store, s) = try await feedback(target: target, input: raw, version: 2)
            let start = ContinuousClock.now
            let (value, mainThread) = await FeedbackDifferenceProjector().measured(s)
            XCTAssertFalse(mainThread)
            let d = try XCTUnwrap(value)
            let time = start.duration(to:.now).components
            let ms = Double(time.seconds)*1000 + Double(time.attoseconds)/1e15
            eq(d.detailed, target.count == 512)
            eq(s.currentQuestion?.spelling, target); eq(s.feedback?.rawInput, raw)
            values.append(["targetBytes":target.utf8.count,"inputBytes":raw.utf8.count,"detailed":d.detailed,"milliseconds":ms,"mainThread":mainThread])
            try await store.close()
        }
        try write("difference-performance.json", values)
    }

    func testAnsweringAndSubmissionFailureNeverGenerateDifference() async throws {
        let (url, store) = try fresh(); _ = try await store.addWord("kite")
        let service = StartupService(databaseURL:url); _ = await service.inspect()
        let model = PracticeModel(service:service,dictionary:dictionary()); await model.appear()
        XCTAssertNil(model.feedbackDifference); XCTAssertNil(FeedbackDifference.make(from:try XCTUnwrap(model.session)))
        let before = try RestoreCoordinator.logicalDigest(url)
        model.input = " \n"; await model.submit(); XCTAssertNil(model.feedbackDifference); eq(model.session?.phase,.answering)
        eq(try RestoreCoordinator.logicalDigest(url),before)
        try await service.close(); model.input = "wrong"; await model.submit()
        XCTAssertNil(model.feedbackDifference); eq(model.session?.phase,.answering); XCTAssertNotNil(model.error)
        eq(try RestoreCoordinator.logicalDigest(url),before); model.leave(); try await store.close()
    }

    func testEmptyImportPreviewStudySummaryReviewAndExportRoundTrip() async throws {
        let (url,store) = try fresh(), service = StartupService(databaseURL:url)
        eq(await service.inspect(),.ready(statistics:LibraryStatistics(a:0,b:0,c:0,total:0),hasSession:false))
        let importer = CSVImportModel(service:service), library = LibraryModel(service:service)
        let exporter = CSVExportModel(service:service,importer:importer)
        await library.enter(); await eventually { library.state == .empty }
        let csv = "word,meaning_zh\nApple,苹果\nNet  Worth,净值\nNet Worth,冲突释义\nApple,苹果\nbad1,非法\n,\nIt's a piece of cake,小菜一碟\n"
        try await prepare(importer,csv:csv,url:url.deletingLastPathComponent().appendingPathComponent("synthetic.csv"))
        let preview = try XCTUnwrap(importer.preview); XCTAssertGreaterThan(preview.conflicts,0)
        eq(preview.bound.counts.invalid,1); eq(preview.fileDuplicates,1)
        await importer.choose(allUncontested:true)
        let conflict = try XCTUnwrap(preview.rows.first { $0.spelling == "Net  Worth" })
        await importer.choose(record:conflict.id); await importer.acknowledgeSelection()
        eq(importer.selected.count,3); XCTAssertTrue(importer.canSubmit)
        exporter.begin(); eq(exporter.state,.idle)
        importer.submit(); importer.submit(); await eventually { importer.state == .succeeded && !importer.isRefreshing }
        eq(importer.result?.insertedCount,3); importer.dismiss()
        library.invalidateLibraryContext(); await library.reload(); await eventually { library.rows.count == 3 }; library.leave()
        eq(await service.inspect(),.ready(statistics:LibraryStatistics(a:3,b:0,c:0,total:3),hasSession:false))
        let model = PracticeModel(service:service,dictionary:dictionary()); await model.appear()
        eq(model.session?.questions.count,3)
        while let q = model.session?.currentQuestion {
            model.input = q.spelling == "Apple" ? q.spelling : "wrong"; await model.submit()
            eq(model.feedbackMeaning,q.spelling == "Apple" ? "苹果" : q.spelling == "Net  Worth" ? "净值" : "小菜一碟")
            eq(model.session?.phase,.feedback); await model.next()
        }
        let summary = try SessionResultSummary.make(from:XCTUnwrap(model.session)); eq(summary.total,3); eq(summary.correct,1); eq(summary.incorrect,2)
        model.leave(); eq(await service.inspect(),.ready(statistics:LibraryStatistics(a:0,b:2,c:1,total:3),hasSession:false))
        let review = BReviewModel(service:service); await review.enter(); await eventually { review.rows.count == 2 }
        XCTAssertTrue(review.rows.allSatisfy { $0.wrongCount == 1 && $0.streak == 0 })
        let before = try RestoreCoordinator.logicalDigest(url), identity = try await store.libraryIdentity()
        review.query = " NET    WORTH "; review.sort = .alphabet; await eventually { review.rows.count == 1 }
        await library.enter(); await eventually { library.state == .loaded }; library.query = "not-found"; await eventually { library.state == .noSearchResults }
        exporter.begin(); await eventually { exporter.state == .selectingDestination }; eq(exporter.preparation?.csv.recordCount,3)
        let output = url.deletingLastPathComponent().appendingPathComponent("export.csv")
        exporter.receiveSelection(output,id:exporter.selectionID); await eventually { exporter.state == .succeeded }
        eq(try RestoreCoordinator.logicalDigest(url),before); eq(try await store.libraryIdentity(),identity)
        let (_, other) = try fresh(); try await importData(String(contentsOf:output,encoding:.utf8),store:other)
        eq(Set(try await other.allWords().map(\.spelling)),Set(try await store.allWords().map(\.spelling)))
        eq(try await other.allWords().allSatisfy { $0.state.group == .a }, true)
        try await other.integratedValidate(); try await other.close()
        try await prepare(importer,csv:csv,url:url.deletingLastPathComponent().appendingPathComponent("duplicate.csv"))
        await importer.choose(allUncontested:true); XCTAssertTrue(importer.selected.isEmpty); XCTAssertFalse(importer.canSubmit)
        eq(try RestoreCoordinator.logicalDigest(url),before)
        try await store.integratedValidate()
        try write("integrated-flow.json",["database":url.path,"total":3,"correct":1,"incorrect":2,"a":0,"b":2,"c":1,"readOnlyBefore":before,"readOnlyAfter":try RestoreCoordinator.logicalDigest(url),"dataRevision":identity.dataRevision,"integrity":"ok","foreignKeys":0])
        importer.dismiss(); exporter.dismiss(); library.leave(); review.leave(); try await service.close(); try await store.close()
    }

    func testFourUnfinishedStatesAcrossManagementImportExportAndReopen() async throws {
        var records:[[String:Any]] = []
        for version in [1,2] { for isFeedback in [false,true] {
            let (url,store) = try fresh(); try await importData("word,meaning_zh\nkite,冻结释义\napple,苹果\n",store:store)
            if version == 1 { _ = try await store.integratedLegacy() }
            var saved = try await store.startOrResume()
            if isFeedback { _ = try await store.submit(sessionID:saved.id,position:0,submissionID:"first",rawInput:"wrong"); saved = try await store.session(id:saved.id) }
            let service = StartupService(databaseURL:url); _ = await service.inspect()
            let practice = PracticeModel(service:service,dictionary:dictionary()); await practice.appear(); eq(practice.session,saved); practice.leave()
            let before = try RestoreCoordinator.logicalDigest(url), identity = try await store.libraryIdentity()
            let library = LibraryModel(service:service), review = BReviewModel(service:service)
            await library.enter(); await review.enter(); await eventually { library.state != .loading && review.state != .loading }
            library.query = " KITE "; review.query = " KITE "; review.sort = .alphabet
            await eventually { library.rows.count == 1 }
            let importer = CSVImportModel(service:service), exporter = CSVExportModel(service:service,importer:importer)
            exporter.begin(); await eventually { exporter.state == .selectingDestination }
            exporter.receiveSelection(url.deletingLastPathComponent().appendingPathComponent("all.csv"),id:exporter.selectionID)
            await eventually { exporter.state == .succeeded }; exporter.dismiss(); library.leave(); review.leave()
            eq(try RestoreCoordinator.logicalDigest(url),before); eq(try await store.libraryIdentity(),identity)
            try await prepare(importer,csv:"word,meaning_zh\nnew phrase,新学习单元\n",url:url.deletingLastPathComponent().appendingPathComponent("new.csv"))
            await accept(importer); eq(importer.result?.insertedCount,1); importer.dismiss()
            eq(try await store.session(id:saved.id),saved)
            let postImport = try RestoreCoordinator.logicalDigest(url)
            await practice.appear(); eq(practice.session,saved); practice.leave()
            eq(try RestoreCoordinator.logicalDigest(url),postImport)
            try await service.close(); try await store.close()
            let reopened = try LearningStore(databaseURL:url); eq(try await reopened.startOrResume(),saved)
            let done = try await finish(reopened,correct:{ _ in true }); eq(done.answerVersion,version)
            let next = try await reopened.startOrResume(); XCTAssertNotEqual(next.id,saved.id)
            XCTAssertTrue(next.questions.contains { $0.spelling == "new phrase" }); eq(next.answerVersion,2)
            try await reopened.integratedValidate(); try await reopened.close()
            records.append(["version":version,"phase":isFeedback ? "feedback":"answering","database":url.path,"session":saved.id,"readDigest":before,"postImportDigest":postImport,"frozenPreserved":true,"nextRoundContainsNew":true,"integrity":"ok"])
        } }
        try write("four-state-protection.json",records)
    }

    func testMultiRoundActualEventsStreakCountsAndStatistics() async throws {
        let (url,store) = try fresh(); try await importData("word\napple\nkite\nnet worth\n",store:store)
        let first = try await finish(store,correct:{$0.spelling == "apple"}); eq(first.answers.filter(\.correct).count,1)
        for round in 1...2 {
            let result = try await finish(store,correct:{_ in true}); eq(result.answers.count,3)
            let b = try await store.fetchBReviewSnapshot()
            eq(b.rows.count,round == 1 ? 2:0); XCTAssertTrue(b.rows.allSatisfy { $0.streak == 1 && $0.wrongCount == 1 })
        }
        _ = try await finish(store,correct:{$0.spelling != "kite"})
        let b = try await store.fetchBReviewSnapshot(); eq(b.rows.count,1); eq(b.rows.first?.spelling,"kite"); eq(b.rows.first?.wrongCount,2); eq(b.rows.first?.streak,0)
        let stats = try await store.fetchLibraryStatistics(); eq(stats,LibraryStatistics(a:0,b:1,c:2,total:3))
        let service = StartupService(databaseURL:url); eq(await service.inspect(),.ready(statistics:stats,hasSession:false))
        try await store.integratedValidate(); try await service.close(); try await store.close()
    }

    func testSelectionCancellationAndAcknowledgementCannotLeakAcrossFiles() async throws {
        let (url,store) = try fresh(), service = StartupService(databaseURL:url); _ = await service.inspect()
        let model = CSVImportModel(service:service), before = try RestoreCoordinator.logicalDigest(url)
        model.open(); let old = model.beginSelecting(); model.receiveSelectionCancellation(selectionID:old); eq(model.state,.idle)
        try await prepare(model,csv:"word\napple\n",url:url.deletingLastPathComponent().appendingPathComponent("one.csv"))
        await model.choose(allUncontested:true); await model.acknowledgeSelection(); XCTAssertNotNil(model.request)
        let next = model.beginSelecting(); XCTAssertNil(model.request); XCTAssertTrue(model.selected.isEmpty)
        model.receiveSelection([url.deletingLastPathComponent().appendingPathComponent("one.csv")],selectionID:old); eq(model.state,.selecting)
        model.receiveSelectionCancellation(selectionID:next); model.submit(); eq(model.state,.idle)
        try await prepare(model,csv:"word\nbad1\n\n",url:url.deletingLastPathComponent().appendingPathComponent("invalid.csv"))
        await model.choose(allUncontested:true); await model.acknowledgeSelection(); XCTAssertFalse(model.canSubmit)
        model.dismiss(); eq(try RestoreCoordinator.logicalDigest(url),before)
        try await service.close(); try await store.close()
    }

    func testFeedbackHostingWindowMatrixAndBlindBranch() async throws {
        let (url,store,s) = try await feedback(target:"It's a piece of cake",input:"Its a peice of cake",version:2)
        let service = StartupService(databaseURL:url); _ = await service.inspect()
        let model = PracticeModel(service:service,dictionary:dictionary()); await model.appear()
        eq(model.session,s); XCTAssertNotNil(model.feedbackDifference)
        var sizes:[[String:Any]] = []
        for size in [NSSize(width:680,height:600),NSSize(width:800,height:700),NSSize(width:1024,height:768)] {
            let host = NSHostingView(rootView:PracticePageScroll { PracticeView(model:model,leave:{}) })
            let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false; window.contentView = host; host.frame = NSRect(origin:.zero,size:size)
            host.layoutSubtreeIfNeeded(); XCTAssertGreaterThan(host.fittingSize.height,0)
            sizes.append(["width":size.width,"height":size.height,"fittingHeight":host.fittingSize.height])
            window.contentView = nil; window.close(); await model.appear()
        }
        model.leave(); try await service.close(); try await store.close()
        try write("integrated-hosting.json",sizes)
    }

    func testPrepareNewIndependentManualFixtures() async throws {
        var records: [[String: Any]] = []
        let ordinary = ["Apple","kite","Net  Worth","It's a piece of cake","don't","well-known",
                        "window","read","lead","record","queue","effect","medium","expect","garden","river",
                        "table","chair","paper","book","water","light","sound","close","wind","does","travel","learn","write","listen"]
        for name in ["empty","six","thirty","mixed","v1-answering","v1-feedback","v2-answering","v2-feedback","large-1000","large-10000","long-text"] {
            let (url, store) = try fresh(), root = url.deletingLastPathComponent().deletingLastPathComponent()
            if name.hasPrefix("large-") {
                let count = name == "large-1000" ? 1000 : 10000
                try await store.integratedSeed(count)
                while try await store.fetchLibraryStatistics().a > 0 { _ = try await finish(store, correct: { _ in false }) }
            } else if name != "empty" {
                let words = name.hasPrefix("v1-") ? ["kite", "apple"] : name == "thirty" ? ordinary : Array(ordinary.prefix(6))
                let source = SourceRecord(kind:"synthetic",name:"B3.6c5-R1 manual fixture")
                try await store.saveSource(source)
                for word in words {
                    let w = try await store.addWord(word).word
                    _ = try await store.appendContent(wordID:w.id,
                        meaning:ContentField("合成中文释义：" + word,sourceID:source.id),
                        sentence:ContentField("Please say " + word + ".",sourceID:source.id))
                }
                if name == "mixed" {
                    _ = try await finish(store,correct:{$0.spelling == "Apple"})
                    _ = try await finish(store,correct:{$0.spelling == "Apple" || $0.spelling == "kite"})
                    _ = try await store.addWord("untouched")
                }
                if name == "long-text" {
                    let w = try await store.addWord(String(repeating:"long expression ",count:50) + "end").word
                    _ = try await store.appendContent(wordID:w.id,meaning:ContentField(String(repeating:"长中文释义，保留原文标点。\n",count:80) + "末行完整。",sourceID:source.id))
                }
                if name.hasPrefix("v1-") { _ = try await store.integratedLegacy() }
                if name.hasPrefix("v2-") { _ = try await store.startOrResume() }
                if name.hasSuffix("feedback"), let active = try await store.activeSession() {
                    _ = try await store.submit(sessionID:active.id,position:0,submissionID:"fixture-feedback",rawInput:"Kitx")
                }
            }
            let exports = root.appendingPathComponent("exports")
            try FileManager.default.createDirectory(at:exports,withIntermediateDirectories:true)
            try Data("SYNTHETIC EXISTING FILE - MUST NOT OVERWRITE\n".utf8).write(to:exports.appendingPathComponent("existing.csv"),options:.withoutOverwriting)
            let csv = "word,meaning_zh\nApple,苹果\nApple,苹果\nNet  Worth,净值\nNet Worth,冲突释义\nbad1,非法\n,\nIt's a piece of cake,小菜一碟\nwell-known,著名的\n"
            try Data(csv.utf8).write(to:root.appendingPathComponent("manual-import.csv"),options:.withoutOverwriting)
            try Data("word,meaning_zh\nnew phrase,新增短语\n".utf8).write(to:root.appendingPathComponent("manual-new.csv"),options:.withoutOverwriting)
            try await store.integratedValidate()
            let stats = try await store.fetchLibraryStatistics(), active = try await store.activeSession(), words = try await store.allWords()
            let before = try RestoreCoordinator.logicalDigest(url), identity = try await store.libraryIdentity(), events = try await store.answerCount()
            records.append(["scenario":name,"root":root.path,"database":url.path,"total":stats.total,"a":stats.a,"b":stats.b,"c":stats.c,
                "answerEvents":events,"sessionID":active?.id ?? "","phase":active?.phase.rawValue ?? "none","position":active?.currentPosition ?? -1,
                "answerVersion":active?.answerVersion ?? 0,"logicalDigest":before,"dataRevision":identity.dataRevision,
                "words":words.map(\.spelling),"integrity":"ok","foreignKeys":0,"manualResult":"NOT_RUN"])
            try await store.close()
        }
        try write("c5-manual-fixtures.json",records)
    }
}
