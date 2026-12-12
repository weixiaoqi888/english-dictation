import Foundation
import Darwin

public enum DatabaseLocation {
    /// Stable product identifier; must not be changed by a DMG/app upgrade.
    public static let applicationIdentifier = "org.englishdictation.app"
    public static let dataDirectoryName = "EnglishDictation"
    public static let databaseFilename = "learning.sqlite"
    /// Resolves only; does not create a directory or open a database.
    public static func userDatabaseURL() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        return databaseURL(applicationSupport: base)
    }
    public static func databaseURL(applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent(dataDirectoryName, isDirectory: true).appendingPathComponent(databaseFilename)
    }
}
func exclusivelyCreate(_ url: URL) throws {
    let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    guard fd >= 0 else {
        if errno == EEXIST { throw DatabaseError.existingDestination }
        throw DatabaseError.sqlite(Int32(errno), "Cannot exclusively create database file")
    }
    Darwin.close(fd)
}
