import Foundation
import NaturalLanguage

/// Shows what is being said, and its translation, while it is still being said. Display only:
/// what gets pasted is always translated from the finished recording.
@MainActor
final class LiveTranslation {
    private let pause: Duration
    private var service: TranslationService?
    private var pair = TranslationPair.englishToSpanish
    private var english = ""
    private var translation = ""
    private var translatedEnglish = ""
    /// Finished sentences aren't translated again as the message grows.
    private var knownSentences: [String: String] = [:]
    private var worker: Task<Void, Never>?

    init(pause: Duration = .milliseconds(300)) {
        self.pause = pause
    }

    func begin(_ pair: TranslationPair, using service: TranslationService) {
        end()
        self.service = service
        self.pair = pair
    }

    func update(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard service != nil, !text.isEmpty, text != english else { return }
        english = text
        show()
        if worker == nil { worker = Task { [weak self] in await self?.translateUntilCaughtUp() } }
    }

    /// Speaking has stopped. What is on screen stays until the finished translation replaces it.
    func stopTranslating() {
        worker?.cancel()
        worker = nil
    }

    func end() {
        stopTranslating()
        if !english.isEmpty { service?.presenter?(.liveEnded) }
        service = nil
        (english, translation, translatedEnglish) = ("", "", "")
        knownSentences = [:]
    }

    private func show() {
        service?.presenter?(.live(english: english, translation: translation, pair: pair))
    }

    /// One request at a time, always for the newest words, so a slow Mac skips ahead rather
    /// than falling behind.
    private func translateUntilCaughtUp() async {
        while let service, !Task.isCancelled, translatedEnglish != english {
            let source = english
            let sentences = Self.sentences(in: source)
            let missing = sentences.filter { knownSentences[$0] == nil }
            let results = await service.preview(missing, using: pair)
            // A cancelled task may be finishing after a new recording began.
            guard !Task.isCancelled else { return }
            // The English keeps updating; only the preview stops for this recording.
            guard let results else { return }
            for (sentence, result) in zip(missing, results) { knownSentences[sentence] = result }
            translatedEnglish = source
            translation = sentences.compactMap { knownSentences[$0] }.joined(separator: " ")
            show()
            try? await Task.sleep(for: pause)
        }
        if !Task.isCancelled { worker = nil }
    }

    static func sentences(in text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex)
            .map { text[$0].trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
