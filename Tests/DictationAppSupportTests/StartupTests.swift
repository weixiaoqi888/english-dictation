import XCTest
import Foundation
import DictationAppSupport
import DictationPersistence
import DictationDomain

@MainActor
final class StartupTests: XCTestCase {
    private func location() throws -> URL {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["B1_TEST_ROOT"])
        let root = URL(fileURLWithPath: path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".b1-test-root").path))
        return root.appendingPathComponent(UUID().uuidString + "/learning.sqlite")
    }
    func testFreshInspectionDoesNotCreateDirectory() async throws {
        let url = try location()
        let state = await StartupService(databaseURL: url).inspect()
        XCTAssertEqual(state, .welcome)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }
    func testConfirmedCreationAndReopen() async throws {
        let url = try location()
        let service = StartupService(databaseURL: url)
        let created = await service.createConfirmedLibrary()
        XCTAssertEqual(created, .ready(statistics: LibraryStatistics(a: 0, b: 0, c: 0, total: 0), hasSession: false))
        try await service.close()
        let reopened = await service.inspect()
        XCTAssertEqual(reopened, .ready(statistics: LibraryStatistics(a: 0, b: 0, c: 0, total: 0), hasSession: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        try await service.close()
    }
    func testMissingDatabaseWithEvidenceRefusesCreation() async throws {
        let url = try location(), fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let evidence = url.deletingLastPathComponent().appendingPathComponent(".learning.sqlite.store-state.json")
        let data = Data("damaged".utf8)
        try data.write(to: evidence)
        let service = StartupService(databaseURL: url)
        guard case .blocked = await service.inspect() else { return XCTFail("Expected blocked") }
        guard case .blocked = await service.createConfirmedLibrary() else { return XCTFail("Expected blocked") }
        XCTAssertEqual(try Data(contentsOf: evidence), data)
        XCTAssertFalse(fm.fileExists(atPath: url.path))
    }
    func testCorruptDatabasePreserved() async throws {
        let url = try location()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data("not sqlite".utf8)
        try bytes.write(to: url)
        guard case .blocked = await StartupService(databaseURL: url).inspect() else { return XCTFail("Expected blocked") }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
    func testExistingSessionAndWordsPreserved() async throws {
        let url = try location(), store = try LearningStore(databaseURL: url)
        _ = try await store.addWord("substantial")
        let original = try await store.startOrResume()
        try await store.close()
        let service = StartupService(databaseURL: url)
        let result = await service.inspect()
        XCTAssertEqual(result, .ready(statistics: LibraryStatistics(a: 1, b: 0, c: 0, total: 1), hasSession: true))
        try await service.close()
        let reopened = try LearningStore(databaseURL: url, allowCreation: false)
        let session = try await reopened.activeSession()
        XCTAssertEqual(session?.id, original.id)
        let count = try await reopened.answerCount()
        XCTAssertEqual(count, 0)
        try await reopened.close()
    }
    func testOpenExistingNeverCreatesDatabase() throws {
        let url = try location()
        XCTAssertThrowsError(try LearningStore(databaseURL: url, allowCreation: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    func testInvalidAcceptanceArgumentDoesNotFallBack() throws {
        XCTAssertThrowsError(try StartupService.resolvedURL(arguments: ["app", "--acceptance-root"]))
        XCTAssertThrowsError(try StartupService.resolvedURL(arguments: ["app", "--acceptance-root", "relative"]))
    }
    func testConfirmationRechecksFilesystem() async throws {
        let url = try location()
        let isolated = StartupService(databaseURL: url)
        let state = await isolated.inspect()
        XCTAssertEqual(state, .welcome)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("evidence".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("retained.work"))
        guard case .blocked = await isolated.createConfirmedLibrary() else { return XCTFail("Expected blocked") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
