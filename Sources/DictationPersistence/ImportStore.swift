import Foundation
import DictationDomain
import DictationImport

public enum DatabaseImportError: Error, Equatable, Sendable {
    case stalePreview, wrongDatabase, requestConflict, invalidRequestID, emptySelection, existingWord(Int), corruptReceipt
}
public struct LibraryIdentity: Equatable, Codable, Sendable {
    public let libraryID: String, activationID: String
    public let schemaVersion: Int
    public let dataRevision: Int64
}
public struct DatabasePreviewCounts: Equatable, Sendable {
    public let eligible: Int, needsConfirmation: Int, duplicates: Int, invalid: Int, ignored: Int
}
public struct DatabaseImportPreview: Sendable {
    public let filePreview: ImportPreview
    public let identity: LibraryIdentity
    /// Record number -> existing word ID, across A/B/C. Existing rows are not selectable.
    public let existingRecords: [Int: String]
    public let counts: DatabasePreviewCounts
    public func review(requestID: String, selected: Set<Int>, acknowledged: Set<Int>) throws -> DatabaseImportRequest {
        guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, requestID.utf8.count <= 256 else { throw DatabaseImportError.invalidRequestID }
        guard !selected.isEmpty else { throw DatabaseImportError.emptySelection }
        for id in selected where existingRecords[id] != nil { throw DatabaseImportError.existingWord(id) }
        let selection = try PreviewSelection.review(filePreview, selected: selected, acknowledged: acknowledged)
        let binding: [Any] = [1, identity.libraryID, identity.activationID, identity.schemaVersion, identity.dataRevision,
                              selection.originalSHA256, selection.candidatesSHA256, selection.selectionSHA256]
        let data = try JSONSerialization.data(withJSONObject: binding)
        return DatabaseImportRequest(requestID: requestID, identity: identity, selection: selection,
                                     confirmationSHA256: digest(String(decoding: data, as: UTF8.self)),
                                     counts: counts, inputCount: filePreview.rows.count)
    }
}
/// Opaque immutable request, created only by a bound preview's review operation.
public struct DatabaseImportRequest: Sendable {
    public let requestID: String, identity: LibraryIdentity, selection: PreviewSelection, confirmationSHA256: String
    let counts: DatabasePreviewCounts
    let inputCount: Int
}
public struct ImportResult: Equatable, Codable, Sendable {
    public let requestID: String, libraryID: String, activationID: String, confirmationSHA256: String
    public let wordIDs: [String]
    public let completedAt: Int64
    public var insertedCount: Int { wordIDs.count }
}
// Synchronous test fault injection; never suspends inside a database transaction.
enum ImportWritePoint: Equatable, Sendable { case afterSource(Int), afterWord(Int), afterContent(Int), afterBatch }

