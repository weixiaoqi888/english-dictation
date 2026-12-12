import Foundation

public enum WordGroup: String, Codable, Sendable, CaseIterable { case a = "A", b = "B", c = "C" }
public enum SessionPhase: String, Codable, Sendable { case answering, feedback, completed }
public enum CoreError: Error, Equatable, Sendable {
    case emptyWord, unsupportedSpelling, invalidState, emptyAnswer, emptyLibrary
    case notFound, wrongQuestion, alreadyAnswered, requestConflict, noFeedback, completedSession
    case invalidContent, invalidSource
}
public struct LearningState: Equatable, Codable, Sendable {
    public let group: WordGroup
    public let streak: Int
    public init(group: WordGroup, streak: Int = 0) throws {
        guard (group == .b && (0...1).contains(streak)) || (group != .b && streak == 0) else { throw CoreError.invalidState }
        self.group = group; self.streak = streak
    }
}
public struct WordRecord: Equatable, Sendable {
    public let id: String
    public let spelling: String
    public let key: String
    public let state: LearningState
    public init(id: String, spelling: String, key: String, state: LearningState) {
        self.id = id; self.spelling = spelling; self.key = key; self.state = state
    }
}
public struct LibraryStatistics: Equatable, Sendable {
    public let a: Int, b: Int, c: Int, total: Int
    public init(a: Int, b: Int, c: Int, total: Int) { self.a = a; self.b = b; self.c = c; self.total = total }
}
public struct Question: Equatable, Sendable {
    public let position: Int
    public let wordID: String
    public let spelling: String
    public let expectedKey: String
    public let groupAtSelection: WordGroup
    public let contentID: String?
    public init(position: Int, wordID: String, spelling: String, expectedKey: String, groupAtSelection: WordGroup, contentID: String?) {
        self.position = position; self.wordID = wordID; self.spelling = spelling; self.expectedKey = expectedKey
        self.groupAtSelection = groupAtSelection; self.contentID = contentID
    }
}
public struct AnswerRecord: Equatable, Sendable {
    public let id: String, sessionID: String, submissionID: String, rawInput: String
    public let position: Int
    public let correct: Bool
    public let before: LearningState, after: LearningState
    public let answeredAt: Int64
    public init(id: String, sessionID: String, submissionID: String, rawInput: String, position: Int,
                correct: Bool, before: LearningState, after: LearningState, answeredAt: Int64) {
        self.id = id; self.sessionID = sessionID; self.submissionID = submissionID; self.rawInput = rawInput
        self.position = position; self.correct = correct; self.before = before; self.after = after; self.answeredAt = answeredAt
    }
}
public struct SessionSnapshot: Equatable, Sendable {
    public let answerVersion: Int
    public let id: String
    public let phase: SessionPhase
    public let currentPosition: Int
    public let questions: [Question]
    public let answers: [AnswerRecord]
    public var currentQuestion: Question? { questions.indices.contains(currentPosition) ? questions[currentPosition] : nil }
    public var feedback: AnswerRecord? { phase == .feedback ? answers.first { $0.position == currentPosition } : nil }
    public init(id: String, answerVersion: Int, phase: SessionPhase, currentPosition: Int, questions: [Question], answers: [AnswerRecord]) {
        self.answerVersion = answerVersion
        self.id = id; self.phase = phase; self.currentPosition = currentPosition; self.questions = questions; self.answers = answers
    }
}
public enum ReviewStatus: String, Sendable, Codable { case unverified, verified, rejected }
public struct SourceRecord: Equatable, Sendable {
    public let id: String
    public let kind: String, name: String
    public let url: String?, entryID: String?, version: String?, checksum: String?
    public let licenseName: String?, licenseText: String?, licenseURL: String?, attribution: String?, modifications: String?
    public let rightsStatus: ReviewStatus
    public init(id: String = UUID().uuidString, kind: String, name: String, url: String? = nil, entryID: String? = nil,
                version: String? = nil, checksum: String? = nil, licenseName: String? = nil, licenseText: String? = nil,
                licenseURL: String? = nil, attribution: String? = nil, modifications: String? = nil, rightsStatus: ReviewStatus = .unverified) {
        self.id = id; self.kind = kind; self.name = name; self.url = url; self.entryID = entryID; self.version = version
        self.checksum = checksum; self.licenseName = licenseName; self.licenseText = licenseText; self.licenseURL = licenseURL
        self.attribution = attribution; self.modifications = modifications; self.rightsStatus = rightsStatus
    }
}
public struct ContentField: Equatable, Sendable {
    public let text: String, sourceID: String
    public let review: ReviewStatus
    public init(_ text: String, sourceID: String, review: ReviewStatus = .unverified) {
        self.text = text; self.sourceID = sourceID; self.review = review
    }
}
public struct WordContent: Equatable, Sendable {
    public let id: String, wordID: String
    public let revision: Int
    public let ipa: ContentField?, meaning: ContentField?, sentence: ContentField?, translation: ContentField?
    public init(id: String, wordID: String, revision: Int, ipa: ContentField?, meaning: ContentField?, sentence: ContentField?, translation: ContentField?) {
        self.id = id; self.wordID = wordID; self.revision = revision; self.ipa = ipa; self.meaning = meaning; self.sentence = sentence; self.translation = translation
    }
}
