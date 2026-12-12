import Foundation
import Darwin

/// Points are durable intent/result boundaries; tests can terminate between the file action and result.
enum RestorePoint: String, CaseIterable, Sendable {
    case R0, candidateReady, R1, R2, oldQuiesced, auxiliaryRetired, R3, R4, oldMoved, R4done, R5, candidateInstalled, R5done, R6, R7, R7done
    case RB, candidateRetired, oldRestored, RBdone, RF
}
struct RestoreRecord: Codable {
    let sequence: Int
    let previousSHA256: String?
    let phase: String
    let context: RestoreContext
}
struct RestoreContext: Codable {
    let operationID: String
    let databaseName: String
    let hadOld: Bool
    let oldState: StoreState?
    let newActivation: String
    var candidateSHA256: String?
    var oldSHA256: String?
    var protectionName: String?
    var rollbackSHA256: String?
}
struct RestoreJournal {
    let directory: URL
    var context: RestoreContext
    var records: [RestoreRecord] = []
    var previousSHA256: String?
    var phase: RestorePoint? { records.last.flatMap { RestorePoint(rawValue: $0.phase) } }
    mutating func append(_ phase: RestorePoint, publication: (Bool) throws -> Void = { _ in }) throws {
        let record = RestoreRecord(sequence: records.count, previousSHA256: previousSHA256, phase: phase.rawValue, context: context)
        let bytes = try BackupService.encoded(record)
        let temp = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        try BackupFiles.write(bytes, at: temp)
        try publication(false)
        try RestoreFiles.move(temp, directory.appendingPathComponent(String(format: "%04d.json", records.count)))
        try publication(true)
        records.append(record); previousSHA256 = BackupService.hash(bytes)
    }
    private static func validTransition(from prior: RestorePoint?, to next: RestorePoint, hadOld: Bool) -> Bool {
        guard let prior else { return next == .R0 }
        // RF is terminal. RB may repeat when recovery itself was interrupted.
        if next == .RF { return prior != .RF && prior != .R7done }
        if next == .RB {
            return [.R0, .candidateReady, .R1, .R2, .oldQuiesced, .R3, .R4, .R4done, .R5, .R5done, .R6, .RB].contains(prior)
        }
        switch (prior, next) {
        case (.R0, .candidateReady), (.candidateReady, .R1), (.R1, .R2),
             (.oldQuiesced, .R3), (.R3, .R4), (.R4, .R4done), (.R4done, .R5),
             (.R5, .R5done), (.R5done, .R6), (.R6, .R7), (.R7, .R7done), (.RB, .RBdone): return true
        case (.R2, .oldQuiesced): return hadOld
        case (.R2, .R3): return !hadOld
        default: return false
        }
    }
    static func load(_ directory: URL) throws -> RestoreJournal {
        let fd = try BackupFiles.directory(directory); Darwin.close(fd)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard names.allSatisfy({ $0.hasSuffix(".json") || ($0.hasPrefix(".") && $0.hasSuffix(".tmp")) }) else { throw RestoreError.uncertainState }
        let files = names.filter { $0.hasSuffix(".json") }.sorted()
        var output: RestoreJournal?
        for (index, name) in files.enumerated() {
            guard name == String(format: "%04d.json", index) else { throw RestoreError.uncertainState }
            let bytes = try BackupFiles.smallFile(directory.appendingPathComponent(name))
            let record = try JSONDecoder().decode(RestoreRecord.self, from: bytes)
            guard record.sequence == index, record.previousSHA256 == output?.previousSHA256,
                  let next = RestorePoint(rawValue: record.phase),
                  validTransition(from: output?.phase, to: next, hadOld: record.context.hadOld),
                  UUID(uuidString: record.context.operationID) != nil,
                  record.context.databaseName == URL(fileURLWithPath: record.context.databaseName).lastPathComponent,
                  record.context.databaseName != ".", record.context.databaseName != "..",
                  record.context.newActivation.count == 32 else { throw RestoreError.uncertainState }
            if let prior = output?.context {
                guard prior.operationID == record.context.operationID, prior.databaseName == record.context.databaseName,
                      prior.newActivation == record.context.newActivation, prior.hadOld == record.context.hadOld else { throw RestoreError.uncertainState }
            }
            if let name = record.context.protectionName {
                guard name == URL(fileURLWithPath: name).lastPathComponent, name.hasSuffix(".edbackup") else { throw RestoreError.uncertainState }
            }
            if output == nil { output = RestoreJournal(directory: directory, context: record.context) }
            output!.context = record.context; output!.records.append(record); output!.previousSHA256 = BackupService.hash(bytes)
        }
        guard let output else { throw RestoreError.uncertainState }
        return output
    }
}
enum RestoreFiles {
    static func exists(_ url: URL) -> Bool { var s = stat(); return lstat(url.path, &s) == 0 }
    static func syncDirectory(_ url: URL) throws { let fd = try BackupFiles.directory(url); defer { Darwin.close(fd) }; try BackupFiles.sync(fd) }
    static func makeDirectory(_ url: URL) throws {
        let parent = try BackupFiles.directory(url.deletingLastPathComponent()); defer { Darwin.close(parent) }
        try BackupFiles.createDirectory(parent: parent, name: url.lastPathComponent)
        try BackupFiles.sync(parent)
    }
    static func move(_ source: URL, _ target: URL) throws {
        let from = try BackupFiles.directory(source.deletingLastPathComponent()); defer { Darwin.close(from) }
        let to = try BackupFiles.directory(target.deletingLastPathComponent()); defer { Darwin.close(to) }
        let fd = try BackupFiles.regular(source); Darwin.close(fd)
        guard renameatx_np(from, source.lastPathComponent, to, target.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else { throw BackupError.io(errno) }
        try BackupFiles.sync(to); try BackupFiles.sync(from)
    }
    static func syncFile(_ url: URL) throws { let fd = try BackupFiles.regular(url); defer { Darwin.close(fd) }; try BackupFiles.sync(fd) }
}