extension LearningStore {
    public func libraryIdentity() throws -> LibraryIdentity {
        try db.readTransaction {
            guard let row = try db.rows("SELECT * FROM library_metadata WHERE singleton=1").first else { throw DatabaseError.schemaMismatch }
            return try LibraryIdentity(libraryID: row.text("library_id"), activationID: row.text("activation_id"),
                                       schemaVersion: schemaVersion(), dataRevision: row.int("data_revision"))
        }
    }
    public func bindImportPreview(_ file: ImportPreview) throws -> DatabaseImportPreview {
        try db.readTransaction {
            let identity = try libraryIdentity()
            let keys = Dictionary(uniqueKeysWithValues: try db.rows("SELECT word_key,id FROM words").map { (try $0.text("word_key"), try $0.text("id")) })
            var existing: [Int: String] = [:]
            var eligible = 0, pending = 0, duplicates = 0, invalid = 0, ignored = 0
            for row in file.rows {
                if let key = row.candidate?.comparisonKey, let id = keys[key] {
                    existing[row.recordNumber] = id; duplicates += 1
                } else {
                    switch row.disposition {
                    case .eligible: eligible += 1
                    case .needsConfirmation: pending += 1
                    case .duplicate: duplicates += 1
                    case .invalid: invalid += 1
                    case .ignoredBlank: ignored += 1
                    }
                }
            }
            return DatabaseImportPreview(filePreview: file, identity: identity, existingRecords: existing,
                                         counts: DatabasePreviewCounts(eligible: eligible, needsConfirmation: pending, duplicates: duplicates, invalid: invalid, ignored: ignored))
        }
    }
    /// For restart/response-loss recovery: caller retains request ID + confirmation digest.
    /// Only receipts from the currently activated library are eligible.
    public func importReceipt(requestID: String, confirmationSHA256: String) throws -> ImportResult? {
        try db.readTransaction {
            let identity = try libraryIdentity()
            return try receipt(requestID: requestID, confirmation: confirmationSHA256, identity: identity)
        }
    }
    private func receipt(requestID: String, confirmation: String, identity: LibraryIdentity) throws -> ImportResult? {
        guard let row = try db.rows("SELECT * FROM import_batches WHERE activation_id=? AND request_id=?", [.text(identity.activationID), .text(requestID)]).first else { return nil }
        guard try row.text("confirmation_sha256") == confirmation, try row.text("library_id") == identity.libraryID else { throw DatabaseImportError.requestConflict }
        let result = try JSONDecoder().decode(ImportResult.self, from: Data(row.text("result_json").utf8))
        guard result.requestID == requestID, result.activationID == identity.activationID,
              result.libraryID == identity.libraryID, result.confirmationSHA256 == confirmation,
              try result.wordIDs.count == Int(row.int("inserted_count")) else { throw DatabaseImportError.corruptReceipt }
        return result
    }
    public func confirmImport(_ request: DatabaseImportRequest) throws -> ImportResult {
        try confirmImport(request, fault: nil)
    }
    func confirmImport(_ request: DatabaseImportRequest, fault: (@Sendable (ImportWritePoint) throws -> Void)?) throws -> ImportResult {
        try db.transaction {
            let current = try libraryIdentity()
            guard current.libraryID == request.identity.libraryID, current.activationID == request.identity.activationID,
                  current.schemaVersion == request.identity.schemaVersion else { throw DatabaseImportError.wrongDatabase }
            // Idempotent receipt lookup must precede revision check: our own successful write advances it.
            if let prior = try receipt(requestID: request.requestID, confirmation: request.confirmationSHA256, identity: current) { return prior }
            guard current.dataRevision == request.identity.dataRevision else { throw DatabaseImportError.stalePreview }
            guard !request.selection.candidates.isEmpty else { throw DatabaseImportError.emptySelection }
            var seen: Set<String> = []
            for candidate in request.selection.candidates {
                guard seen.insert(candidate.comparisonKey).inserted,
                      try db.scalar("SELECT count(*) FROM words WHERE word_key=?", [.text(candidate.comparisonKey)]) == 0 else { throw DatabaseImportError.stalePreview }
            }
            var ids: [String] = []
            for (index, candidate) in request.selection.candidates.enumerated() {
                let v = candidate.values
                let source = SourceRecord(kind: "user_csv", name: v[.sourceName] ?? "用户提供，原始来源未知", url: v[.sourceURL], entryID: v[.entryID],
                                          version: v[.sourceVersion], checksum: request.selection.originalSHA256,
                                          licenseName: v[.licenseName], licenseText: v[.licenseText], licenseURL: v[.licenseURL],
                                          attribution: v[.attribution], modifications: "CSV import; received locally; external acquisition time unknown")
                try saveSource(source)
                try fault?(.afterSource(index))
                let inserted = try addWordInTransaction(candidate.spelling, sourceID: source.id)
                guard inserted.inserted else { throw DatabaseImportError.stalePreview }
                ids.append(inserted.word.id)
                try fault?(.afterWord(index))
                func field(_ key: ImportField) -> ContentField? { v[key].map { ContentField($0, sourceID: source.id) } }
                if [ImportField.ipa, .meaning, .sentence, .translation].contains(where: { v[$0] != nil }) {
                    _ = try appendContentInTransaction(wordID: inserted.word.id, ipa: field(.ipa), meaning: field(.meaning), sentence: field(.sentence), translation: field(.translation))
                }
                try fault?(.afterContent(index))
            }
            guard ids.count == request.selection.candidates.count else { throw DatabaseError.invariantViolation("Import count mismatch") }
            let result = ImportResult(requestID: request.requestID, libraryID: current.libraryID, activationID: current.activationID,
                                      confirmationSHA256: request.confirmationSHA256, wordIDs: ids, completedAt: nowMilliseconds())
            let json = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            try db.execute("""
            INSERT INTO import_batches(activation_id,request_id,library_id,schema_version,preview_revision,
              original_sha256,candidates_sha256,confirmation_sha256,rule_version,input_count,duplicate_count,
              invalid_count,pending_count,ignored_count,inserted_count,result_json,completed_at)
            VALUES(?,?,?,?,?,?,?,?,1,?,?,?,?,?,?,?,?)
            """, [.text(current.activationID), .text(request.requestID), .text(current.libraryID), .integer(Int64(current.schemaVersion)), .integer(request.identity.dataRevision),
                  .text(request.selection.originalSHA256), .text(request.selection.candidatesSHA256), .text(request.confirmationSHA256),
                  .integer(Int64(request.inputCount)), .integer(Int64(request.counts.duplicates)), .integer(Int64(request.counts.invalid)),
                  .integer(Int64(request.counts.needsConfirmation)), .integer(Int64(request.counts.ignored)), .integer(Int64(ids.count)), .text(json), .integer(result.completedAt)])
            try fault?(.afterBatch)
            return result
        }
    }
#if DEBUG
    /// Debug-only subprocess hook, gated to the test script's marked database root.
    @_spi(Testing) public func testImportProcessExit(_ request: DatabaseImportRequest, afterWord action: @escaping @Sendable () -> Void) throws -> ImportResult {
        guard let root = ProcessInfo.processInfo.environment["B1_TEST_ROOT"] else { throw DatabaseError.invalidLocation }
        let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL
        guard db.url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(base.path + "/"),
              FileManager.default.fileExists(atPath: base.appendingPathComponent(".b1-test-root").path) else { throw DatabaseError.invalidLocation }
        return try confirmImport(request) { point in if point == .afterWord(0) { action() } }
    }
#endif
}
