import DictationDomain

/// Complete library at one database revision. Contains no content or answer history.
public struct LibrarySnapshot: Sendable, Equatable {
    public let identity: LibraryIdentity
    public let statistics: LibraryStatistics
    public let words: [WordRecord]

    init(identity: LibraryIdentity, statistics: LibraryStatistics, words: [WordRecord]) throws {
        guard !identity.libraryID.isEmpty, !identity.activationID.isEmpty,
              identity.schemaVersion == 2, identity.dataRevision >= 0,
              Set(words.map(\.id)).count == words.count,
              Set(words.map(\.key)).count == words.count else {
            throw DatabaseError.invariantViolation("Invalid library identity or duplicate records")
        }
        var a = 0, b = 0, c = 0
        for word in words {
            let validated = try WordIdentity.validateLearningUnit(word.spelling)
            guard !word.id.isEmpty, validated.key == word.key else {
                throw DatabaseError.invariantViolation("Invalid library word identity")
            }
            _ = try LearningState(group: word.state.group, streak: word.state.streak)
            switch word.state.group { case .a: a += 1; case .b: b += 1; case .c: c += 1 }
        }
        guard statistics == LibraryStatistics(a: a, b: b, c: c, total: words.count) else {
            throw DatabaseError.invariantViolation("Library statistics and records disagree")
        }
        self.identity = identity
        self.statistics = statistics
        self.words = words
    }

    /// In-memory projection only. Export callers must use the complete `words` array.
    public func wordsMatching(_ query: String = "") -> [WordRecord] {
        words.filter { WordIdentity.matchesSearch($0.spelling, query: query) }.sorted {
            $0.key == $1.key ? $0.id < $1.id : $0.key < $1.key
        }
    }
}

extension LearningStore {
    /// Uses the existing open store; never opens/creates a database or repairs data.
    public func fetchLibrarySnapshot() throws -> LibrarySnapshot {
        try db.readTransaction {
            let identity = try libraryIdentity()
            let statistics = try fetchLibraryStatistics()
            let words = try allWords()
            return try LibrarySnapshot(identity: identity, statistics: statistics, words: words)
        }
    }
}
