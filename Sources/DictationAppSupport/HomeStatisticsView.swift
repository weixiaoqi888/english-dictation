import SwiftUI
import DictationDomain

public struct HomeStatisticsView: View {
    private let statistics: LibraryStatistics
    private let review: () -> Void
    public init(statistics: LibraryStatistics, review: @escaping () -> Void) { self.statistics = statistics; self.review = review }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("词库总数：\(statistics.total)")
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading) { Text("A组：\(statistics.a)"); Text("未抽取（尚未有效作答）").font(.caption) }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading) {
                    Text("B组：\(statistics.b)"); Text("待巩固").font(.caption)
                    Button("查看B组词汇", action: review).accessibilityIdentifier("openBReview")
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading) { Text("C组：\(statistics.c)"); Text("已答对").font(.caption) }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
