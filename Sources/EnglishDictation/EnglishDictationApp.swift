import SwiftUI
import DictationAppSupport

@MainActor
final class StartupModel: ObservableObject {
    @Published var state: StartupState?
    @Published var busy = false
    let speech = SpeechController.shared
    let service: StartupService?
    let importer: CSVImportModel?
    let exporter: CSVExportModel?
    let backup: LibraryBackupModel?
    let location: String
    init() {
        do {
            let url = try StartupService.resolvedURL(arguments: CommandLine.arguments)
            location = url.path
            let opened = StartupService(databaseURL: url)
            service = opened
            let importer = CSVImportModel(service: opened)
            self.importer = importer
            exporter = CSVExportModel(service: opened, importer: importer)
            backup = LibraryBackupModel(service: opened)
        } catch {
            location = "未打开数据库"
            service = nil
            importer = nil
            exporter = nil
            backup = nil
            state = .blocked(String(describing: error))
        }
    }
    func load(create: Bool = false) async {
        guard !busy, let service else { return }
        busy = true
        defer { busy = false }
        state = create ? await service.createConfirmedLibrary() : await service.inspect()
    }
}

@main
struct EnglishDictationApp: App {
    @StateObject private var model = StartupModel()
    @StateObject private var navigation = LearningNavigation()
    var body: some Scene {
        Window("English Dictation", id: "main") {
            PracticePageScroll {
                Text("English Dictation").font(.largeTitle)
                Text("英语听写 · 本地语音").foregroundStyle(.secondary)
                if navigation.page == .practice, let service = model.service {
                    PracticeView(service: service, speech: model.speech) {
                        navigation.home()
                        Task { await model.load() }
                    }
                } else if navigation.page == .review, let service = model.service {
                    BReviewView(service: service) {
                        navigation.home()
                        Task { await model.load() }
                    }
                } else if navigation.page == .statistics, let service = model.service {
                    LearningStatisticsView(service: service) { navigation.home() }
                } else if navigation.page == .library, let service = model.service {
                    LibraryView(service: service, importer: model.importer, exporter: model.exporter, backup: model.backup) {
                        navigation.home()
                        Task { await model.load() }
                    }
                } else {
                switch model.state {
                case .none:
                    ProgressView("正在检查本地学习库…")
                case .welcome:
                    Text("尚未创建学习库") .font(.title2)
                    Text("如果这是首次使用，可以创建空学习库。如果你曾使用过本应用，请先确认原数据位置，不要创建新库。")
                    Button("确认首次使用，创建空学习库") { Task { await model.load(create: true) } }
                        .accessibilityIdentifier("createLibrary")
                case let .ready(statistics, hasSession):
                    Text("学习库已就绪").font(.title2)
                    HomeStatisticsView(statistics: statistics) { navigation.openReview() }
                    Button("学习统计") { navigation.openStatistics() }.accessibilityIdentifier("openLearningStatistics")
                    Button("词库管理") { navigation.openLibrary() }
                        .accessibilityIdentifier("openLibrary")
                    Text(hasSession ? "检测到未完成会话，可以继续。" : "没有未完成会话。")
                    Button(hasSession ? "继续练习" : "开始练习") { navigation.openPractice() }
                        .disabled(statistics.total == 0)
                    Text("可在“词库管理”中导入CSV学习单元。")
                case let .blocked(reason):
                    Text("无法安全打开学习库").font(.title2)
                    Text("请保留数据库、恢复日志和保护副本。不要删除文件或重新创建空库。")
                    Text(reason).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    Button("重新检查") { Task { await model.load() } }
                }
                }
                Divider()
                Text("数据位置").font(.headline)
                Text(model.location).font(.caption).textSelection(.enabled)
                Text("本阶段不联网。关闭应用不会清理学习库或故障现场。") .foregroundStyle(.secondary)
            }
            .disabled(model.busy)
            .task { await model.load() }
        }
    }
}
