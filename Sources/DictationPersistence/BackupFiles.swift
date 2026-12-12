import Foundation
import Darwin
import CryptoKit

public enum BackupError: Error, Equatable, Sendable {
    case unsafePath, invalidPackage, incomplete, conflict, insufficientSpace, io(Int32), changedDuringValidation
}
/// Exclusive regular-file I/O; all artifacts retained on failure.
enum BackupFiles {
    static func directory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path else { throw BackupError.unsafePath }
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw BackupError.io(errno) }
        return fd
    }
    static func createDirectory(parent: Int32, name: String) throws {
        guard mkdirat(parent, name, S_IRWXU) == 0 else { throw errno == EEXIST ? BackupError.conflict : BackupError.io(errno) }
    }
    static func regular(_ url: URL) throws -> Int32 {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw BackupError.io(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(fd); throw BackupError.unsafePath
        }
        return fd
    }
    static func sync(_ fd: Int32) throws {
        guard fsync(fd) == 0 else { throw BackupError.io(errno) }
    }
    static func write(_ data: Data, at url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw errno == EEXIST ? BackupError.conflict : BackupError.io(errno) }
        var closed = false
        defer { if !closed { Darwin.close(fd) } }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw BackupError.io(errno) }
                offset += count
            }
        }
        try sync(fd)
        closed = true
        guard Darwin.close(fd) == 0 else { throw BackupError.io(errno) }
    }
    static func copyStandalone(_ from: URL, to: URL) throws {
        let source = try regular(from); defer { Darwin.close(source) }
        let target = Darwin.open(to.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard target >= 0 else { throw errno == EEXIST ? BackupError.conflict : BackupError.io(errno) }
        var closed = false
        defer { if !closed { Darwin.close(target) } }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(source, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw BackupError.io(errno) }
            if n == 0 { break }
            try buffer.withUnsafeBytes { raw in
                var offset = 0
                while offset < n {
                    let written = Darwin.write(target, raw.baseAddress!.advanced(by: offset), n - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw BackupError.io(errno) }
                    offset += written
                }
            }
        }
        try sync(target)
        closed = true
        guard Darwin.close(target) == 0 else { throw BackupError.io(errno) }
    }
    static func digestFile(_ url: URL) throws -> (bytes: Int64, sha256: String) {
        let fd = try regular(url); defer { Darwin.close(fd) }
        var hasher = SHA256(), size: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw BackupError.io(errno) }
            if n == 0 { break }
            hasher.update(data: Data(buffer.prefix(n))); size += Int64(n)
        }
        return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
    static func smallFileHeader(_ url: URL) throws -> [UInt8] {
        let fd = try regular(url); defer { Darwin.close(fd) }
        var header = [UInt8](repeating: 0, count: 100)
        guard Darwin.read(fd, &header, 100) == 100 else { throw BackupError.invalidPackage }
        return header
    }
    static func smallFile(_ url: URL) throws -> Data {
        let fd = try regular(url); defer { Darwin.close(fd) }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw BackupError.io(errno) }
            if n == 0 { break }
            guard data.count + n <= 65536 else { throw BackupError.invalidPackage }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }
    static func publish(parent: Int32, partial: String, final: String) throws {
        guard renameatx_np(parent, partial, parent, final, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST || errno == ENOTEMPTY ? BackupError.conflict : BackupError.io(errno)
        }
    }
    static func availableBytes(_ fd: Int32) throws -> Int64 {
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else { throw BackupError.io(errno) }
        let bytes = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
        return bytes.overflow || bytes.partialValue > UInt64(Int64.max) ? Int64.max : Int64(bytes.partialValue)
    }
}
