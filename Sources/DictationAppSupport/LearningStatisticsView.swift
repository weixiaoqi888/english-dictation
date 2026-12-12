import SwiftUI
import DictationPersistence

@MainActor public struct LearningStatisticsView: View {
    @StateObject private var model: LearningStatisticsModel
    private let leave: () -> Void
    public init(service: StartupService, leave: @escaping () -> Void) {
        _model = StateObject(wrappedValue: LearningStatisticsModel(service: service)); self.leave = leave
    }
    init(model: LearningStatisticsModel, leave: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model); self.leave = leave
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("学习统计").font(.title)
            Button("返回首页") { model.leave(); leave() }
            Picker("统计范围", selection: $model.range) {
                Text("7天").tag(LearningStatisticsRange.week)
                Text("30天").tag(LearningStatisticsRange.month)
                Text("90天").tag(LearningStatisticsRange.quarter)
                Text("全部").tag(LearningStatisticsRange.all)
            }.pickerStyle(.segmented).accessibilityIdentifier("learningStatisticsRange")
            Text("按本机日历日统计，含今天，截至本次读取时刻。已提交答案计入统计，含未完成练习；重复听写同一词按实际答题次数计算。")
                .font(.caption).foregroundStyle(.secondary)
            switch model.state {
            case .loading: ProgressView("正在读取学习记录…")
            case .failed:
                Text("暂时无法读取学习统计，学习记录未被修改。请重试。").foregroundStyle(.red)
                Button("重试") { model.reload() }
            case .loaded:
                if let s = model.snapshot {
                    Text("答题次数：\(s.answers)")
                    Text("正确：\(s.correct)  ·  错误：\(s.incorrect)")
                    if let accuracy = s.accuracy {
                        Text("正确率：\((accuracy * 100).formatted(.number.precision(.fractionLength(1))))%")
                    } else { Text("正确率：—（暂无答题记录）") }
                    Text("完成轮次：\(s.completedSessions)")
                    Text("完成轮次按完成时间统计，答题按提交时间统计。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let start = s.start { Text("起始日期：\(start.formatted(date: .numeric, time: .omitted))").font(.caption) }
                    Text("更新至：\(s.through.formatted()) · \(s.timeZoneIdentifier)").font(.caption)
                    Button("刷新") { model.reload() }
                }
            }
        }
        .task { model.enter() }
        .onDisappear { model.leave() }
    }
}
