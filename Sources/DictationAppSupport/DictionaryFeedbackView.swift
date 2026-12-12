import SwiftUI

/// A reusable region, not a practice host. Mount only after an answer has committed.
/// A changed contextID (session/position/answer identity) invalidates previous delivery.
@MainActor public struct DictionaryFeedbackView: View {
    private let correctSpelling: String
    private let contextID: String
    private let managed: Bool
    private let scrollsIndependently: Bool
    @StateObject private var controller = DictionaryLookupController()
    @State private var rawMode = false
    @Environment(\.scenePhase) private var scenePhase

    public init(correctSpelling: String, contextID: String, scrollsIndependently: Bool = true) {
        self.scrollsIndependently = scrollsIndependently
        self.correctSpelling = correctSpelling; self.contextID = contextID
        managed = false
    }
    public init(correctSpelling: String, contextID: String, controller: DictionaryLookupController, scrollsIndependently: Bool = true) {
        self.scrollsIndependently = scrollsIndependently
        self.correctSpelling = correctSpelling; self.contextID = contextID; managed = true
        _controller = StateObject(wrappedValue: controller)
    }
    private var requestIdentity: [String] { [contextID, correctSpelling] }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("系统词典").font(.headline)
                Spacer()
                if controller.state == .available {
                    Toggle("原文对照", isOn: $rawMode).toggleStyle(.switch)
                }
            }
            switch controller.state {
            case .idle: EmptyView()
            case .loading: ProgressView("正在查询本机词典…")
            case .available:
                if scrollsIndependently {
                    ScrollView { readingContent }
                } else {
                    readingContent
                }
            case .noResult: message("本机词典未返回内容，可以继续学习。")
            case .failed: message("本机词典查询失败，可以继续学习。")
            case .timedOut: message("本机词典响应超时，可以继续学习。")
            case .busy: message("本机词典仍在处理前一次查询，可以继续学习。")
            }
        }
        .task(id: requestIdentity) {
            rawMode = false
            if !managed { controller.lookup(correctSpelling: correctSpelling) }
        }
        .onDisappear {
            // A managed controller also prepares the next answering question. Its host owns cancellation.
            if !managed { controller.invalidate() }
            rawMode = false
        }
        .onChange(of: scenePhase) { _, phase in
            guard !managed else { return }
            if phase == .background { controller.invalidate(); rawMode = false }
            if phase == .active && controller.state == .idle {
                controller.lookup(correctSpelling: correctSpelling)
            }
        }
    }
    @ViewBuilder private var readingContent: some View {
        if rawMode {
            Text(verbatim: controller.text).font(.system(size: 17)).lineSpacing(6)
                .frame(maxWidth: 860, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true).padding(20)
        } else { DictionaryReadingView(pieces: controller.pieces) }
    }
    private func message(_ text: String) -> some View {
        HStack {
            Text(text).foregroundStyle(.secondary)
            Button("重试") { controller.lookup(correctSpelling: correctSpelling) }
        }
    }
}

private struct DictionaryReadingView: View {
    let pieces: [DictionaryReadingPiece]
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(pieces) { piece in
                Text(verbatim: piece.text)
                    .font(.system(size: piece.style == "entry" ? 20 : 17,
                                  weight: piece.style == "section" ? .semibold : .regular))
                    .foregroundStyle(Color.primary).lineSpacing(6)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, piece.style == "example" ? 18 : 0)
                    .padding(.top, piece.style == "section" ? 24 : piece.style == "number" ? 18 : 9)
            }
        }.frame(maxWidth: 860, alignment: .leading)
            .padding(.horizontal, 20).padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}
