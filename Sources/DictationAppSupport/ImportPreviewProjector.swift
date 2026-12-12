import Foundation
import DictationImport
import DictationPersistence

struct ImportDisplayRow: Identifiable, Sendable {
    let id: Int
    let line: Int
    let spelling: String
    let meaning: String?
    let source: String?
    let fields: String
    let details: String
    let key: String?
    let selectable: Bool
    let needsConfirmation: Bool
    let conflict: Bool
    let category: String
}

struct ImportDisplayPreview: Sendable {
    let bound: DatabaseImportPreview
    let rows: [ImportDisplayRow]
    let byID: [Int: ImportDisplayRow]
    let existing: Int
    let fileDuplicates: Int
    let conflicts: Int
    let selectable: Int
}

actor ImportPreviewProjector {
    func prepare(_ data: Data) async throws -> ImportPreview {
        // Explicit generic executor even if caller/compiler default isolation changes.
        try await Task.detached {
            try await ImportValidator.prepare(data, checker: UnavailableSpellingChecker())
        }.value
    }

    func project(_ bound: DatabaseImportPreview) -> ImportDisplayPreview {
        let rows = bound.filePreview.rows.map { row in
            let existing = bound.existingRecords[row.recordNumber] != nil
            let conflict = row.issues.contains { $0.code == .conflictingDuplicate }
            let selectable = !existing && [.eligible, .needsConfirmation].contains(row.disposition)
            let category: String
            if existing { category = "词库已有（不覆盖）" }
            else {
                switch row.disposition {
                case .eligible: category = "合法新词"
                case .needsConfirmation: category = conflict ? "内容或来源冲突：请明确择一" : "合法新词：待人工确认"
                case .duplicate: category = "文件内部重复"
                case .invalid: category = "无效记录"
                case .ignoredBlank: category = "空白记录"
                }
            }
            return ImportDisplayRow(id: row.recordNumber, line: row.startLine,
                spelling: row.candidate?.spelling ?? row.rawFields.joined(separator: " | "),
                meaning: row.candidate?.values[.meaning], source: row.candidate?.values[.sourceName],
                fields: ImportField.allCases.filter { $0 != .word && $0 != .meaning }.compactMap { field in row.candidate?.values[field].map { field.rawValue + ": " + $0 } }.joined(separator: "\n"),
                details: row.issues.map(\.detail).joined(separator: "；"), key: row.candidate?.comparisonKey,
                selectable: selectable, needsConfirmation: row.disposition == .needsConfirmation,
                conflict: conflict, category: category)
        }
        return ImportDisplayPreview(bound: bound, rows: rows, byID: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }),
            existing: bound.existingRecords.count,
            fileDuplicates: bound.filePreview.rows.filter { bound.existingRecords[$0.recordNumber] == nil && $0.disposition == .duplicate }.count,
            conflicts: rows.filter { $0.conflict }.count, selectable: rows.filter { $0.selectable }.count)
    }

    func choose(_ preview: ImportDisplayPreview, selected: Set<Int>, record: Int?, allUncontested: Bool) -> Set<Int> {
        if allUncontested { return Set(preview.rows.filter { $0.selectable && !$0.conflict }.map(\.id)) }
        guard let record else { return [] }
        guard let row = preview.byID[record], row.selectable else { return selected }
        if selected.contains(record) { return selected.subtracting([record]) }
        // Clicking one conflict candidate is an explicit replacement of the prior choice.
        return Set(selected.filter { preview.byID[$0]?.key != row.key }).union([record])
    }

    func pendingCount(_ preview: ImportDisplayPreview, selected: Set<Int>) -> Int {
        selected.filter { preview.byID[$0]?.needsConfirmation == true }.count
    }

    func acknowledge(_ preview: ImportDisplayPreview, selected: Set<Int>) throws -> DatabaseImportRequest {
        let acknowledged = Set(selected.filter { preview.byID[$0]?.needsConfirmation == true })
        return try preview.bound.review(requestID: UUID().uuidString, selected: selected, acknowledged: acknowledged)
    }
}
