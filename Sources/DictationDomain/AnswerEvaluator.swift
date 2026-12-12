public enum AnswerEvaluationError: Error, Equatable, Sendable {
    case unsupportedVersion(Int)
}

public enum AnswerEvaluator {
    public static let version = 1
    public static func isCorrect(_ raw: String, expectedKey: String) throws -> Bool {
        let key = WordIdentity.comparisonKey(raw)
        guard !key.isEmpty else { throw CoreError.emptyAnswer }
        // Do not run the import validator here: nonempty misspellings count as errors.
        return key == expectedKey
    }
    public static let currentVersion = 2
    public static let supportedVersions: Set<Int> = [1, 2]

    public static func comparisonKeyV2(_ raw: String) -> String {
        WordIdentity.asciiSpaceAndCaseKey(raw)
    }

    public static func isCorrect(_ raw: String, expectedKey: String, version: Int) throws -> Bool {
        switch version {
        case 1: return try isCorrect(raw, expectedKey: expectedKey)
        case 2:
            let key = comparisonKeyV2(raw)
            guard !key.isEmpty else { throw CoreError.emptyAnswer }
            return key == expectedKey
        default: throw AnswerEvaluationError.unsupportedVersion(version)
        }
    }

    public static func validateSnapshot(_ spelling: String, version: Int) throws -> (spelling: String, key: String) {
        switch version {
        case 1: return try WordIdentity.validate(spelling)
        case 2: return try WordIdentity.validateLearningUnit(spelling)
        default: throw AnswerEvaluationError.unsupportedVersion(version)
        }
    }
}
