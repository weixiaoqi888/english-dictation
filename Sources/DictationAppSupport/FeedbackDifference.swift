import Foundation
import DictationDomain

/// Presentation only. Never calls isCorrect or changes the persisted verdict.
struct FeedbackDifference: Equatable, Sendable {
    struct Piece: Equatable, Sendable {
        let text: String
        let differs: Bool
    }
    let input: [Piece]
    let target: [Piece]
    let note: String
    let detailed: Bool

    static func make(from session: SessionSnapshot) -> Self? {
        guard session.phase == .feedback, let answer = session.feedback,
              answer.sessionID == session.id, answer.position == session.currentPosition,
              let question = session.currentQuestion else { return nil }
        guard AnswerEvaluator.supportedVersions.contains(session.answerVersion) else {
            return Self(input: [], target: [], note: "判题版本不受支持，无法显示字符差异。", detailed: false)
        }
        guard !answer.correct else { return nil }
        // Bounded scanning even for historical strings containing huge grapheme clusters.
        guard answer.rawInput.utf8.prefix(4097).count <= 4096,
              question.spelling.utf8.prefix(4097).count <= 4096 else { return tooLong }
        func key(_ value: String) -> String {
            session.answerVersion == 1 ? WordIdentity.comparisonKey(value) : AnswerEvaluator.comparisonKeyV2(value)
        }
        let a = Array(key(answer.rawInput).unicodeScalars.prefix(513))
        let b = Array(key(question.spelling).unicodeScalars.prefix(513))
        guard a.count <= 512, b.count <= 512 else { return tooLong }
        let width = b.count + 1
        var distance = [Int](repeating: 0, count: (a.count + 1) * width)
        for i in 0...a.count { distance[i * width] = i }
        for j in 0...b.count { distance[j] = j }
        if !a.isEmpty && !b.isEmpty {
            for i in 1...a.count { for j in 1...b.count {
                distance[i * width + j] = min(distance[(i - 1) * width + j] + 1,
                    distance[i * width + j - 1] + 1,
                    distance[(i - 1) * width + j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            } }
        }
        var left: [Piece] = [], right: [Piece] = []
        var i = a.count, j = b.count
        // Stable ties: equality, substitution, extra input, missing target. Not inferred intent.
        while i > 0 || j > 0 {
            if i > 0 && j > 0 && a[i - 1] == b[j - 1] {
                left.append(Piece(text: visible(a[i - 1]), differs: false))
                right.append(Piece(text: visible(b[j - 1]), differs: false)); i -= 1; j -= 1
            } else if i > 0 && j > 0 && distance[i * width + j] == distance[(i - 1) * width + j - 1] + 1 {
                left.append(Piece(text: visible(a[i - 1]), differs: true))
                right.append(Piece(text: visible(b[j - 1]), differs: true)); i -= 1; j -= 1
            } else if i > 0 && distance[i * width + j] == distance[(i - 1) * width + j] + 1 {
                left.append(Piece(text: visible(a[i - 1]), differs: true)); i -= 1
            } else {
                right.append(Piece(text: visible(b[j - 1]), differs: true)); j -= 1
            }
        }
        return Self(input: left.reversed(), target: right.reversed(),
            note: "以下为判题版本\(session.answerVersion)的对照文本，不是原文位置。下划线标出输入中多余或不同、目标中缺少或不同的字符；重复字符采用固定对齐，不代表唯一出错位置。·为空格，其他不可见字符以U+编码表示。", detailed: true)
    }

    private static let tooLong = Self(input: [], target: [],
        note: "文本较长，未逐字符标记。请对照上方完整原文；回答错误的已保存结果不变。", detailed: false)

    private static func visible(_ scalar: UnicodeScalar) -> String {
        if scalar.value == 32 { return "·" }
        if CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar) {
            return String(format: "⟦U+%04X⟧", scalar.value)
        }
        return String(scalar)
    }
}

actor FeedbackDifferenceProjector {
    func project(_ snapshot: SessionSnapshot) -> FeedbackDifference? { FeedbackDifference.make(from: snapshot) }
}
