import XCTest
import Foundation
@testable import DictationPersistence
import DictationDomain

@MainActor final class StoreTests: XCTestCase {
    func testFirstCreationAndReopenAndStableLocation() async throws {
        let url = try databaseURL()
        XCTAssertFalse(FileManager.default.fileExists(atPath:url.path))
        let store = try LearningStore(databaseURL:url)
        equal(try await store.schemaVersion(),2)
        equal(try await store.fetchLibraryStatistics(),LibraryStatistics(a:0,b:0,c:0,total:0))
        let word = try await store.addWord(" ApPlE ").word
        try await store.close()
        let reopened = try LearningStore(databaseURL:url)
        equal(try await reopened.word(id:word.id),word)
        equal(try await reopened.fetchLibraryStatistics(),LibraryStatistics(a:1,b:0,c:0,total:1))
        try await reopened.close()
        equal(DatabaseLocation.applicationIdentifier,"org.englishdictation.app")
        let resolved = DatabaseLocation.databaseURL(applicationSupport:URL(fileURLWithPath:"/TEST_ONLY/Library/Application Support"))
        equal(resolved.path,"/TEST_ONLY/Library/Application Support/EnglishDictation/learning.sqlite")
    }
    func testEmptyLibraryCreatesNoSession() async throws {
        let store = try LearningStore(databaseURL:databaseURL())
        await fails { _ = try await store.startOrResume() }
        equal(try await store.activeSession(),nil)
        equal(try await store.answerCount(),0)
        try await store.close()
    }
    func testDuplicateInsertionPreservesBStreakAndHistory() async throws {
        let url = try databaseURL(), store = try LearningStore(databaseURL:url)
        let original = try await store.addWord("Apple").word
        _ = try await answer(store,correct:false); try await finishQuestion(store)
        _ = try await answer(store,correct:true)
        equal(try await store.word(id:original.id).state,try LearningState(group:.b,streak:1))
        let duplicate = try await store.addWord("  APPLE\n")
        equal(duplicate.inserted,false); equal(duplicate.word.spelling,"Apple")
        equal(duplicate.word.id,original.id)
        equal(try await store.answerCount(),2)
        equal(try await store.fetchLibraryStatistics(),LibraryStatistics(a:0,b:1,c:0,total:1))
        try await store.close()
    }
    func testBStreakAcrossReopenAndCRegression() async throws {
        let url = try databaseURL()
        var store = try LearningStore(databaseURL:url)
        let word = try await store.addWord("apple").word
        _ = try await answer(store,correct:false); try await finishQuestion(store)
        _ = try await answer(store,correct:true); try await finishQuestion(store)
        try await store.close()
        store = try LearningStore(databaseURL:url)
        equal(try await store.word(id:word.id).state,try LearningState(group:.b,streak:1))
        let upgraded = try await answer(store,correct:true)
        equal(upgraded.before,try LearningState(group:.b,streak:1)); equal(upgraded.after,try LearningState(group:.c))
        equal(try await store.fetchLibraryStatistics(),LibraryStatistics(a:0,b:0,c:1,total:1))
        try await finishQuestion(store)
        _ = try await answer(store,correct:true); try await finishQuestion(store)
        _ = try await answer(store,correct:false); try await finishQuestion(store)
        equal(try await store.word(id:word.id).state,try LearningState(group:.b))
        _ = try await answer(store,correct:true); try await finishQuestion(store)
        _ = try await answer(store,correct:false)
        equal(try await store.word(id:word.id).state,try LearningState(group:.b))
        equal(try await store.answerCount(),7)
        try await store.close()
    }
    func testBStreakIsIndependentPerWord() async throws {
        let store = try LearningStore(databaseURL:databaseURL())
        for word in ["apple","window"] { _ = try await store.addWord(word) }
        for _ in 0..<2 { _ = try await answer(store,correct:false); try await finishQuestion(store) }
        let s = try await store.startOrResume(), first = try XCTUnwrap(s.currentQuestion)
        _ = try await answer(store,correct:true); try await finishQuestion(store)
        _ = try await answer(store,correct:false)
        let all = try await store.allWords()
        equal(all.first { $0.id == first.wordID }?.state,try LearningState(group:.b,streak:1))
        equal(all.first { $0.id != first.wordID }?.state,try LearningState(group:.b))
        try await store.close()
    }
    func testInvalidAndDuplicateSubmission() async throws {
        let store = try LearningStore(databaseURL:databaseURL())
        _ = try await store.addWord("apple")
        let session = try await store.startOrResume()
        await fails { _ = try await store.advance(sessionID:session.id,expectedPosition:0) }
        await fails { _ = try await store.submit(sessionID:session.id,position:0,submissionID:"blank",rawInput:" \n") }
        await fails { _ = try await store.submit(sessionID:session.id,position:1,submissionID:"wrong-position",rawInput:"apple") }
        equal(try await store.answerCount(),0)
        let saved = try await store.submit(sessionID:session.id,position:0,submissionID:"one",rawInput:"  APPLE ")
        equal(saved.correct,true); equal(saved.rawInput,"  APPLE ")
        equal(try await store.submit(sessionID:session.id,position:0,submissionID:"one",rawInput:"  APPLE "),saved)
        equal(try await store.submit(sessionID:session.id,position:0,submissionID:"two",rawInput:"  APPLE "),saved)
        await fails { _ = try await store.submit(sessionID:session.id,position:0,submissionID:"one",rawInput:"wrong") }
        await fails { _ = try await store.submit(sessionID:session.id,position:0,submissionID:"three",rawInput:"wrong") }
        equal(try await store.answerCount(),1)
        equal(try await store.activeSession()?.phase,.feedback)
        try await store.close()
    }
    func testFeedbackAndCompletedRecoveryAndLateRetries() async throws {
        let url = try databaseURL(); var store = try LearningStore(databaseURL:url)
        _ = try await store.addWord("apple")
        let before = try await store.startOrResume()
        try await store.close(); store = try LearningStore(databaseURL:url)
        equal(try await store.startOrResume(),before)
        let answer = try await store.submit(sessionID:before.id,position:0,submissionID:"saved",rawInput:"ap ple")
        let feedback = try await store.session(id:before.id)
        equal(feedback.phase,.feedback); equal(feedback.feedback,answer)
        try await store.close(); store = try LearningStore(databaseURL:url)
        equal(try await store.startOrResume(),feedback)
        let done = try await store.advance(sessionID:before.id,expectedPosition:0)
        equal(done.phase,.completed); equal(done.currentPosition,1)
        await fails { _ = try await store.advance(sessionID:before.id,expectedPosition:0) }
        try await store.close(); store = try LearningStore(databaseURL:url)
        equal(try await store.session(id:before.id),done)
        equal(try await store.activeSession(),nil)
        equal(try await store.submit(sessionID:before.id,position:0,submissionID:"saved",rawInput:"ap ple"),answer)
        equal(try await store.answerCount(),1)
        try await store.close()
    }
    func testSessionFrozenAndAdvanceDoesNotSkip() async throws {
        let url = try databaseURL(); var store = try LearningStore(databaseURL:url)
        for word in ["apple","window","garden"] { _ = try await store.addWord(word) }
        let original = try await store.startOrResume()
        _ = try await answer(store,correct:true)
        _ = try await store.addWord("river")
        equal(try await store.startOrResume().questions,original.questions)
        let next = try await store.advance(sessionID:original.id,expectedPosition:0)
        equal(next.currentPosition,1); equal(next.phase,.answering); equal(next.feedback,nil)
        await fails { _ = try await store.advance(sessionID:original.id,expectedPosition:0) }
        try await store.close(); store = try LearningStore(databaseURL:url)
        equal(try await store.startOrResume(),next)
        equal(next.questions.count,3)
        try await store.close()
    }
    func testSubmissionFaultsRollbackEverything() async throws {
        let url = try databaseURL(); var store = try LearningStore(databaseURL:url)
        _ = try await store.addWord("apple")
        let session = try await store.startOrResume()
        for fault in [SubmissionFault.afterHistory,.afterState,.beforeCommit] {
            await fails { _ = try await store.submit(sessionID:session.id,position:0,submissionID:"fault",rawInput:"wrong",fault:fault) }
            equal(try await store.answerCount(),0)
            equal(try await store.fetchLibraryStatistics(),LibraryStatistics(a:1,b:0,c:0,total:1))
            equal(try await store.session(id:session.id),session)
        }
        try await store.close(); store = try LearningStore(databaseURL:url)
        equal(try await store.session(id:session.id),session)
        _ = try await store.submit(sessionID:session.id,position:0,submissionID:"fault",rawInput:"apple")
        equal(try await store.answerCount(),1)
        try await store.close()
    }
    func testTwoConnectionsRaceOneAnswerAndOneSession() async throws {
        let url = try databaseURL(), first = try LearningStore(databaseURL:url)
        _ = try await first.addWord("apple")
        let second = try LearningStore(databaseURL:url)
        async let sa = first.startOrResume()
        async let sb = second.startOrResume()
        let (a,b) = try await (sa,sb)
        equal(a.id,b.id)
        async let aa = first.submit(sessionID:a.id,position:0,submissionID:"race-a",rawInput:"wrong")
        async let ab = second.submit(sessionID:a.id,position:0,submissionID:"race-b",rawInput:"wrong")
        let (ra,rb) = try await (aa,ab)
        equal(ra,rb); equal(try await first.answerCount(),1)
        equal(try await second.fetchLibraryStatistics(),LibraryStatistics(a:0,b:1,c:0,total:1))
        try await first.close(); try await second.close()
    }
    func testSourcesContentVersionsAndMissingFields() async throws {
        let url = try databaseURL(); var store = try LearningStore(databaseURL:url)
        let source = SourceRecord(kind:"TEST_ONLY",name:"AI test fixture",url:"https://example.invalid/test",version:"test-v1",licenseName:"test-only",licenseText:"Not production dictionary content",attribution:"Test fixture")
        try await store.saveSource(source)
        let word = try await store.addWord("apple",sourceID:source.id).word
        let original = try await store.appendContent(wordID:word.id,ipa:ContentField("/test/",sourceID:source.id),meaning:ContentField("测试",sourceID:source.id),sentence:ContentField("Test apple.",sourceID:source.id),translation:ContentField("测试例句。",sourceID:source.id))
        let session = try await store.startOrResume()
        let updated = try await store.appendContent(wordID:word.id)
        equal(updated.revision,2); equal(try await store.startOrResume().questions[0].contentID,original.id)
        await fails { _ = try await store.appendContent(wordID:word.id,meaning:ContentField("x",sourceID:"missing")) }
        _ = try await answer(store,correct:true); try await finishQuestion(store)
        try await store.close(); store = try LearningStore(databaseURL:url)
        equal(try await store.source(id:source.id),source)
        equal(try await store.content(id:original.id),original)
        equal(try await store.session(id:session.id).questions[0].contentID,original.id)
        equal(try await store.startOrResume().questions[0].contentID,updated.id)
        _ = try await answer(store,correct:true)
        equal(try await store.answerCount(),2)
        try await store.close()
    }
    func testThirtyQuestionPersistenceAndDatabaseBQuota() async throws {
        let url = try databaseURL(); var store = try LearningStore(databaseURL:url)
        for i in 0..<35 {
            let suffix = String(UnicodeScalar(97+i/26)!) + String(UnicodeScalar(97+i%26)!)
            _ = try await store.addWord("testword"+suffix)
        }
        let first = try await store.startOrResume()
        equal(first.questions.count,30); equal(Set(first.questions.map(\.wordID)).count,30)
        try await store.close(); store = try LearningStore(databaseURL:url)
        equal(try await store.startOrResume(),first)
        for i in 0..<30 { _ = try await answer(store,correct:i>=10); try await finishQuestion(store) }
        equal(try await store.fetchLibraryStatistics(),LibraryStatistics(a:5,b:10,c:20,total:35))
        let next = try await store.startOrResume()
        equal(next.questions.count,30)
        equal(next.questions.filter { $0.groupAtSelection == .b }.count,9)
        equal(next.questions.filter { $0.groupAtSelection == .a }.count,5)
        equal(next.questions.filter { $0.groupAtSelection == .c }.count,16)
        try await store.close()
    }

    func testAllSixteenOptionalFieldCombinationsRemainEligible() async throws {
        let store = try LearningStore(databaseURL:databaseURL())
        let source = SourceRecord(kind:"TEST_ONLY",name:"Optional field fixture")
        try await store.saveSource(source)
        let word = try await store.addWord("apple").word
        for mask in 0..<16 {
            let content = try await store.appendContent(wordID:word.id,
                ipa:mask & 1 == 0 ? nil : ContentField("test ipa",sourceID:source.id),
                meaning:mask & 2 == 0 ? nil : ContentField("测试释义",sourceID:source.id),
                sentence:mask & 4 == 0 ? nil : ContentField("Test apple.",sourceID:source.id),
                translation:mask & 8 == 0 ? nil : ContentField("测试译文",sourceID:source.id))
            let session = try await store.startOrResume()
            equal(session.questions.count,1); equal(session.questions[0].contentID,content.id)
            equal(content.sentence == nil,mask & 4 == 0)
            equal(content.translation == nil,mask & 8 == 0)
            _ = try await answer(store,correct:true); try await finishQuestion(store)
        }
        equal(try await store.answerCount(),16)
        try await store.close()
        print("OPTIONAL_FIELDS_PASS combinations=16")
    }

}
