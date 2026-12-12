import Foundation

public enum WordIdentity {
    public static let version = 1
    public static func comparisonKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    public static func validate(_ input: String) throws -> (spelling: String, key: String) {
        let spelling = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spelling.isEmpty else { throw CoreError.emptyWord }
        // Deliberately limited B1 spelling syntax. CSV and special forms belong to B2.
        guard spelling.range(of: "^[A-Za-z]+(?:['-][A-Za-z]+)*$", options: .regularExpression) != nil else {
            throw CoreError.unsupportedSpelling
        }
        return (spelling, comparisonKey(spelling))
    }
    /// Current library identity; legacy validate remains the v1 snapshot contract.
    public static func validateLearningUnit(_ input: String) throws -> (spelling: String, key: String) {
        let spelling = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spelling.isEmpty else { throw CoreError.emptyWord }
        guard let match = spelling.range(of: "[A-Za-z]+(?:['-][A-Za-z]+)*(?: +[A-Za-z]+(?:['-][A-Za-z]+)*)*", options: .regularExpression),
              match == spelling.startIndex..<spelling.endIndex else {
            throw CoreError.unsupportedSpelling
        }
        return (spelling, identityKey(spelling))
    }

    public static func identityKey(_ text: String) -> String {
        asciiSpaceAndCaseKey(text)
    }

    /// Query text is unrestricted; an empty key means no filtering.
    public static func searchKey(_ text: String) -> String {
        asciiSpaceAndCaseKey(text)
    }

    public static func matchesSearch(_ text: String, query: String) -> Bool {
        let queryKey = searchKey(query)
        return queryKey.isEmpty || searchKey(text).contains(queryKey)
    }

    /// Fixed primitive: Foundation edge trim, U+0020 runs, ASCII A–Z only.
    static func asciiSpaceAndCaseKey(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var previousSpace = false
        for scalar in text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
            if scalar.value == 32 {
                if !previousSpace { result.append(scalar) }
                previousSpace = true
            } else {
                result.append((65...90).contains(scalar.value) ? UnicodeScalar(scalar.value + 32)! : scalar)
                previousSpace = false
            }
        }
        return String(result)
    }
}
