import Foundation

public struct CSVFailure: Error, Equatable, Sendable {
    public enum Code: String, Sendable { case fileTooLarge, invalidUTF8, fieldTooLarge, tooManyRecords, malformedQuotes, bareCR, missingHeader, duplicateHeader, unknownHeader }
    public let code: Code
    public let line: Int
    public init(_ code: Code, line: Int = 1) { self.code = code; self.line = line }
}
public struct CSVRecord: Equatable, Sendable {
    public let number: Int
    public let line: Int
    public let fields: [String]
}
public enum CSVParser {
    public static let maximumFileBytes = 10 * 1024 * 1024
    public static let maximumFieldBytes = 64 * 1024
    public static let maximumRecords = 100_000

    /// Pure in-memory parser. No filesystem, database or network access.
    public static func parse(_ data: Data) throws -> [CSVRecord] {
        guard data.count <= maximumFileBytes else { throw CSVFailure(.fileTooLarge) }
        guard String(data: data, encoding: .utf8) != nil else { throw CSVFailure(.invalidUTF8) }
        let bytes = Array(data)
        var i = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        enum State { case start, plain, quoted, closed }
        var state = State.start
        var field: [UInt8] = [], fields: [String] = [], records: [CSVRecord] = []
        var line = 1, startLine = 1, touched = false
        func append(_ byte: UInt8) throws {
            guard field.count < maximumFieldBytes else { throw CSVFailure(.fieldTooLarge, line: line) }
            field.append(byte)
        }
        func finishField() {
            fields.append(String(decoding: field, as: UTF8.self)); field.removeAll(keepingCapacity: true); state = .start
        }
        func finishRecord() throws {
            finishField()
            guard records.count < maximumRecords + 1 else { throw CSVFailure(.tooManyRecords, line: startLine) }
            records.append(CSVRecord(number: records.count + 1, line: startLine, fields: fields))
            fields.removeAll(keepingCapacity: true); touched = false
        }
        while i < bytes.count {
            let b = bytes[i]
            if state == .quoted {
                if b == 34 { state = .closed }
                else {
                    if b == 13 {
                        guard i + 1 < bytes.count, bytes[i + 1] == 10 else { throw CSVFailure(.bareCR, line: line) }
                        try append(b); i += 1; try append(10); line += 1
                    } else { try append(b); if b == 10 { line += 1 } }
                }
            } else if b == 44 {
                finishField(); touched = true
            } else if b == 10 || b == 13 {
                if b == 13 {
                    guard i + 1 < bytes.count, bytes[i + 1] == 10 else { throw CSVFailure(.bareCR, line: line) }
                    i += 1
                }
                try finishRecord(); line += 1; startLine = line
            } else if b == 34 {
                if state == .start { state = .quoted; touched = true }
                else if state == .closed { try append(34); state = .quoted }
                else { throw CSVFailure(.malformedQuotes, line: line) }
            } else {
                guard state != .closed else { throw CSVFailure(.malformedQuotes, line: line) }
                try append(b); state = .plain; touched = true
            }
            i += 1
        }
        guard state != .quoted else { throw CSVFailure(.malformedQuotes, line: line) }
        if touched || !fields.isEmpty || !field.isEmpty { try finishRecord() }
        return records
    }
}
