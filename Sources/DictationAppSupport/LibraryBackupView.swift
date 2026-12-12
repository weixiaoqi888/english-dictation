import SwiftUI
import AppKit

@MainActor struct LibraryBackupView: View {
    @ObservedObject var model: LibraryBackupModel
    @State private var panel: NSOpenPanel?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("完整学习数据备份与恢复").font(.title2)
            Text("完整备份包含词库、释义与例句、答题记录、A/B/C分组、错词进度和已保存的未完成练习。CSV仅导出英文拼写，不能恢复学习进度。")
            Text("备份可以保留未完成练习；恢复会整体替换当前学习数据，不合并。当前有未完成练习时，请先完成该轮。")
            Button("创建完整备份…") { choose(.backupFolder) }
                .disabled(model.busy).accessibilityIdentifier("createFullBackup")
            Button("选择完整备份以恢复…") { choose(.restorePackage) }
                .disabled(model.busy).accessibilityIdentifier("selectFullRestore")
            if model.busy { ProgressView("正在处理，请勿关闭App…") }
            if let selected = model.preview {
                Divider()
                Text("备份验证通过，请确认恢复").font(.headline)
                Text(selected.url.path).textSelection(.enabled)
                Text("备份时间：\(Date(timeIntervalSince1970: Double(selected.manifest.createdAt) / 1000).formatted())")
                Text("学习单元：\(selected.manifest.statistics.total)；答题记录：\(selected.manifest.statistics.answers)")
                Text("A：\(selected.manifest.statistics.a)  B：\(selected.manifest.statistics.b)  C：\(selected.manifest.statistics.c)")
                Text(selected.manifest.statistics.activeSessionID == nil ? "备份没有未完成练习。" : "备份包含未完成练习，恢复后可继续。")
                Text("将用此备份整体替换当前学习库，备份之后的学习变化不会合并。恢复前会自动保存并校验当前库的保护备份。未提交输入不会保存。")
                Button("确认替换当前学习数据") { model.confirmRestore() }
                    .disabled(model.busy).accessibilityIdentifier("confirmFullRestore")
                Button("取消恢复") { model.cancelRestore() }.disabled(model.busy)
            }
            if !model.message.isEmpty { Text(model.message).textSelection(.enabled) }
            if let saved = model.savedBackup { Text("完整备份：\(saved.path)").textSelection(.enabled) }
            if let protection = model.protectionBackup { Text("恢复前的原库保护备份：\(protection.path)").textSelection(.enabled) }
            Button("返回词库") { model.dismiss() }.disabled(model.busy)
        }
    }
    private func choose(_ kind: LibraryBackupModel.Selection) {
        guard panel == nil, let id = model.beginSelection() else { return }
        let chooser = NSOpenPanel(); panel = chooser
        chooser.canChooseFiles = false; chooser.canChooseDirectories = true
        chooser.allowsMultipleSelection = false; chooser.canCreateDirectories = false
        chooser.treatsFilePackagesAsDirectories = true
        switch kind {
        case .backupFolder:
            chooser.title = "选择完整备份的保存目录"
            chooser.message = "将创建新的.edbackup文件夹，不覆盖已有文件。"
        case .restorePackage:
            chooser.title = "选择完整的.edbackup文件夹"
            chooser.message = "先验证再确认；不要选择单独的learning.sqlite文件。"
        }
        chooser.begin { response in
            panel = nil
            model.receiveSelection(response == .OK ? chooser.url : nil, kind: kind, id: id)
        }
    }
}
