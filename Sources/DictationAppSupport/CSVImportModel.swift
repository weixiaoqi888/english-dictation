import Foundation
import Combine
import DictationImport
import DictationPersistence

public enum CSVImportState: Equatable, Sendable {
    case idle, selecting, reading, preparing, preview, confirming, succeeded, failed, outcomeUnknown
}

struct CSVImportOperations: Sendable {
    let read: @Sendable (URL) async throws -> Data
    let prepare: @Sendable (Data) async throws -> ImportPreview
    let bind: @Sendable (ImportPreview) async throws -> DatabaseImportPreview
    let commit: @Sendable (DatabaseImportRequest) async throws -> ImportResult
    let receipt: @Sendable (DatabaseImportRequest) async throws -> ImportResult?
    let refresh: @Sendable () async throws -> LibrarySnapshot
}

/// Session-only ownership. The app retains this model across page/window changes.
@MainActor public final class CSVImportModel: ObservableObject {
    @Published public private(set) var state: CSVImportState = .idle
    @Published public private(set) var isPresented = false
    @Published private(set) var preview: ImportDisplayPreview?
    @Published private(set) var selected: Set<Int> = []
    @Published private(set) var request: DatabaseImportRequest?
    @Published private(set) var result: ImportResult?
    @Published private(set) var refreshedSnapshot: LibrarySnapshot?
    @Published private(set) var message = ""
    @Published private(set) var isEditing = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var pendingConfirmationCount = 0
    @Published private(set) var refreshFailed = false
    private let operations: CSVImportOperations
    private let projector = ImportPreviewProjector()
    private var generation = UUID()
    private var preparation: Task<Void, Never>?
    private var submission: Task<Void, Never>?
    private var observation: Task<Void, Never>?
    private var bytes: Data?

    public var navigationLocked: Bool { state == .confirming || state == .outcomeUnknown }
    var canSubmit: Bool { state == .preview && !isEditing && request != nil && !selected.isEmpty }
    var notImportedCount: Int? {
        guard let result, let preview else { return nil }
        return preview.rows.count - result.insertedCount
    }

    public convenience init(service: StartupService) {
        let reader = CSVFileReader(), worker = ImportPreviewProjector()
        self.init(operations: CSVImportOperations(
            read: { try await reader.read($0) }, prepare: { try await worker.prepare($0) },
            bind: { try await service.bindImportPreview($0) }, commit: { try await service.confirmImport($0) },
            receipt: { try await service.importReceipt(requestID: $0.requestID, confirmationSHA256: $0.confirmationSHA256) },
            refresh: { try await service.fetchLibrarySnapshot() }))
        observation = Task { [weak self] in
            let stream = await service.libraryInvalidations()
            for await _ in stream {
                guard !Task.isCancelled else { return }
                self?.contextInvalidated()
            }
        }
    }
    init(operations: CSVImportOperations) { self.operations = operations }
    deinit { observation?.cancel() }

    public func open() { isPresented = true }
    @discardableResult func beginSelecting() -> UUID? {
        guard !navigationLocked else { return nil }
        reset(); isPresented = true; state = .selecting
        return generation
    }
    func receiveSelection(_ urls: [URL], selectionID: UUID?) {
        guard selectionID == generation, state == .selecting else { return }
        if let url = urls.first { readSelectedFile(url) } else { selectionCancelled() }
    }
    func receiveSelectionFailure(_ error: Error, selectionID: UUID?) {
        guard selectionID == generation else { return }
        selectionFailed(error)
    }
    func receiveSelectionCancellation(selectionID: UUID?) {
        guard selectionID == generation else { return }
        selectionCancelled()
    }
    func selectionCancelled() {
        guard state == .selecting else { return }
        reset(); state = .idle
    }
    func selectionFailed(_ error: Error) {
        guard state == .selecting else { return }
        if (error as NSError).code == NSUserCancelledError { selectionCancelled(); return }
        state = .failed; message = "无法选择文件，请重试。"
    }
    func readSelectedFile(_ url: URL) {
        guard !navigationLocked else { return }
        reset(); isPresented = true; state = .reading
        let token = generation
        preparation = Task { [self] in
            do {
                let data = try await operations.read(url)
                guard generation == token, !Task.isCancelled else { return }
                bytes = data
                await prepare(data, token: token)
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                state = .failed; message = Self.failureMessage(error)
            }
        }
    }
    func reprepare() {
        guard !navigationLocked, let bytes else { return }
        reset(keepBytes: true); state = .preparing
        let token = generation
        preparation = Task { [self] in await prepare(bytes, token: token) }
    }
    var canReprepare: Bool { bytes != nil && state == .failed }
    private func prepare(_ data: Data, token: UUID) async {
        state = .preparing
        do {
            let file = try await operations.prepare(data)
            guard generation == token, !Task.isCancelled else { return }
            let bound = try await operations.bind(file)
            guard generation == token, !Task.isCancelled else { return }
            let display = await projector.project(bound)
            guard generation == token, !Task.isCancelled else { return }
            preview = display; state = .preview
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            state = .failed; message = Self.failureMessage(error)
        }
    }

