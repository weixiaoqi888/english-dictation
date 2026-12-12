import Foundation
import Combine
import DictationDomain

/// Coordinates UI only; all scoring and durable transitions belong to LearningStore.
@MainActor public final class PracticeModel: ObservableObject {
    @Published public var input = ""
    @Published public private(set) var session: SessionSnapshot?
    @Published public private(set) var content: WordContent?
    @Published public private(set) var busy = false
    @Published public private(set) var recoveryExitRequested = false
    @Published public private(set) var error: String?
    public let dictionary: DictionaryLookupController
    public let speech: SpeechController?
    private var speechScope = UUID()
    private var speechIDs: [String: UUID] = [:]
    private var speechContext: SpeechLearningContext?
    private var autoPlayed: SpeechLearningContext?
    @Published private(set) var selectedExample: PracticeExample?
    @Published public private(set) var exampleStarted = false
    @Published public private(set) var preparingExample = false
    private var dictionaryWord: String?
    private var exampleKey: PracticeExampleCache.Key?
    private var sentenceAttempt: SpeechLearningContext?
    private var speechObservation: AnyCancellable?
    @Published public private(set) var speechNotice: String?
    private let service: StartupService
    typealias SubmissionOperation = @Sendable (String, Int, String, String) async throws -> SessionSnapshot
    private let submitPractice: SubmissionOperation
    private let differenceProjector = FeedbackDifferenceProjector()
    private var difference: FeedbackDifference?
    var feedbackDifference: FeedbackDifference? { isActive && !busy ? difference : nil }
    private var generation = UUID()
    @Published public private(set) var isActive = false
    public convenience init(service: StartupService, dictionary: DictionaryLookupController = DictionaryLookupController(),
                speech: SpeechController? = nil) {
        self.init(service: service, dictionary: dictionary, speech: speech, submitPractice: { session, position, submission, input in
            try await service.submitPractice(sessionID: session, position: position, submissionID: submission, input: input)
        })
    }
    // Internal dependency seam: tests can hold submission across a real async boundary.
    init(service: StartupService, dictionary: DictionaryLookupController, speech: SpeechController?,
         submitPractice: @escaping SubmissionOperation) {
        self.service = service; self.dictionary = dictionary; self.speech = speech
        self.submitPractice = submitPractice
        speechObservation = speech?.$state.sink { [weak self] state in
            guard let self, case .speaking(index: 0) = state, self.isActive,
                  let attempt = self.sentenceAttempt, self.speech?.context == attempt,
                  self.speechContext == attempt, let key = self.exampleKey,
                  self.selectedExample != nil else { return }
            self.exampleStarted = true
            self.service.practiceExamples.markStarted(key)
        }
    }
    public func appear() async {
        guard !recoveryExitRequested, !isActive || session == nil else { return }
        await start()
    }
    public func start() async {
        guard !recoveryExitRequested, !busy, !isActive || session == nil || session?.phase == .completed else { return }
        isActive = true
        await perform(autoPlay: true) { try await self.service.startPractice() }
    }
    public func submit() async {
        guard isActive else {
            error = "练习页面已失效，请返回首页后继续；已保存记录不会重复评分。"
            return
        }
        guard !busy, let session, session.phase == .answering else { return }
        freezePendingExample()
        cancelSpeech()
        let answer = input, submissionID = UUID().uuidString
        await perform {
            try await self.submitPractice(session.id, session.currentPosition, submissionID, answer)
        }
    }
    public func next() async {
        guard !busy, isActive, let session, session.phase == .feedback else { return }
        cancelSpeech()
        await perform(autoPlay: true) {
            try await self.service.advancePractice(sessionID: session.id, position: session.currentPosition)
        }
    }
    private func perform(autoPlay: Bool = false, _ operation: () async throws -> SessionSnapshot) async {
        busy = true; error = nil; difference = nil
        let request = generation
        defer { busy = false }
        do {
            let result = try await operation()
            guard isActive, generation == request else { return }
            session = result; input = ""; content = nil
            if let id = result.currentQuestion?.contentID {
                do {
                    let value = try await service.practiceContent(id: id)
                    guard isActive, generation == request else { return }
                    content = value
                } catch {
                    guard isActive, generation == request else { return }
                    self.error = "原有内容快照读取失败；已提交的判题不会重复执行。"
                }
            }
            let projected = await differenceProjector.project(result)
            guard isActive, generation == request else { return }
            difference = projected
            busy = false
            synchronizeSpeech()
            prepareExample(autoPlay: autoPlay)
        } catch {
            guard isActive, generation == request else { return }
            self.error = "操作未完成。请检查输入或稍后重试；不要删除数据库。"
        }
    }
    public func refreshDictionary() {
        guard isActive, session?.phase == .feedback, let question = session?.currentQuestion else { return }
        if dictionaryWord == question.spelling, dictionary.state == .loading || dictionary.state == .available { return }
        dictionaryWord = question.spelling
        dictionary.lookup(correctSpelling: question.spelling)
    }
    public func suspendDictionary() {
        freezePendingExample()
        dictionary.invalidate()
    }
    public var offersSpeechRecoveryExit: Bool {
        switch speech?.state {
        case .failed(.stopTimedOut), .failed(.channelOccupied): return true
        default: return false
        }
    }
    public var canRequestSpeechRecoveryExit: Bool {
        isActive && !busy && !recoveryExitRequested && offersSpeechRecoveryExit
    }
    /// Confirmation must call this again: presentation-time state is not permission to exit.
    /// Leave retains unconfirmed speech ownership; termination is an ordinary app request.
    @discardableResult
    public func requestSpeechRecoveryExit(terminate: @MainActor () -> Void) -> Bool {
        guard canRequestSpeechRecoveryExit else { return false }
        recoveryExitRequested = true
        leave()
        terminate()
        return true
    }
    public func leave() {
        freezePendingExample()
        isActive = false; generation = UUID(); dictionary.invalidate()
        content = nil; difference = nil
        cancelSpeech()
        autoPlayed = nil
    }

