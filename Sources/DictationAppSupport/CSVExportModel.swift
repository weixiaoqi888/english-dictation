import Foundation
import Combine
import DictationPersistence
import DictationImport

public enum CSVExportState: Equatable, Sendable {
    case idle, preparing, selectingDestination, publishing, succeeded, failed, outcomeUnknown
}
struct CSVExportPreparation: Sendable {
    let identity: LibraryIdentity
    let capturedAt: Date
    let csv: WordCSVExport
}
actor CSVExportEncoder {
    func encode(_ snapshot: LibrarySnapshot, capturedAt: Date) throws -> CSVExportPreparation {
        CSVExportPreparation(identity: snapshot.identity, capturedAt: capturedAt,
                             csv: try WordCSVEncoder.encode(snapshot.words))
    }
}
struct CSVExportOperations: Sendable {
    let load: @Sendable () async throws -> LibrarySnapshot
    let encode: @Sendable (LibrarySnapshot, Date) async throws -> CSVExportPreparation
    let validate: @Sendable (LibraryIdentity) async throws -> Void
    let publish: @Sendable (Data, URL) async throws -> CSVPublishedFile
}

@MainActor public final class CSVExportModel: ObservableObject {
    @Published public private(set) var state: CSVExportState = .idle
    @Published public private(set) var isPresented = false
    @Published private(set) var preparation: CSVExportPreparation?
    @Published private(set) var result: CSVPublishedFile?
    @Published private(set) var destination: URL?
    @Published private(set) var message = ""
    @Published private(set) var temporary: URL?
    @Published private(set) var selectionID = UUID()
    private let operations: CSVExportOperations
    private let canStart: @MainActor () -> Bool
    private var generation = UUID()
    private var work: Task<Void, Never>?
    private var observation: Task<Void, Never>?
    private var hasStartedPublication = false
    public var navigationLocked: Bool { state == .publishing }
    var canChooseAgain: Bool { state == .failed && preparation != nil }

    public convenience init(service: StartupService, importer: CSVImportModel) {
        let encoder = CSVExportEncoder(), publisher = CSVFilePublisher()
        self.init(operations: CSVExportOperations(load: { try await service.fetchLibrarySnapshot() },
            encode: { try await encoder.encode($0, capturedAt: $1) },
            validate: { try await service.validateExportContext($0) },
            publish: { try await publisher.publish($0, to: $1) }),
            canStart: { [weak importer] in importer?.isPresented == false && importer?.navigationLocked == false })
        observation = Task { [weak self] in
            let stream = await service.libraryInvalidations()
            for await _ in stream { if Task.isCancelled { return }; self?.contextInvalidated() }
        }
    }
    init(operations: CSVExportOperations, canStart: @escaping @MainActor () -> Bool = { true }) {
        self.operations = operations; self.canStart = canStart
    }
    deinit { observation?.cancel() }

    func begin() {
        guard !isPresented, canStart() else { return }
        reset(); isPresented = true; state = .preparing
        let token = generation
        work = Task { [self] in
            let snapshot: LibrarySnapshot
            do { snapshot = try await operations.load() }
            catch { if token == generation { state = .failed; message = "无法读取完整词库，请返回后重试。" }; return }
            guard token == generation, !Task.isCancelled else { return }
            let capturedAt = Date()
            do {
                let encoded = try await operations.encode(snapshot, capturedAt)
                guard token == generation, !Task.isCancelled else { return }
                try await operations.validate(encoded.identity)
                guard token == generation, !Task.isCancelled else { return }
                preparation = encoded; state = .selectingDestination; selectionID = UUID()
            } catch {
                guard token == generation else { return }
                state = .failed
                message = error is WordCSVEncodingError ? "CSV编码失败，未创建导出文件。" : "词库上下文已变化或无法确认，请重新准备导出。"
            }
        }
    }
    func chooseAgain() {
        guard canChooseAgain else { return }
        state = .selectingDestination; selectionID = UUID(); message = ""; temporary = nil
    }
    func receiveSelection(_ url: URL?, id: UUID) {
        guard state == .selectingDestination, id == selectionID, let preparation else { return }
        guard let url else { dismiss(); return }
        destination = url
        // Lock immediately. The task is owned by this session model, not a view .task.
        state = .publishing
        let token = generation
        work = Task { [self] in
            do { try await operations.validate(preparation.identity) }
            catch {
                guard token == generation else { return }
                self.preparation = nil; state = .failed
                message = "词库身份或连接已变化，未开始文件发布。请重新准备导出。"; return
            }
            guard token == generation else { return }
            hasStartedPublication = true
            do {
                let published = try await operations.publish(preparation.csv.data, url)
                guard published.url == url, published.bytes == preparation.csv.data.count else {
                    throw CSVPublishError(reason: .outcomeUnknown, temporary: nil)
                }
                result = published; state = .succeeded; message = "CSV已导出。"
            } catch {
                let failure = error as? CSVPublishError
                temporary = failure?.temporary
                let reason = failure?.reason ?? .outcomeUnknown
                state = reason == .outcomeUnknown ? .outcomeUnknown : .failed
                message = Self.explanation(reason)
            }
        }
    }
    func dismiss() {
        guard !navigationLocked else { return }
        reset(); isPresented = false
    }
    func leave() { if !navigationLocked { dismiss() } }
    func contextInvalidated() {
        // Once publication is handed off, invalidation cannot establish whether a file exists.
        guard !(navigationLocked && hasStartedPublication), state != .succeeded, state != .outcomeUnknown else { return }
        guard isPresented else { return }
        reset(); state = .failed; message = "词库连接已变化，请返回后重新准备导出。"
    }
    private func reset() {
        generation = UUID(); selectionID = UUID(); work?.cancel(); work = nil
        preparation = nil; result = nil; destination = nil; temporary = nil; message = ""; state = .idle
        hasStartedPublication = false
    }
    static func suggestedFilename(at date: Date = Date()) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "EnglishDictation-words-\(formatter.string(from: date)).csv"
    }
    static func explanation(_ error: CSVPublishFailure) -> String {
        switch error {
        case .exists: "目标已存在，不能覆盖。请选择其他文件名或位置。"
        case .permission: "没有所选位置的写入权限，请选择有权限的位置。"
        case .unsafeLocation: "不支持此保存位置或文件名，请选择普通CSV文件位置（不支持符号链接路径）。"
        case .write: "磁盘空间不足或文件写入、同步、关闭失败；未完成文件已保留。"
        case .integrity: "文件完整性核验失败，未执行最终发布。未完成文件已保留。"
        case .unsupported: "此位置不支持所需的安全发布方式，未采用可能覆盖文件的替代方式。"
        case .outcomeUnknown: "无法确定最终发布结果。请检查所选位置；不要直接重复导出。本次不会自动重试、删除或覆盖文件。"
        }
    }
}
