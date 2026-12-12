import Foundation
import Combine
import DictationPersistence

struct RestoreSelection: Sendable {
    let url: URL
    let manifest: BackupManifest
    let current: LibraryIdentity
}

@MainActor public final class LibraryBackupModel: ObservableObject {
    enum Selection { case backupFolder, restorePackage }
    @Published private(set) var isPresented = false
    @Published private(set) var busy = false
    @Published private(set) var preview: RestoreSelection?
    @Published private(set) var message = ""
    @Published private(set) var savedBackup: URL?
    @Published private(set) var protectionBackup: URL?
    private let service: StartupService
    private var selectionID: UUID?
    private var operation: Task<Void, Never>?
    public init(service: StartupService) { self.service = service }

    func open() { guard !busy else { return }; isPresented = true }
    func dismiss() {
        guard !busy else { return }
        preview = nil; selectionID = nil; isPresented = false
    }
    func leave() { if !busy { dismiss() } }
    func beginSelection() -> UUID? {
        guard isPresented, !busy else { return nil }
        preview = nil; message = ""; savedBackup = nil; protectionBackup = nil
        busy = true; let id = UUID(); selectionID = id; return id
    }
    func receiveSelection(_ url: URL?, kind: Selection, id: UUID) {
        guard isPresented, busy, selectionID == id else { return }
        selectionID = nil
        guard let url else { busy = false; return }
        operation = Task { [self] in
            defer { busy = false; operation = nil }
            do {
                switch kind {
                case .backupFolder:
                    savedBackup = try await service.createFullBackup(in: url)
                    message = "完整备份已创建并验证。请保留整个.edbackup文件夹，不要只复制其中的数据库文件。"
                case .restorePackage:
                    preview = try await service.prepareFullRestore(from: url)
                }
            } catch { message = Self.describe(error) }
        }
    }
    func cancelRestore() { guard !busy else { return }; preview = nil; message = "已取消恢复，学习数据未被替换。" }
    func confirmRestore() {
        guard isPresented, !busy, let selected = preview else { return }
        busy = true; preview = nil; message = "正在恢复，请等待完成后再退出App。"
        operation = Task { [self] in
            defer { busy = false; operation = nil }
            do {
                let result = try await service.restoreFullBackup(selected)
                protectionBackup = result.protectionBackup
                switch await service.inspect() {
                case .ready:
                    message = "恢复完成，已重新打开恢复后的学习库。返回首页可继续备份中的练习；未提交草稿不在备份中。"
                default:
                    message = "数据恢复操作已完成，但当前无法重新读取学习库。请保留备份和恢复目录，返回首页查看状态；不要重复恢复。"
                }
            } catch {
                // Coordinator may have committed before reporting a late failure. Never claim rollback without evidence.
                message = Self.describe(error) + " 未确认恢复成功；不会自动重试。请保留所选备份及原库目录中的恢复记录。"
                _ = await service.inspect()
            }
        }
    }
    private static func describe(_ error: Error) -> String {
        if let e = error as? RestoreError {
            switch e {
            case .activeSession: return "当前有未完成练习，请先完成该轮再恢复。仍可随时创建完整备份。"
            case .busy: return "学习库正在被使用，请待当前操作结束后再试。"
            default: return "学习库当前无法安全恢复，请保留原库、备份和恢复记录，不要删除或重置。"
            }
        }
        if error is BackupError { return "备份校验或文件操作未完成。请选择完整有效的.edbackup文件夹及可写保存目录；已有备份不会被覆盖。" }
        return "操作未完成，可能是备份或当前学习库已变化。请返回首页确认状态，重新选择；不要重复提交恢复。"
    }
}
