import SwiftUI
import AppKit

/// Blind answering host; dictionary and snapshot text exist only after a committed answer.
@MainActor public struct PracticeView: View {
    @StateObject private var model: PracticeModel
    @State private var windowIdentity = PracticeWindowIdentity()
    @Environment(\.scenePhase) private var scenePhase
    private let leave: () -> Void
    private let terminate: @MainActor () -> Void
    public init(service: StartupService, speech: SpeechController, leave: @escaping () -> Void) {
        _model = StateObject(wrappedValue: PracticeModel(service: service, speech: speech))
        self.leave = leave
        terminate = { NSApplication.shared.terminate(nil) }
    }
    // Internal test seam: mounts the actual view with a synthetic dictionary provider.
    init(model: PracticeModel, terminate: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) },
         leave: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model)
        self.leave = leave
        self.terminate = terminate
    }
    // Shared by the actual button and deterministic action tests.
    func returnHome() { model.leave(); leave() }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button("返回首页", action: returnHome).disabled(model.busy)
                .accessibilityIdentifier("practiceHome")
            if model.recoveryExitRequested {
                Text("已请求正常退出。若App仍在运行，可返回首页重新载入练习；这不会重置语音通道，也不表示语音已恢复。")
                    .accessibilityIdentifier("speechRecoveryExitPending")
            } else if !model.isActive && model.session != nil {
                Text("练习页面已失效，请返回首页后继续。已保存记录不会重复评分。")
                    .foregroundStyle(.red)
            }
            if let session = model.session {
                if let question = session.currentQuestion {
                    Text("第 \(question.position + 1) / \(session.questions.count) 题")
                    if session.phase == .answering {
                        if model.preparingExample { Text("正在准备听写语音…").foregroundStyle(.secondary) }
                        Button("重播听写 / 重试语音") { model.playSpeech(.answering) }
                            .disabled(model.busy || !model.isActive)
                        TextField("输入答案", text: $model.input)
                            .textFieldStyle(.roundedBorder).accessibilityIdentifier("practiceAnswer")
                            .disabled(model.busy || !model.isActive).onSubmit { Task { await model.submit() } }
                        Button("提交答案") { Task { await model.submit() } }
                            .disabled(model.busy || !model.isActive).accessibilityIdentifier("practiceSubmit")
                    } else if let feedback = session.feedback {
                        Text(question.spelling).font(.title2)
                        Button("重播单词（3次）") { model.playSpeech(.word) }
                            .disabled(model.busy || !model.isActive)
                        if let sentence = model.validSpeechSentence {
                            Text("本题选用例句").font(.headline)
                            Text(verbatim: sentence).textSelection(.enabled)
                            if let translation = model.exampleTranslation {
                                Text(verbatim: translation).textSelection(.enabled)
                            }
                            Text(model.exampleStarted
                                ? "本次运行已收到此例句开始朗读的确认；不代表已完整播放。"
                                : "已选中；本次运行尚未收到例句开始朗读的确认，不追溯上次启动的播放。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("重播例句（1次）") { model.playSpeech(.sentence) }
                                .disabled(model.busy || !model.isActive)
                        }
                        PracticeVerdict(correct: feedback.correct)
                        Text("你的答案：\(feedback.rawInput)")
                        if let difference = model.feedbackDifference {
                            FeedbackDifferenceView(difference: difference)
                        }
                        Text("学习分组：\(feedback.after.group.rawValue)；连续正确：\(feedback.after.streak)")
                        Button("下一题") { Task { await model.next() } }
                            .disabled(model.busy || !model.isActive).accessibilityIdentifier("practiceNext")
                        if let meaning = model.feedbackMeaning {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("词库释义").font(.headline)
                                Text(verbatim: meaning)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let content = model.content {
                            if let sentence = content.sentence { Text("原有例句：\(sentence.text)") }
                            if let translation = content.translation { Text("原有翻译：\(translation.text)") }
                        }
                        DictionaryFeedbackView(correctSpelling: question.spelling,
                            contextID: "\(session.id):\(question.position)", controller: model.dictionary, scrollsIndependently: false)
                            .frame(minHeight: 180)
                    }
                } else {
                    SessionResultSummaryView(snapshot: session)
                    Button("开始新一轮") { Task { await model.start() } }.disabled(model.busy)
                }
            } else if !model.busy {
                Button("重试启动练习") { Task { await model.start() } }
            }
            if let speech = model.speech {
                PracticeSpeechStatus(controller: speech)
                PracticeSpeechRecovery(model: model, controller: speech, terminate: terminate)
            }
            if let notice = model.speechNotice { Text(notice).foregroundStyle(.secondary) }
            if model.busy { ProgressView("正在读取或保存学习状态…") }
            if let error = model.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        }
        .background(PracticeWindowReader(identity: windowIdentity).frame(width: 0, height: 0))
        .task { await model.appear() }
        .onDisappear { model.leave() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.leave()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard let closing = notification.object as? NSWindow,
                  let owner = windowIdentity.window, closing === owner else { return }
            model.leave()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.suspendDictionary() }
            if phase == .active && model.dictionary.state == .idle { model.refreshDictionary() }
        }
    }
}

