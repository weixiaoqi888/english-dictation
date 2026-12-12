import SwiftUI

/// Uses the app's single outer scroll container for browsing and import previews.
@MainActor public struct LibraryView: View {
    @StateObject private var model: LibraryModel
    private let importer: CSVImportModel?
    private let exporter: CSVExportModel?
    private let backup: LibraryBackupModel?
    private let leave: () -> Void
    public init(service: StartupService, importer: CSVImportModel? = nil, exporter: CSVExportModel? = nil, backup: LibraryBackupModel? = nil, leave: @escaping () -> Void) {
        _model = StateObject(wrappedValue: LibraryModel(service: service))
        let importer = importer ?? CSVImportModel(service: service)
        self.importer = importer; self.exporter = exporter ?? CSVExportModel(service: service, importer: importer)
        self.backup = backup ?? LibraryBackupModel(service: service); self.leave = leave
    }
    init(model: LibraryModel, leave: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model); importer = nil; exporter = nil; backup = nil; self.leave = leave
    }
    public var body: some View {
        Group {
            if let importer, let exporter, let backup {
                LibraryImportContent(model: model, importer: importer, exporter: exporter, backup: backup, leave: leave)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("词库管理").font(.title)
                    Button("返回首页") { model.leave(); leave() }
                    LibraryBrowserContent(model: model)
                }
            }
        }
        .task { await model.enter() }
        .onDisappear { model.leave(); importer?.leave(); exporter?.leave(); backup?.leave() }
    }
}

@MainActor private struct LibraryImportContent: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var importer: CSVImportModel
    @ObservedObject var exporter: CSVExportModel
    @ObservedObject var backup: LibraryBackupModel
    let leave: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("词库管理").font(.title)
            Button("返回首页") { backup.leave(); importer.leave(); exporter.leave(); model.leave(); leave() }
                .disabled(importer.navigationLocked || exporter.navigationLocked || backup.busy).accessibilityIdentifier("libraryBack")
            if backup.isPresented {
                LibraryBackupView(model: backup)
            } else if exporter.isPresented {
                CSVExportView(model: exporter)
            } else if importer.isPresented {
                CSVImportView(model: importer) {
                    model.invalidateLibraryContext()
                    Task { await model.reload() }
                }
            } else {
                Button("导入CSV") { importer.open() }.accessibilityIdentifier("openCSVImport")
                Button("导出CSV") { exporter.begin() }.accessibilityIdentifier("openCSVExport")
                Button("完整备份与恢复") { backup.open() }.accessibilityIdentifier("openFullBackup")
                LibraryBrowserContent(model: model)
            }
        }
        .onChange(of: backup.isPresented) { _, shown in
            if !shown { Task { await model.reload() } }
        }
    }
}

@MainActor private struct LibraryBrowserContent: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let snapshot = model.snapshot {
                VStack(alignment: .leading, spacing: 6) {
                    Text("全部学习单元：\(snapshot.statistics.total)").font(.headline)
                    Text("A组：\(snapshot.statistics.a) · 未抽取（尚未有效作答）")
                    Text("B组：\(snapshot.statistics.b) · 待巩固")
                    Text("C组：\(snapshot.statistics.c) · 已答对")
                }
                TextField("搜索单词、短语或固定表达", text: $model.query)
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("librarySearch")
                if model.state != .loading { Text("当前匹配：\(model.rows.count) 个学习单元") }
                Text("按字母顺序排列；B组进度为当前连续正确次数。")
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
            }
            switch model.state {
            case .loading: ProgressView(model.isLoading ? "正在读取词库…" : "正在整理列表…")
            case .failed:
                Text("暂时无法读取词库，请重试或返回首页。学习记录未被修改。")
                    .foregroundStyle(.red).accessibilityIdentifier("libraryFailure")
                Button("重试") { Task { await model.reload() } }.disabled(model.isLoading)
            case .empty: Text("词库中还没有学习单元。")
            case .noSearchResults: Text("没有匹配的学习单元，请尝试其他搜索内容。")
            case .loaded:
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(model.rows, id: \.id) { word in
                        HStack(alignment: .top, spacing: 12) {
                            Text(word.spelling)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(word.state.group.rawValue + "组").frame(width: 40)
                            Text(word.state.group == .b ? "\(word.state.streak)/2" : "—").frame(width: 50)
                        }.accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}
