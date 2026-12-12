import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Darwin

/// Native panel chooses a location only; it never writes or authorizes replacement.
@MainActor final class CSVSavePanel: NSObject, NSOpenSavePanelDelegate {
    private var panel: NSSavePanel?
    func choose(filename: String, completion: @escaping @MainActor (URL?) -> Void) {
        guard panel == nil else { return }
        let panel = NSSavePanel(); self.panel = panel
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.allowsOtherFileTypes = false; panel.canCreateDirectories = false
        panel.nameFieldStringValue = filename
        panel.title = "导出全部学习单元"
        panel.message = "不能覆盖已有文件。请选择新的CSV文件名；本操作不是完整学习数据备份。"
        panel.delegate = self
        panel.begin { [self] response in
            let url = response == .OK ? panel.url : nil
            self.panel = nil; completion(url)
        }
    }
    func panel(_ sender: Any, validate url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            throw NSError(domain: "CSVExport", code: 1, userInfo: [NSLocalizedDescriptionKey: "目标已存在，不能覆盖。请更换文件名或位置。"])
        }
        guard errno == ENOENT else {
            throw NSError(domain: "CSVExport", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法确认保存位置，请选择可访问的位置。"])
        }
    }
}

@MainActor struct CSVExportView: View {
    @ObservedObject var model: CSVExportModel
    @State private var chooser = CSVSavePanel()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导出CSV").font(.title2)
            Text("导出全部学习单元，仅包含原始英文拼写，不包含学习历史、分组及中文释义。完整学习数据请使用完整备份功能。")
            Text("如需保存学习历史，请返回词库选择“完整备份与恢复”。")
                .font(.caption).foregroundStyle(.secondary)
            if let prepared = model.preparation {
                Text("导出全部 \(prepared.csv.recordCount) 条学习单元，不受当前搜索影响。")
                Text("快照读取完成：\(prepared.capturedAt.formatted(date: .numeric, time: .standard))")
                    .font(.caption)
                if !prepared.csv.isWithinImportLimits {
                    Text("此CSV包含超出当前导入限制或再次导入会清理首尾空白的记录，不能保证直接完整重新导入。导出内容仍完整保留，未拆分或截断。")
                        .foregroundStyle(.orange)
                    Text("兼容性诊断：\(prepared.csv.importLimits.count) 项。")
                }
            }
            switch model.state {
            case .idle: EmptyView()
            case .preparing: ProgressView("正在读取完整词库并编码…")
            case .selectingDestination:
                Button("选择保存位置") {
                    let id = model.selectionID
                    chooser.choose(filename: CSVExportModel.suggestedFilename()) { model.receiveSelection($0, id: id) }
                }
            case .publishing: ProgressView("正在校验并安全发布，请勿重复操作…")
            case .succeeded:
                if let file = model.result, let preparation = model.preparation {
                    Text("已导出 \(preparation.csv.recordCount) 条，\(file.bytes) 字节。")
                    Text(file.url.lastPathComponent).font(.headline)
                    Text(file.url.deletingLastPathComponent().path).textSelection(.enabled)
                    Text("这是纯词库CSV，不是完整学习数据备份。")
                }
            case .failed, .outcomeUnknown:
                Text(model.message).foregroundStyle(.red)
                if let path = model.destination { Text("所选位置：\(path.path)").textSelection(.enabled) }
                if let path = model.temporary {
                    Text("本次未完成文件位置（可能已发布或被外部移动，请核对）：\(path.path)")
                        .textSelection(.enabled)
                }
                if model.canChooseAgain { Button("重新选择文件名或位置") { model.chooseAgain() } }
            }
            Button(model.state == .outcomeUnknown ? "我会检查目标位置，返回词库" : "返回词库") { model.dismiss() }
                .disabled(model.navigationLocked)
        }
    }
}
