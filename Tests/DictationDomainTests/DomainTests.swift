import XCTest
@testable import DictationDomain

struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
}
final class DomainTests: XCTestCase {
    func testIdentityAndAnswerNormalization() throws {
        let value = try WordIdentity.validate(" \tApPlE\n")
        XCTAssertEqual(value.spelling, "ApPlE"); XCTAssertEqual(value.key, "apple")
        XCTAssertTrue(try AnswerEvaluator.isCorrect(" \tAPPLE\n", expectedKey: "apple"))
        XCTAssertFalse(try AnswerEvaluator.isCorrect("ap ple", expectedKey: "apple"))
        XCTAssertFalse(try AnswerEvaluator.isCorrect("aple", expectedKey: "apple"))
        XCTAssertFalse(try AnswerEvaluator.isCorrect("apples", expectedKey: "apple"))
        for raw in ["", " ", "\t\n", "　"] { XCTAssertThrowsError(try AnswerEvaluator.isCorrect(raw, expectedKey: "apple")) }
        XCTAssertEqual(try WordIdentity.validate("Don't").key, "don't")
        XCTAssertEqual(try WordIdentity.validate("well-known").key, "well-known")
        for raw in ["", "two words", "123", "éclair", "don’t", "-apple", "apple-"] { XCTAssertThrowsError(try WordIdentity.validate(raw)) }
        XCTAssertFalse(try AnswerEvaluator.isCorrect("123", expectedKey: "apple"))
    }
    func testCompleteTransitionTable() throws {
        let cases: [(WordGroup,Int,Bool,WordGroup,Int)] = [
            (.a,0,true,.c,0), (.a,0,false,.b,0), (.b,0,true,.b,1), (.b,1,true,.c,0),
            (.b,0,false,.b,0), (.b,1,false,.b,0), (.c,0,true,.c,0), (.c,0,false,.b,0)
        ]
        for (group, streak, correct, next, count) in cases {
            XCTAssertEqual(try GroupStateMachine.transition(LearningState(group: group, streak: streak), correct: correct),
                           try LearningState(group: next, streak: count))
        }
        XCTAssertThrowsError(try LearningState(group: .a, streak: 1))
        XCTAssertThrowsError(try LearningState(group: .c, streak: 2))
        XCTAssertThrowsError(try LearningState(group: .b, streak: -1))
        XCTAssertThrowsError(try LearningState(group: .b, streak: 2))
    }
    func words(a: Int, b: Int, c: Int) throws -> [WordRecord] {
        try [(WordGroup.a,a),(.b,b),(.c,c)].flatMap { group,count in
            try (0..<count).map { n in
                let id = "TEST_ONLY_\(group.rawValue)_\(n)"
                return try WordRecord(id: id, spelling: id, key: id.lowercased(), state: LearningState(group: group))
            }
        }
    }
    func testQuotaBoundaryMatrix() throws {
        var combinations = 0
        for b in [0,1,8,9,10] {
            for c in [0,1,3,4,5] {
                for a in [0,1,16,17,18,20,21,26,30,40] {
                    let pool = try words(a:a,b:b,c:c)
                    var rng = SeededRandom(state: UInt64(combinations))
                    let selected = try SessionSampler.sample(pool, using: &rng)
                    let nb = min(b,9), nc = min(c,4), na = min(a,30-nb-nc)
                    let extraC = min(c-nc,30-nb-nc-na)
                    XCTAssertEqual(selected.count, min(30,a+c+min(b,9)))
                    XCTAssertEqual(selected.filter { $0.state.group == .b }.count, nb)
                    XCTAssertEqual(selected.filter { $0.state.group == .a }.count, na)
                    XCTAssertEqual(selected.filter { $0.state.group == .c }.count, nc+extraC)
                    XCTAssertEqual(Set(selected.map(\.id)).count, selected.count)
                    XCTAssertTrue(Set(selected.map(\.id)).isSubset(of:Set(pool.map(\.id))))
                    combinations += 1
                }
            }
        }
        XCTAssertEqual(combinations,250)
        print("QUOTA_MATRIX_PASS cases=250")
    }
    func testLargeBDoesNotFillAndCDoesFill() throws {
        var rng = SeededRandom(state: 22)
        XCTAssertEqual(try SessionSampler.sample(words(a:0,b:100,c:0),using:&rng).count,9)
        XCTAssertEqual(try SessionSampler.sample(words(a:20,b:100,c:0),using:&rng).count,29)
        let selected = try SessionSampler.sample(words(a:1,b:9,c:30),using:&rng)
        XCTAssertEqual(selected.count,30)
        XCTAssertEqual(selected.filter { $0.state.group == .c }.count,20)
    }
    func testSeededOrderAndFinalShuffle() throws {
        let pool = try words(a:30,b:10,c:5)
        var first = SeededRandom(state:42), second = SeededRandom(state:42)
        let a = try SessionSampler.sample(pool,using:&first)
        XCTAssertEqual(a,try SessionSampler.sample(pool.reversed(),using:&second))
        // A fixed seeded oracle, not an assertion that two random draws must differ.
        XCTAssertTrue(a.prefix(9).contains { $0.state.group != .b })
        XCTAssertTrue(a.suffix(17).contains { $0.state.group == .b })
    }
    func testDuplicatePoolRejected() throws {
        let word = try words(a:1,b:0,c:0)[0]
        var rng = SeededRandom(state:0)
        XCTAssertThrowsError(try SessionSampler.sample([word,word],using:&rng))
    }
}