    /// Call before replacing the library/restoration context; no database mutation here.
    public func invalidateLearningContext() {
        leave()
        speechScope = UUID(); speechIDs.removeAll(); session = nil; input = ""
    }

    private func identity(_ raw: String) -> UUID {
        if let id = speechIDs[raw] { return id }
        let id = UUID(); speechIDs[raw] = id; return id
    }

    /// Display only the current committed question's frozen content, never a latest revision.
    public var feedbackMeaning: String? {
        guard isActive, !busy, let session, let feedback = session.feedback,
              feedback.sessionID == session.id, feedback.position == session.currentPosition,
              let question = session.currentQuestion, let content,
              content.id == question.contentID, content.wordID == question.wordID,
              let text = content.meaning?.text,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private var importedSentence: String? {
        guard let question = session?.currentQuestion, content?.id == question.contentID,
              let field = content?.sentence, field.review != .rejected else { return nil }
        let text = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    public var validSpeechSentence: String? { selectedExample?.sentence }
    public var exampleTranslation: String? { selectedExample?.translation }

    private func prepareExample(autoPlay: Bool) {
        guard isActive, let session, let question = session.currentQuestion else {
            selectedExample = nil; exampleStarted = false; exampleKey = nil; preparingExample = false
            return
        }
        let key = PracticeExampleCache.Key(session: session.id, position: question.position, content: question.contentID)
        exampleKey = key; selectedExample = nil; exampleStarted = false; preparingExample = false
        if let cached = service.practiceExamples.value(for: key) {
            selectedExample = cached.example; exampleStarted = cached.started
            playPreparedExample(autoPlay)
            refreshDictionary()
        } else if let sentence = importedSentence {
            let translation = content?.translation.flatMap { $0.review == .rejected ? nil : $0.text }
            acceptExample(PracticeExample(sentence: sentence, translation: translation), key: key)
            playPreparedExample(autoPlay)
            refreshDictionary()
        } else {
            preparingExample = true
            let request = generation
            dictionaryWord = question.spelling
            dictionary.lookup(correctSpelling: question.spelling) { [weak self] result in
                guard let self, self.isActive, self.generation == request,
                      self.exampleKey == key, self.preparingExample else { return }
                let example = result.state == .available
                    ? DictionaryExampleExtractor.first(in: result.text, target: question.spelling) : nil
                self.acceptExample(example, key: key)
                self.playPreparedExample(autoPlay)
            }
        }
    }

    private func acceptExample(_ example: PracticeExample?, key: PracticeExampleCache.Key) {
        let value = service.practiceExamples.freeze(example, for: key)
        selectedExample = value.example; exampleStarted = value.started; preparingExample = false
    }

    private func freezePendingExample() {
        if preparingExample, let key = exampleKey { acceptExample(nil, key: key) }
    }

    private func playPreparedExample(_ autoPlay: Bool) {
        guard autoPlay, session?.phase == .answering, let context = speechContext,
              autoPlayed != context else { return }
        autoPlayed = context
        playSpeech(.answering)
    }

    private func synchronizeSpeech() {
        guard let speech, isActive, let session, let question = session.currentQuestion else {
            cancelSpeech(); return
        }
        // Never play a partially loaded snapshot. A missing optional contentID is valid.
        guard question.contentID == nil || content?.id == question.contentID else {
            cancelSpeech(); speechNotice = "题目内容尚不可用，请返回首页后重试。"; return
        }
        let context = SpeechLearningContext(scopeID: speechScope, sessionID: identity("session:" + session.id),
            position: question.position, contentID: question.contentID.map { identity("content:" + $0) })
        speechContext = context
        speech.setContext(context)
    }

    public enum Replay { case answering, word, sentence }
    public func playSpeech(_ replay: Replay) {
        guard isActive, !busy, let speech, let context = speechContext,
              let session, let question = session.currentQuestion,
              context.position == question.position,
              context.sessionID == speechIDs["session:" + session.id],
              context.contentID == question.contentID.flatMap({ speechIDs["content:" + $0] }),
              question.contentID == nil || content?.id == question.contentID else { return }
        freezePendingExample()
        let plan: SpeechPlaybackPlan
        do {
            switch replay {
            case .answering:
                guard session.phase == .answering else { return }
                autoPlayed = context
                plan = try .answering(word: question.spelling, validSentence: validSpeechSentence)
            case .word:
                guard session.phase == .feedback else { return }
                plan = try .feedbackWord(question.spelling)
            case .sentence:
                guard session.phase == .feedback, validSpeechSentence != nil else { return }
                plan = try .feedbackSentence(validSpeechSentence)
            }
            // Explicit replay also rechecks availability via the accepted controller.
            speech.setContext(context)
            sentenceAttempt = replay != .word && validSpeechSentence != nil ? context : nil
            let accepted = speech.play(plan, context: context)
            if !accepted { sentenceAttempt = nil }
            speechNotice = accepted ? nil : "语音通道尚未释放，请稍后重试；返回首页不会重置语音通道。"
        } catch { speechNotice = "当前语音内容不可用，请返回首页。" }
    }

    public func cancelSpeech() {
        sentenceAttempt = nil
        if let speech, let context = speechContext, speech.context == context { speech.setContext(nil) }
        speechNotice = nil
    }
}
