import Foundation
import Darwin
import DictationImport

enum CSVFileReadError: Error { case unsupportedFile, unavailable }

/// Only the explicitly selected regular CSV file. No directory enumeration or writes.
actor CSVFileReader {
    func read(_ url: URL) throws -> Data {
        guard url.isFileURL, url.pathExtension.lowercased() == "csv" else {
            throw CSVFileReadError.unsupportedFile
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW) } ?? -1
        }
        guard fd >= 0 else { throw CSVFileReadError.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw CSVFileReadError.unsupportedFile
        }
        guard info.st_size <= CSVParser.maximumFileBytes else { throw CSVFailure(.fileTooLarge) }
        return try Self.readBounded { try handle.read(upToCount: $0) ?? Data() }
    }

    /// Read at most the limit plus one detection byte even if the file grows after fstat.
    static func readBounded(next: (Int) throws -> Data) throws -> Data {
        var data = Data()
        while true {
            try Task.checkCancellation()
            let size = min(64 * 1024, CSVParser.maximumFileBytes - data.count + 1)
            let chunk = try next(size)
            guard chunk.count <= size, chunk.count <= CSVParser.maximumFileBytes - data.count else {
                throw CSVFailure(.fileTooLarge)
            }
            if chunk.isEmpty { return data }
            data.append(chunk)
        }
    }
}
