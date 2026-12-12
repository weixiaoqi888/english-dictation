import XCTest
import Foundation
@testable import DictationPersistence
import DictationDomain

@MainActor func equal<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(actual,expected,file:file,line:line)
}
@MainActor func fails(_ work: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await work(); XCTFail("Expected rejection",file:file,line:line) } catch { }
}
@MainActor func databaseURL() throws -> URL {
    guard let path = ProcessInfo.processInfo.environment["B1_TEST_ROOT"] else { throw DatabaseError.invalidLocation }
    let base = URL(fileURLWithPath:path)
    guard FileManager.default.fileExists(atPath:base.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
    let folder = base.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    return folder.appendingPathComponent("test.sqlite")
}
@MainActor func answer(_ store: LearningStore, correct: Bool) async throws -> AnswerRecord {
    let session = try await store.startOrResume()
    let question = try XCTUnwrap(session.currentQuestion)
    return try await store.submit(sessionID:session.id,position:question.position,submissionID:UUID().uuidString,
                                  rawInput:correct ? question.spelling.uppercased() : "wrong-answer")
}
@MainActor func finishQuestion(_ store: LearningStore) async throws {
    let active = try await store.activeSession()
    let session = try XCTUnwrap(active)
    _ = try await store.advance(sessionID:session.id,expectedPosition:session.currentPosition)
}
