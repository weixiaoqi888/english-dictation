import SwiftUI
import DictationDomain

/// Display-only, with the original unrounded ratio retained for the progress bar.
struct SessionSummaryPresentation: Equatable {
    let summary: SessionResultSummary
    var fraction: String { "\(summary.correct)/\(summary.total)" }
    var percentage: String { String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), summary.ratio * 100) }
}

public struct SessionResultSummaryView: View {
    private let result: Result<SessionResultSummary, Error>
    public init(snapshot: SessionSnapshot) { result = Result { try SessionResultSummary.make(from: snapshot) } }
    public var body: some View {
        switch result {
        case .success(let summary):
            let display = SessionSummaryPresentation(summary: summary)
            VStack(alignment: .leading, spacing: 10) {
                Text("本轮听写已完成").font(.title2)
                Text(display.fraction).font(.largeTitle).accessibilityLabel("正确 \(summary.correct) 题，共 \(summary.total) 题")
                Text("正确题目：\(summary.correct)；错误题目：\(summary.incorrect)")
                Text("正确率：\(display.percentage)")
                ProgressView(value: summary.ratio, total: 1)
                    .accessibilityLabel("正确率").accessibilityValue(display.percentage)
            }
        case .failure:
            Text("本轮成绩暂不可用，记录未被修改。请返回首页。").foregroundStyle(.red)
        }
    }
}