    func choose(record: Int? = nil, allUncontested: Bool = false) async {
        guard state == .preview, !isEditing, let preview else { return }
        request = nil; isEditing = true
        let token = generation
        let choice = await projector.choose(preview, selected: selected, record: record, allUncontested: allUncontested)
        let pending = await projector.pendingCount(preview, selected: choice)
        guard token == generation, state == .preview else { return }
        selected = choice; pendingConfirmationCount = pending; isEditing = false
    }
    func acknowledgeSelection() async {
        guard state == .preview, !isEditing, !selected.isEmpty, let preview else { return }
        isEditing = true
        let token = generation
        do {
            let approved = try await projector.acknowledge(preview, selected: selected)
            guard token == generation, state == .preview else { return }
            request = approved; pendingConfirmationCount = 0; isEditing = false
        } catch {
            guard token == generation, state == .preview else { return }
            request = nil; isEditing = false; message = "选择无效，请检查重复或冲突记录后重新确认。"
        }
    }

    func submit() {
        guard canSubmit, let request else { return }
        state = .confirming; message = "正在提交，请勿重复操作。"
        // Not a view task: disappearance/cancellation of UI work does not cancel a transaction.
        submission = Task { [self] in await commit(request) }
    }
    private func commit(_ request: DatabaseImportRequest, recovering: Bool = false) async {
        do { await accept(try await operations.commit(request), for: request) }
        catch let error as DatabaseImportError where error == .stalePreview || error == .wrongDatabase {
            if recovering { unknown(); return }
            self.request = nil; selected = []; pendingConfirmationCount = 0
            state = .failed; message = "预览已失效或词库身份已变化。请重新生成预览、选择并人工确认；尚未执行此请求的导入。"
        } catch {
            await resolve(request, retry: false)
        }
    }
    func resolveOutcome(retrySameRequest: Bool = false) {
        guard state == .outcomeUnknown, let request else { return }
        state = .confirming
        submission = Task { [self] in await resolve(request, retry: retrySameRequest) }
    }
    private func resolve(_ request: DatabaseImportRequest, retry: Bool) async {
        do {
            if let receipt = try await operations.receipt(request) { await accept(receipt, for: request) }
            else if retry { await commit(request, recovering: true) }
            else { unknown() }
        } catch { unknown() }
    }
    private func unknown() {
        state = .outcomeUnknown
        message = "尚无法确认导入结果。原请求已保留，请先核对回执；重试将使用同一请求，不会创建第二次导入。关闭App后无法恢复本次精确回执，可重新预览原文件并通过去重检查。"
    }
    private func accept(_ receipt: ImportResult, for request: DatabaseImportRequest) async {
        guard receipt.requestID == request.requestID, receipt.confirmationSHA256 == request.confirmationSHA256,
              receipt.libraryID == request.identity.libraryID, receipt.activationID == request.identity.activationID,
              receipt.insertedCount == request.selection.candidates.count else { unknown(); return }
        result = receipt; state = .succeeded; message = "导入已成功。"
        await refreshLibrary()
    }
    func refreshLibrary() async {
        guard state == .succeeded, !isRefreshing else { return }
        let token = generation
        isRefreshing = true; refreshFailed = false; refreshedSnapshot = nil
        do {
            let value = try await operations.refresh()
            guard generation == token else { return }
            guard value.identity.libraryID == result?.libraryID, value.identity.activationID == result?.activationID else {
                throw DatabaseImportError.wrongDatabase
            }
            refreshedSnapshot = value; isRefreshing = false
        } catch {
            guard generation == token else { return }
            isRefreshing = false; refreshFailed = true
            message = "导入已成功，但词库刷新失败。请重新读取词库，无需再次导入。"
        }
    }
    func dismiss() {
        guard !navigationLocked else { return }
        reset(); isPresented = false
    }
    func leave() { if !navigationLocked { dismiss() } }
    func contextInvalidated() {
        // Preserve any uncertain submitted request, including its old library identity.
        if navigationLocked { return }
        if state == .succeeded {
            generation = UUID(); refreshedSnapshot = nil; isRefreshing = false; refreshFailed = true
            message = "导入已成功，但词库连接已变化，请重新读取词库。"
        } else if isPresented {
            reset(keepBytes: true); state = .failed
            message = "词库连接已变化，请重新生成预览并人工确认。"
        }
    }
    private func reset(keepBytes: Bool = false) {
        generation = UUID(); preparation?.cancel(); preparation = nil
        preview = nil; selected = []; request = nil; result = nil; refreshedSnapshot = nil
        pendingConfirmationCount = 0; isEditing = false; isRefreshing = false; refreshFailed = false
        message = ""; state = .idle
        if !keepBytes { bytes = nil }
    }
    static func failureMessage(_ error: Error) -> String {
        if let failure = error as? CSVFailure {
            let reason: String
            switch failure.code {
            case .fileTooLarge: reason = "文件超过10 MiB上限"
            case .invalidUTF8: reason = "文件不是合法UTF-8编码"
            case .fieldTooLarge: reason = "字段超过65,536字节上限"
            case .tooManyRecords: reason = "数据记录超过100,000条上限"
            case .missingHeader: reason = "缺少必需的word表头"
            case .duplicateHeader: reason = "表头包含重复字段"
            case .unknownHeader: reason = "表头含不支持的字段"
            case .malformedQuotes: reason = "CSV引号格式错误"
            case .bareCR: reason = "CSV包含不支持的单独回车符"
            }
            return "无法生成预览：\(reason)（行\(failure.line)）。原文件未修改。"
        }
        if error is CSVFileReadError { return "无法读取所选文件。请选择可访问的普通CSV文件（不支持目录、符号链接或其他格式）。原文件未修改。" }
        return "读取或准备预览失败，请重新选择文件或重新生成预览。原文件和学习记录未修改。"
    }
}
