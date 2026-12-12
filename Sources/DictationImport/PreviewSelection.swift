import Foundation
import CryptoKit

public enum PreviewSelectionError: Error, Equatable {
    case unknownRecord(Int), unselectableRecord(Int), confirmationRequired(Int), duplicateWord(String), unexpectedConfirmation(Int)
}
/// Pure file-level choice. This is not a database-bound import request or authorization token.
public struct PreviewSelection: Sendable {
    public let selectedRecords: [Int]
    public let acknowledgedRecords: [Int]
    public let originalSHA256: String
    public let candidatesSHA256: String
    public let selectionSHA256: String
    public let candidates: [ImportCandidate]

    public static func review(_ preview: ImportPreview, selected: Set<Int>, acknowledged: Set<Int>) throws -> PreviewSelection {
        var keys: Set<String> = [], candidates: [ImportCandidate] = []
        let byRecord = Dictionary(uniqueKeysWithValues: preview.rows.map { ($0.recordNumber, $0) })
        for id in acknowledged where !selected.contains(id) { throw PreviewSelectionError.unexpectedConfirmation(id) }
        for id in selected.sorted() {
            guard let row = byRecord[id] else { throw PreviewSelectionError.unknownRecord(id) }
            guard [.eligible, .needsConfirmation].contains(row.disposition), let candidate = row.candidate else { throw PreviewSelectionError.unselectableRecord(id) }
            if row.disposition == .needsConfirmation && !acknowledged.contains(id) { throw PreviewSelectionError.confirmationRequired(id) }
            guard keys.insert(candidate.comparisonKey).inserted else { throw PreviewSelectionError.duplicateWord(candidate.comparisonKey) }
            candidates.append(candidate)
        }
        let canonical: [Any] = [preview.formatVersion, preview.originalSHA256, preview.candidatesSHA256, selected.sorted(), acknowledged.sorted()]
        let bytes = try JSONSerialization.data(withJSONObject: canonical)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return PreviewSelection(selectedRecords: selected.sorted(), acknowledgedRecords: acknowledged.sorted(), originalSHA256: preview.originalSHA256,
                                candidatesSHA256: preview.candidatesSHA256, selectionSHA256: digest, candidates: candidates)
    }
}
