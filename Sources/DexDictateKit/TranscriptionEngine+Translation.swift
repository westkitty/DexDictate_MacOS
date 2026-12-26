import Foundation

/// How translating one utterance turned out.
enum UtteranceTranslation: Equatable {
    case notRequested
    case translated(String)
    case failed(reason: String)

    var translatedText: String? {
        guard case .translated(let text) = self else { return nil }
        return text
    }
}

/// Speak-to-translate glue, in its own file so `TranscriptionEngine.swift` doesn't grow further.
extension TranscriptionEngine {
    /// Fixes the mode for the recording about to start. Returns `false`, before the user has
    /// said anything, when the last check showed that translation can't work.
    func admitRequestedOutputMode() -> Bool {
        currentOutputMode = requestedOutputMode
        requestedOutputMode = .dictate
        guard case .translate(let pair) = currentOutputMode else { return true }

        if let failure = translationService.blockingFailure(for: pair) {
            currentOutputMode = .dictate
            statusText = failure.localizedDescription
            translationService.presenter?(.message(failure.localizedDescription))
            Task { await translationService.refreshReadiness() }
            return false
        }
        translationService.warmUp(pair)
        return true
    }

    func beginLiveTranslationIfNeeded() {
        guard case .translate(let pair) = currentOutputMode else { return }
        liveTranslation.begin(pair, using: translationService)
    }

    func updateLiveTranslation(for state: EngineState) {
        switch state {
        case .transcribing: liveTranslation.stopTranslating()
        case .ready, .stopped: liveTranslation.end()
        default: break
        }
    }

    /// Translates the finished English, then calls `commit` once. If the engine was stopped or
    /// moved on in the meantime, the late result is dropped so it can never paste.
    func translate(
        _ english: String,
        using pair: TranslationPair,
        commit: @escaping @MainActor (UtteranceTranslation) -> Void
    ) {
        let sessionId = currentSessionId
        let service = translationService
        let stoppedAt = listeningStoppedAt
        statusText = NSLocalizedString("Translating…", comment: "Status: translating what was dictated")

        Task { @MainActor [weak self] in
            let translation: UtteranceTranslation
            let presentation: TranslationPresentation
            do {
                let outcome = try await service.translate(english, using: pair, startedAt: stoppedAt)
                translation = .translated(outcome.text)
                presentation = .pasted(english: english, text: outcome.text, timing: outcome.timing)
            } catch {
                let reason = "\(error.localizedDescription) Nothing was pasted; your English is in History."
                translation = .failed(reason: reason)
                presentation = .message(reason)
            }
            guard let self, self.currentSessionId == sessionId, self.state == .transcribing else { return }
            commit(translation)
            service.presenter?(presentation)
        }
    }
}