/// Weak ownership: observing a window must not keep it alive. No keyWindow heuristic.
@MainActor private final class PracticeWindowIdentity {
    weak var window: NSWindow?
}
private struct PracticeWindowReader: NSViewRepresentable {
    let identity: PracticeWindowIdentity
    func makeNSView(context: Context) -> Reader {
        let view = Reader(); view.identity = identity; return view
    }
    func updateNSView(_ nsView: Reader, context: Context) { nsView.identity = identity }
    final class Reader: NSView {
        var identity: PracticeWindowIdentity?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            identity?.window = window
        }
    }
}

/// Shared by the app and window tests. Eager content preserves host lifecycle offscreen.
public struct PracticePageScroll<Content: View>: View {
    private let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) { content }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(32)
        }
        .frame(minWidth: 680, minHeight: 600, alignment: .topLeading)
    }
}

/// No speech text or raw error payload enters this view or its accessibility tree.
private struct PracticeSpeechStatus: View {
    @ObservedObject var controller: SpeechController
    private var message: String {
        switch controller.state {
        case .idle, .finished, .cancelled: return "可使用重播按钮播放。"
        case .preparing: return "正在准备语音…"
        case .speaking: return "正在朗读…"
        case .waiting: return "朗读间隔…"
        case .stopping: return "正在停止旧语音；不影响提交或下一题。"
        case .unavailable: return "没有可用的美式系统语音。可重试语音或返回首页；不会自动下载。"
        case .failed(.stopTimedOut), .failed(.channelOccupied):
            return "语音通道尚未恢复。可以继续提交或切题，但语音可能仍不可用。返回首页不会重置语音通道。若重播仍无声，请等待当前操作结束，通过下方入口正常退出，再手动重新打开App并选择“继续练习”。已保存学习进度会保留；当前未提交输入不会保存。"
        case .failed: return "语音播放未完成。可重试语音或返回首页；学习记录不受影响。"
        }
    }
    var body: some View { Text(message).foregroundStyle(.secondary) }
}

@MainActor struct PracticeSpeechRecovery: View {
    @ObservedObject var model: PracticeModel
    @ObservedObject var controller: SpeechController
    let terminate: @MainActor () -> Void
    @State private var confirmingExit = false
    func resolveExitConfirmation(confirmed: Bool) {
        guard confirmed else { return }
        model.requestSpeechRecoveryExit(terminate: terminate)
    }
    @ViewBuilder var confirmationActions: some View {
        Button("退出App", role: .destructive) {
            resolveExitConfirmation(confirmed: true)
        }
        Button("取消", role: .cancel) { resolveExitConfirmation(confirmed: false) }
    }
    var body: some View {
        if model.offersSpeechRecoveryExit && !model.recoveryExitRequested {
            Button("退出App，稍后手动重新打开") { confirmingExit = true }
                .disabled(!model.canRequestSpeechRecoveryExit)
                .accessibilityIdentifier("speechRecoveryExit")
                .confirmationDialog("退出App以尝试恢复语音？", isPresented: $confirmingExit, titleVisibility: .visible) {
                    confirmationActions
                } message: {
                    Text("已保存学习进度会保留，当前未提交输入将丢失。确认App完全退出且没有残留语音后，再手动重新打开并选择“继续练习”。不会自动提交或切题。")
                }
            if model.busy {
                Text("正在处理当前操作，完成后才能通过此入口退出。")
            }
        }
    }
}

/// Original strings stay above this explicitly normalized comparison.
struct FeedbackDifferenceView: View {
    let difference: FeedbackDifference
    private func line(_ pieces: [FeedbackDifference.Piece]) -> Text {
        pieces.reduce(Text(verbatim: "")) { text, piece in
            text + Text(verbatim: piece.text).underline(piece.differs)
                .foregroundColor(piece.differs ? .red : .primary)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(difference.note).font(.caption)
            if difference.detailed {
                Text("输入对照（下划线：多余或不同）")
                line(difference.input).fixedSize(horizontal: false, vertical: true)
                Text("目标对照（下划线：缺少或不同）")
                line(difference.target).fixedSize(horizontal: false, vertical: true)
            }
        }
        .textSelection(.enabled)
    }
}

// Shared visual component; no grading or persistence behavior.
struct PracticeVerdict: View {
    let correct: Bool
    @Environment(\.colorScheme) private var colorScheme
    private var color: Color {
        if correct {
            return colorScheme == .dark
                ? Color(red: 108/255, green: 217/255, blue: 140/255)
                : Color(red: 22/255, green: 115/255, blue: 51/255)
        }
        return colorScheme == .dark
            ? Color(red: 255/255, green: 138/255, blue: 128/255)
            : Color(red: 180/255, green: 35/255, blue: 24/255)
    }
    var body: some View {
        Text(correct ? "回答正确" : "回答错误")
            .font(.system(size: 28, weight: .bold))
            .foregroundStyle(color)
    }
}
