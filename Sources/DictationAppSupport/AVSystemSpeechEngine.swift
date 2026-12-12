import Foundation
import AVFoundation

/// All AVFoundation objects are owned and accessed on MainActor.
@MainActor final class AVSystemSpeechEngine: SpeechEngine {
    private let synthesizer = AVSpeechSynthesizer()
    private var utterance: AVSpeechUtterance?
    private var bridge: SpeechDelegateBridge?
    private var activeToken: UUID?

    static func descriptor(_ voice: AVSpeechSynthesisVoice) -> SpeechVoice {
        SpeechVoice(identifier: voice.identifier, name: voice.name, language: voice.language,
                    quality: voice.quality.rawValue, traits: voice.voiceTraits.rawValue)
    }

    func voices() -> [SpeechVoice] { AVSpeechSynthesisVoice.speechVoices().map(Self.descriptor) }

    /// Construction is separately testable without calling speak or writing audio.
    static func makeUtterance(text: String, voice: AVSpeechSynthesisVoice) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.9
        utterance.preUtteranceDelay = 0
        utterance.postUtteranceDelay = 0
        return utterance
    }

    func start(token: UUID, text: String, voice: SpeechVoice,
               event: @escaping @MainActor @Sendable (UUID, SpeechEngineEvent) -> Void) throws {
        guard activeToken == nil, !synthesizer.isSpeaking, !synthesizer.isPaused else {
            throw SpeechProviderError.busy
        }
        // Revalidate at use time; never pass nil to trigger a system-default voice fallback.
        guard SystemSpeechVoicePolicy.eligible(voices()).contains(voice),
              let resolved = AVSpeechSynthesisVoice(identifier: voice.identifier),
              Self.descriptor(resolved) == voice else { throw SpeechProviderError.unavailable }
        let utterance = Self.makeUtterance(text: text, voice: resolved)
        let bridge = SpeechDelegateBridge(utteranceID: ObjectIdentifier(utterance), token: token) {
            [weak self] receivedToken, kind in
            guard let self, self.activeToken == receivedToken else { return }
            switch kind {
            case .finished, .cancelled:
                self.activeToken = nil
                self.utterance = nil
                self.bridge = nil
                self.synthesizer.delegate = nil
            case .started: break
            }
            event(receivedToken, kind)
        }
        self.utterance = utterance
        self.bridge = bridge
        activeToken = token
        synthesizer.delegate = bridge
        synthesizer.speak(utterance)
    }

    func stop() -> Bool { synthesizer.stopSpeaking(at: .immediate) }
}

/// Immutable checked-Sendable delegate: no AV object is captured across isolation domains.
/// Callback thread is unspecified. Copy identity only, then deliver value events to MainActor.
final class SpeechDelegateBridge: NSObject, AVSpeechSynthesizerDelegate, Sendable {
    private let utteranceID: ObjectIdentifier
    private let token: UUID
    private let event: @MainActor @Sendable (UUID, SpeechEngineEvent) -> Void

    init(utteranceID: ObjectIdentifier, token: UUID,
         event: @escaping @MainActor @Sendable (UUID, SpeechEngineEvent) -> Void) {
        self.utteranceID = utteranceID; self.token = token; self.event = event
    }

    func deliver(_ kind: SpeechEngineEvent, utteranceID: ObjectIdentifier) {
        guard self.utteranceID == utteranceID else { return }
        let token = token, event = event
        Task { @MainActor in event(token, kind) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        deliver(.started, utteranceID: ObjectIdentifier(utterance))
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        deliver(.finished, utteranceID: ObjectIdentifier(utterance))
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        deliver(.cancelled, utteranceID: ObjectIdentifier(utterance))
    }
}
