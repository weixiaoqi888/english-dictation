import SwiftUI
import UniformTypeIdentifiers

@MainActor struct CSVImportView: View {
    @ObservedObject var model: CSVImportModel
    let finish: () -> Void
    @State private var choosing = false
    @State private var pickerID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导入CSV").font(.title2)
            Text("本软件不提供自动拼写检查，请在导入前完成外部检查或人工审查。")
            Text("只接受UTF-8 CSV（可带BOM），必须包含word表头，文件不超过10 MiB。不会覆盖已有词条或释义。")
                .foregroundStyle(.secondary)
            Button("返回词库") { model.dismiss(); finish() }.disabled(model.navigationLocked)
            if !model.navigationLocked && model.state != .succeeded {
                Button("选择CSV文件") { pickerID = model.beginSelecting(); choosing = pickerID != nil }
            }
            switch model.state {
            case .idle: Text("请选择要导入的CSV文件。")
            case .selecting: Text("等待选择文件；取消不会导入任何内容。")
            case .reading: ProgressView("正在读取所选文件…")
            case .preparing: ProgressView("正在验证并检查全库重复…")
            case .preview:
                if let preview = model.preview {
                    Text("数据记录：\(preview.rows.count)（不含表头）").font(.headline)
                    Text("可选择新词记录：\(preview.selectable)；词库已有：\(preview.existing)；文件内部重复：\(preview.fileDuplicates)")
                    Text("无效：\(preview.bound.counts.invalid)；空白：\(preview.bound.counts.ignored)")
                    Text("含内容或来源冲突的记录：\(preview.conflicts)（上述分类的重叠标记，不另加到总数）")
                    Text("当前选中：\(model.selected.count)；尚需人工确认：\(model.pendingConfirmationCount)")
                    Text("冲突记录请阅读原文及可选字段后择一；选择另一候选会替换同组原选择。")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("仅选择全部无冲突新词") { Task { await model.choose(allUncontested: true) } }
                        Button("清空选择") { Task { await model.choose() } }
                    }.disabled(model.isEditing)
                    Button("我已完成外部检查或人工审查，确认当前选中的\(model.selected.count)条") {
                        Task { await model.acknowledgeSelection() }
                    }.disabled(model.selected.isEmpty || model.isEditing || model.request != nil)
                    if model.request != nil { Text("当前选择已人工确认；更改选择后需要重新确认。") }
                    Button("确认导入\(model.selected.count)条学习单元") { model.submit() }
                        .disabled(!model.canSubmit).accessibilityIdentifier("confirmCSVImport")
                    if model.isEditing { ProgressView("正在更新选择…") }
                    if !model.message.isEmpty { Text(model.message).foregroundStyle(.red) }
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(preview.rows) { row in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .top) {
                                    Toggle("选择记录\(row.id)", isOn: Binding(
                                        get: { model.selected.contains(row.id) },
                                        set: { _ in Task { await model.choose(record: row.id) } }))
                                        .toggleStyle(.checkbox).disabled(!row.selectable || model.isEditing)
                                    Text("记录\(row.id) · 起始行\(row.line) · \(row.category)")
                                }
                                Text(row.spelling).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                if let meaning = row.meaning { Text("中文释义：\(meaning)").fixedSize(horizontal: false, vertical: true) }
                                if let source = row.source { Text("来源：\(source)").foregroundStyle(.secondary) }
                                if !row.fields.isEmpty {
                                    DisclosureGroup("查看可选字段及来源原文") {
                                        Text(row.fields).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                    }
                                }
                                if !row.details.isEmpty { Text(row.details).font(.caption).foregroundStyle(.secondary) }
                                Divider()
                            }
                        }
                    }
                }
            case .confirming: ProgressView("正在提交或核对回执，请勿重复操作…")
            case .outcomeUnknown:
                Text(model.message)
                Button("核对原请求回执") { model.resolveOutcome() }
                Button("使用原请求重试") { model.resolveOutcome(retrySameRequest: true) }
            case .succeeded:
                if let result = model.result {
                    Text("成功导入：\(result.insertedCount)条").font(.headline)
                    if let count = model.notImportedCount {
                        Text("本文件未导入：\(count)条记录（含重复、无效、空白及未选中记录）。")
                    }
                    Text("实际新增数来自事务回执；未导入数为本次文件记录数减实际新增数，不代表逐行失败原因。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.isRefreshing { ProgressView("导入成功，正在刷新词库…") }
                else if model.refreshFailed {
                    Text(model.message).foregroundStyle(.red)
                    Button("仅重新读取词库") { Task { await model.refreshLibrary() } }
                } else if let snapshot = model.refreshedSnapshot {
                    Text("最新词库：\(snapshot.statistics.total)条；A：\(snapshot.statistics.a)，B：\(snapshot.statistics.b)，C：\(snapshot.statistics.c)")
                }
            case .failed:
                Text(model.message).foregroundStyle(.red)
                if model.canReprepare { Button("重新生成预览（需重新确认）") { model.reprepare() } }
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.commaSeparatedText], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): model.receiveSelection(urls, selectionID: pickerID)
            case .failure(let error): model.receiveSelectionFailure(error, selectionID: pickerID)
            }
        } onCancellation: { model.receiveSelectionCancellation(selectionID: pickerID) }
    }
}
