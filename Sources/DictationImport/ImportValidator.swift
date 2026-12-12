import Foundation
import CryptoKit
import DictationDomain

public enum ImportValidator {
    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func blank(_ value: String) -> Bool { value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private static func issue(_ value: String, field: ImportField) -> ImportIssue? {
        if value.utf8.count > field.maximumBytes { return ImportIssue(.fieldTooLong, field: field, detail: "字段超过 \(field.maximumBytes) UTF-8 字节，不截断。") }
        if value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && ![9, 10, 13].contains($0.value) }) {
            return ImportIssue(.controlCharacter, field: field, detail: "字段含不允许的控制字符。")
        }
        if field == .sourceURL || field == .licenseURL {
            guard !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }),
                  let url = URLComponents(string: value), let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil, url.url != nil else {
                return ImportIssue(.invalidURL, field: field, detail: "要求无用户名密码的 HTTP/HTTPS 绝对网址；不会访问该网址。")
            }
        }
        return nil
    }
    public static func prepare(_ data: Data, sourceDefaults: [ImportField: String] = [:],
                               checker: any SpellingChecking = UnavailableSpellingChecker()) async throws -> ImportPreview {
        var defaults: [ImportField: String] = [:]
        for (field, value) in sourceDefaults {
            guard field.isSource else { throw ImportPreparationError.invalidSourceDefault(field) }
            if let problem = issue(value, field: field), !(blank(value) && problem.code == .invalidURL) { throw ImportPreparationError.invalidSourceDefault(field) }
            if !blank(value) { defaults[field] = value }
        }
        let records = try CSVParser.parse(data)
        guard let first = records.first else { throw CSVFailure(.missingHeader) }
        let names = first.fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard Set(names).count == names.count else { throw CSVFailure(.duplicateHeader, line: first.line) }
        guard names.contains("word") else { throw CSVFailure(.missingHeader, line: first.line) }
        let headers = try names.map { name -> ImportField in
            guard let field = ImportField(rawValue: name) else { throw CSVFailure(.unknownHeader, line: first.line) }
            return field
        }
        var rows: [PreviewRow] = []
        for record in records.dropFirst() {
            var issues: [ImportIssue] = [], values = defaults
            if record.fields.allSatisfy({ blank($0) && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && ![9, 10, 13].contains($0.value) }) }) {
                rows.append(PreviewRow(recordNumber: record.number, startLine: record.line, rawFields: record.fields, candidate: nil, disposition: .ignoredBlank, issues: [], relatedRecords: [], spellingAssessment: nil)); continue
            }
            if record.fields.count != headers.count { issues.append(ImportIssue(.columnCount, detail: "实际列数 \(record.fields.count)，要求 \(headers.count)。")) }
            else {
                for (field, value) in zip(headers, record.fields) {
                    // Validate controls/size before interpreting whitespace as missing.
                    if let problem = issue(value, field: field), !(blank(value) && problem.code == .invalidURL) { issues.append(problem) }
                    if !blank(value) { values[field] = value }
                }
            }
            var identity: (spelling: String, key: String)?
            if let word = values[.word], !blank(word) {
                identity = try? WordIdentity.validateLearningUnit(word)
                if identity == nil { issues.append(ImportIssue(.unsupportedSpelling, field: .word, detail: "支持ASCII英文字母及词内普通撇号、连字符，词间仅允许普通空格；格式合法不代表拼写正确。")) }
            } else { issues.append(ImportIssue(.missingWord, field: .word, detail: "学习目标不能为空。")) }
            if let identity { values[.word] = identity.spelling }
            if values[.sourceName] == nil { values[.sourceName] = "用户提供，原始来源未知" }
            guard issues.isEmpty, let identity else {
                rows.append(PreviewRow(recordNumber: record.number, startLine: record.line, rawFields: record.fields, candidate: nil, disposition: .invalid, issues: issues, relatedRecords: [], spellingAssessment: nil)); continue
            }
            let candidate = ImportCandidate(spelling: identity.spelling, comparisonKey: identity.key, values: values)
            let assessment = await checker.assess(identity.spelling)
            let disposition: RowDisposition
            switch assessment {
            case .noIssueDetected: disposition = .eligible
            case .suspect(let reason): disposition = .needsConfirmation; issues.append(ImportIssue(.spellingSuspect, field: .word, detail: reason))
            case .unavailable(let reason): disposition = .needsConfirmation; issues.append(ImportIssue(.spellingUnavailable, field: .word, detail: reason))
            }
            rows.append(PreviewRow(recordNumber: record.number, startLine: record.line, rawFields: record.fields, candidate: candidate, disposition: disposition, issues: issues, relatedRecords: [], spellingAssessment: assessment))
        }
        let groups = Dictionary(grouping: rows.indices.filter { rows[$0].candidate != nil }, by: { rows[$0].candidate!.comparisonKey })
        var duplicateGroups: [DuplicateGroup] = []
        for indices in groups.values where indices.count > 1 {
            let ordered = indices.sorted(), firstIndex = ordered[0]
            func content(_ index: Int) -> [ImportField: String] {
                var values = rows[index].candidate!.values; values.removeValue(forKey: .word); return values
            }
            let conflict = ordered.dropFirst().contains { content($0) != content(firstIndex) }
            duplicateGroups.append(DuplicateGroup(comparisonKey: rows[firstIndex].candidate!.comparisonKey,
                                                  records: ordered.map { rows[$0].recordNumber }, hasConflict: conflict))
            for index in ordered {
                // Keep per-row links bounded; the complete group is stored once.
                rows[index].relatedRecords = [rows[index == firstIndex ? ordered[1] : firstIndex].recordNumber]
                if conflict {
                    rows[index].disposition = .needsConfirmation
                    rows[index].issues.append(ImportIssue(.conflictingDuplicate, detail: "同一比较键的内容或来源冲突；必须选择一条，不能自动合并。"))
                } else if index != firstIndex {
                    rows[index].disposition = .duplicate
                    rows[index].issues.append(ImportIssue(.duplicate, detail: "与记录 \(rows[firstIndex].recordNumber) 重复，保留首条候选及其原始大小写。"))
                }
            }
        }
        // Fixed field order, explicit nulls, row identity and stable array encoding.
        let canonical: [[Any]] = rows.map { row in
            [row.recordNumber, row.startLine, row.disposition.rawValue, row.candidate?.comparisonKey as Any? ?? NSNull(),
             ImportField.allCases.map { row.candidate?.values[$0] as Any? ?? NSNull() }]
        }
        let canonicalBytes = try JSONSerialization.data(withJSONObject: canonical, options: [.fragmentsAllowed])
        func count(_ disposition: RowDisposition) -> Int { rows.filter { $0.disposition == disposition }.count }
        return ImportPreview(originalBytes: data, originalSHA256: hash(data), candidatesSHA256: hash(canonicalBytes), rows: rows, duplicateGroups: duplicateGroups.sorted { $0.comparisonKey < $1.comparisonKey },
                             counts: PreviewCounts(eligible: count(.eligible), needsConfirmation: count(.needsConfirmation), duplicate: count(.duplicate), invalid: count(.invalid), ignoredBlank: count(.ignoredBlank)))
    }
}
