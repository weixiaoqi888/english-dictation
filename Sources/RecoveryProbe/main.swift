import Foundation
import Darwin
import CSQLite
import DictationDomain
@_spi(Testing) import DictationPersistence
import DictationImport

// Test-only executable. Never included in a future application bundle.
@main struct RecoveryProbe {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 3, let root = ProcessInfo.processInfo.environment["B1_TEST_ROOT"] else { exit(64) }
        let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL
        let url = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(base.path + "/"), FileManager.default.fileExists(atPath: base.appendingPathComponent(".b1-test-root").path) else { exit(65) }
#if DEBUG
        if args[1].hasPrefix("backup-crash-") {
            let store = try LearningStore(databaseURL: url)
            let phase = String(args[1].dropFirst("backup-crash-".count))
            _ = try await store.testBackupProcessExit(in: url.deletingLastPathComponent(), backupID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!, phase: phase) { fflush(nil); _exit(81) }
            exit(82)
        }
#endif
#if DEBUG
        if args[1] == "hold-initialization" {
            try LearningStore.testHoldInitialization(at: url) {
                print("INITIALIZATION_READY"); fflush(nil)
                _ = readLine()
            }
            return
        }
        if args[1].hasPrefix("restore-crash-") {
            let backupPath = try String(contentsOf: url.deletingLastPathComponent().appendingPathComponent("restore-backup-path.txt"), encoding: .utf8)
            try RestoreCoordinator.testProcessExit(from: URL(fileURLWithPath: backupPath), to: url, phase: String(args[1].dropFirst("restore-crash-".count))) { fflush(nil); _exit(83) }
            exit(84)
        }
#endif
        switch args[1] {
        case "hold-connection":
            let store = try LearningStore(databaseURL: url)
            print("LEASE_READY"); fflush(nil)
            _ = readLine()
            try await store.close()
        case "try-open":
            do { let store = try LearningStore(databaseURL: url); try await store.close(); exit(0) }
            catch { exit(85) }

        case "import-commit", "import-uncommitted":
            let store = try LearningStore(databaseURL: url)
            let file = try await ImportValidator.prepare(Data("word,meaning_zh\napple,TEST_ONLY\nwindow,TEST_ONLY".utf8))
            let preview = try await store.bindImportPreview(file)
            let request = try preview.review(requestID: "TEST_ONLY_process_import", selected: [2,3], acknowledged: [2,3])
            // The caller's durable correlation record, not a production UI implementation.
            try Data(request.confirmationSHA256.utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("import-digest.txt"), options: .withoutOverwriting)
            if args[1] == "import-uncommitted" {
#if DEBUG
                _ = try await store.testImportProcessExit(request) { fflush(nil); _exit(78) }
#else
                exit(64)
#endif
            } else {
                _ = try await store.confirmImport(request)
                fflush(nil); _exit(0) // committed, caller receives no receipt
            }
        case "import-receipt":
            let store = try LearningStore(databaseURL: url)
            let digest = try String(contentsOf: url.deletingLastPathComponent().appendingPathComponent("import-digest.txt"), encoding: .utf8)
            guard let result = try await store.importReceipt(requestID: "TEST_ONLY_process_import", confirmationSHA256: digest),
                  result.insertedCount == 2, try await store.fetchLibraryStatistics().a == 2 else { exit(79) }
            try await store.close()
        case "seed-feedback":
            let store = try LearningStore(databaseURL: url)
            _ = try await store.addWord("apple")
            let session = try await store.startOrResume()
            _ = try await store.submit(sessionID: session.id, position: 0, submissionID: "probe-commit", rawInput: "wrong")
            // Deliberately no close; simulates process loss after successful commit.
            print("COMMITTED_FEEDBACK")
            fflush(nil)
            _exit(0)
        case "verify-feedback":
            let store = try LearningStore(databaseURL: url)
            guard let session = try await store.activeSession(), session.phase == .feedback, session.answers.count == 1,
                  session.feedback?.rawInput == "wrong", session.feedback?.after.group == .b else { exit(66) }
            let stats = try await store.fetchLibraryStatistics()
            guard stats.b == 1, stats.total == 1 else { exit(67) }
            let retry = try await store.submit(sessionID: session.id, position: 0, submissionID: "probe-commit", rawInput: "wrong")
            guard retry == session.feedback, try await store.answerCount() == 1 else { exit(68) }
            try await store.close()
            print("VERIFIED_FEEDBACK_REOPEN_IDEMPOTENCY")
        case "crash-uncommitted":
            let store = try LearningStore(databaseURL: url)
            try await store.close()
            var db: OpaquePointer?
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { exit(69) }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE; UPDATE words SET group_code='C',b_correct_streak=0;", nil, nil, nil) == SQLITE_OK else { exit(70) }
            print("UNCOMMITTED_WRITE_THEN_PROCESS_EXIT")
            fflush(nil)
            _exit(77)
        default: exit(64)
        }
    }
}
