import Foundation
import Darwin
import CryptoKit

enum CSVPublishFailure: Error, Equatable, Sendable {
    case permission, exists, unsafeLocation, write(Int32), integrity, unsupported, outcomeUnknown
}
struct CSVPublishError: Error, Sendable {
    let reason: CSVPublishFailure
    let temporary: URL?
}
struct CSVPublishedFile: Sendable {
    let url: URL
    let bytes: Int
    let sha256: String
    let writeMS: Double
    let verifyMS: Double
    let publishMS: Double
}
enum CSVPublishPoint: Sendable { case created, writing, syncing, closing, verifying, beforePublish, afterPublish }

/// Separate executor. No cleanup by path: failure artifacts are always retained.
actor CSVFilePublisher {
    typealias Hook = @Sendable (CSVPublishPoint, URL) throws -> Void
    typealias Write = @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    private let hook: Hook
    private let write: Write
    private let temporaryName: @Sendable () -> String
    init(hook: @escaping Hook = { _, _ in },
         write: @escaping Write = { Darwin.write($0, $1, $2) },
         temporaryName: @escaping @Sendable () -> String = { ".EnglishDictation-\(UUID().uuidString).incomplete" }) {
        self.hook = hook; self.write = write; self.temporaryName = temporaryName
    }

    func publish(_ data: Data, to destination: URL) throws -> CSVPublishedFile {
        let scope = destination.startAccessingSecurityScopedResource()
        defer { if scope { destination.stopAccessingSecurityScopedResource() } }
        var temporary: URL?
        var publishing = false
        do {
            guard destination.isFileURL, destination.pathExtension.lowercased() == "csv",
                  !destination.path.utf8.contains(0) else { throw CSVPublishFailure.unsafeLocation }
            let parent = destination.deletingLastPathComponent(), name = destination.lastPathComponent
            let dir = try Self.openDirectory(parent)
            var directoryClosed = false
            defer { if !directoryClosed { Darwin.close(dir) } }
            var existing = stat()
            if fstatat(dir, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 { throw CSVPublishFailure.exists }
            guard errno == ENOENT else { throw Self.failure(errno) }
            let partial = temporaryName()
            guard partial.hasSuffix(".incomplete"), !partial.contains("/"), !partial.utf8.contains(0) else {
                throw CSVPublishFailure.unsafeLocation
            }
            let url = parent.appendingPathComponent(partial)
            let fd = openat(dir, partial, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw Self.failure(errno) }
            temporary = url
            var closed = false
            defer { if !closed { Darwin.close(fd) } }
            var original = stat()
            guard fstat(fd, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
                  original.st_nlink == 1 else { throw CSVPublishFailure.integrity }
            try hook(.created, url)
            let start = ContinuousClock.now
            try hook(.writing, url)
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let requested = min(65536, raw.count - offset)
                    let n = write(fd, raw.baseAddress!.advanced(by: offset), requested)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0, n <= requested else { throw Self.failure(n >= 0 ? EIO : errno) }
                    offset += n
                }
            }
            try hook(.syncing, url)
            while fsync(fd) != 0 { if errno != EINTR { throw Self.failure(errno) } }
            // Never retry close after EINTR: descriptor ownership may already have ended.
            closed = true
            guard Darwin.close(fd) == 0 else { throw Self.failure(errno) }
            try hook(.closing, url)
            let writeMS = Self.ms(start)
            let verifyStart = ContinuousClock.now
            try hook(.verifying, url)
            let readFD = openat(dir, partial, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard readFD >= 0 else { throw CSVPublishFailure.integrity }
            var readerClosed = false
            defer { if !readerClosed { Darwin.close(readFD) } }
            var checked = stat()
            guard fstat(readFD, &checked) == 0, Self.same(original, checked),
                  checked.st_nlink == 1, checked.st_size == data.count else { throw CSVPublishFailure.integrity }
            let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            var hash = SHA256(), count = 0, buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = Darwin.read(readFD, &buffer, min(buffer.count, data.count - count + 1))
                if n < 0 && errno == EINTR { continue }
                guard n >= 0, n <= data.count - count else { throw CSVPublishFailure.integrity }
                if n == 0 { break }
                hash.update(data: Data(buffer.prefix(n))); count += n
            }
            guard count == data.count, hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
                throw CSVPublishFailure.integrity
            }
            let verifyMS = Self.ms(verifyStart)
            try hook(.beforePublish, url)
            var current = stat()
            guard fstatat(dir, partial, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  Self.same(original, current), current.st_nlink == 1,
                  current.st_size == checked.st_size,
                  current.st_mtimespec.tv_sec == checked.st_mtimespec.tv_sec,
                  current.st_mtimespec.tv_nsec == checked.st_mtimespec.tv_nsec else { throw CSVPublishFailure.integrity }
            let publishStart = ContinuousClock.now
            publishing = true
            if renameatx_np(dir, partial, dir, name, UInt32(RENAME_EXCL)) != 0 {
                let code = errno
                if [EEXIST, ENOTEMPTY, EACCES, EPERM, ENOTSUP, ENOSYS, EINVAL, EXDEV, EROFS, ENOSPC, EDQUOT].contains(code) {
                    publishing = false; throw Self.failure(code)
                }
                throw CSVPublishFailure.outcomeUnknown
            }
            try hook(.afterPublish, url)
            var final = stat()
            guard fstatat(dir, name, &final, AT_SYMLINK_NOFOLLOW) == 0, Self.same(original, final),
                  final.st_size == data.count, final.st_mtimespec.tv_sec == checked.st_mtimespec.tv_sec,
                  final.st_mtimespec.tv_nsec == checked.st_mtimespec.tv_nsec else { throw CSVPublishFailure.outcomeUnknown }
            // Metadata sync is requested, but no physical power-loss guarantee is made.
            guard fsync(dir) == 0 else { throw CSVPublishFailure.outcomeUnknown }
            readerClosed = true
            guard Darwin.close(readFD) == 0 else { throw CSVPublishFailure.outcomeUnknown }
            directoryClosed = true
            guard Darwin.close(dir) == 0 else { throw CSVPublishFailure.outcomeUnknown }
            return CSVPublishedFile(url: destination, bytes: count, sha256: expected,
                                    writeMS: writeMS, verifyMS: verifyMS, publishMS: Self.ms(publishStart))
        } catch {
            throw CSVPublishError(reason: publishing ? .outcomeUnknown : (error as? CSVPublishFailure ?? .write(EIO)), temporary: temporary)
        }
    }

    private static func same(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && b.st_mode & S_IFMT == S_IFREG
    }
    static func ms(_ start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now).components
        return Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
    }
    private static func failure(_ code: Int32) -> CSVPublishFailure {
        switch code {
        case EEXIST, ENOTEMPTY: .exists
        case EACCES, EPERM, EROFS: .permission
        case ELOOP, ENOTDIR: .unsafeLocation
        case ENOTSUP, ENOSYS, EINVAL, EXDEV: .unsupported
        default: .write(code)
        }
    }
    /// Pins each directory component without following symlinks; never enumerates a directory.
    private static func openDirectory(_ url: URL) throws -> Int32 {
        guard url.path.hasPrefix("/"), url.standardizedFileURL.path == url.path else { throw CSVPublishFailure.unsafeLocation }
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw failure(errno) }
        for component in url.pathComponents.dropFirst() {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            let closed = Darwin.close(fd)
            guard next >= 0 else { throw failure(code) }
            guard closed == 0 else { Darwin.close(next); throw CSVPublishFailure.write(EIO) }
            fd = next
        }
        return fd
    }
}
