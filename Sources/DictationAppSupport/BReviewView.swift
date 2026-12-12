import SwiftUI

@MainActor public struct BReviewView: View {
    @StateObject private var model: BReviewModel
    private let leave: () -> Void
    public init(service: StartupService, leave: @escaping () -> Void) {
        _model = StateObject(wrappedValue: BReviewModel(service: service)); self.leave = leave
    }
    init(model: BReviewModel, leave: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model); self.leave = leave
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("B组词汇").font(.title)
            Button("返回首页") { model.leave(); leave() }.accessibilityIdentifier("reviewBack")
            if let snapshot = model.snapshot {
                Text("B组共 \(snapshot.statistics.b) 词；当前匹配 \(model.rows.count) 词")
                TextField("搜索单词", text: $model.query).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("reviewSearch")
                Picker("排序", selection: $model.sort) {
                    Text("累计答错次数").tag(BReviewSort.mistakes)
                    Text("字母顺序").tag(BReviewSort.alphabet)
                }.pickerStyle(.segmented)
            }
            switch model.state {
            case .loading: ProgressView("正在读取B组词汇…")
            case .failed:
                Text("无法读取B组词汇。请稍后重试；学习记录未被修改。").foregroundStyle(.red)
                Button("重试") { Task { await model.reload() } }.disabled(model.isLoading)
            case .empty: Text("当前没有待巩固的错词")
            case .noSearchResults: Text("没有匹配的单词")
            case .loaded:
                HStack { Text("单词").frame(maxWidth: .infinity, alignment: .leading); Text("累计错误").frame(width: 90); Text("巩固进度").frame(width: 90) }
                    .font(.headline)
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(model.rows, id: \.wordID) { row in
                        HStack {
                            Text(row.spelling).frame(maxWidth: .infinity, alignment: .leading)
                            Text("\(row.wrongCount)").frame(width: 90)
                            Text("\(row.streak)/2").frame(width: 90)
                        }.accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .task { await model.enter() }
        .onDisappear { model.leave() }
    }
}
