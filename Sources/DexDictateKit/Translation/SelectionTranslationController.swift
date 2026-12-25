import Foundation

/// The Highlight → English shortcut: read the highlighted text, work out which added language it
/// is, show the English. Independent of the dictation engine, so it works while a recording is
/// being transcribed.
@MainActor
public final class SelectionTranslationController {
    public static let shared = SelectionTranslationController()
    static let characterLimit = 5_000

    private let service: TranslationService
    private let reader: SelectedTextReader
    private var isReading = false
    private var latestRequest = 0

    public convenience init() {
        self.init(service: .shared, reader: SelectedTextReader())
    }

    init(service: TranslationService, reader: SelectedTextReader) {
        self.service = service
        self.reader = reader
    }

    /// ⇧ + highlight. The app needs a moment to register the selection after the mouse is let go.
    /// Stays silent if there is no text, because ⇧-dragging has other uses.
    public func translateHighlight(allowingCopy: Bool) async {
        try? await Task.sleep(for: .milliseconds(80))
        await translateSelection(allowingCopy: allowingCopy, reportsMissingText: false)
    }

    func translateSelection(allowingCopy: Bool = true, reportsMissingText: Bool = true) async {
        // Overlapping reads could save each other's temporary clipboard contents.
        guard !isReading else { return }
        latestRequest += 1
        let request = latestRequest
        let startedAt = ContinuousClock.now

        let favourite = TranslationPreferences.speakLanguage
        // The likeliest language loads while the text is being read.
        if service.blockingFailure(for: .reading(favourite)) == nil { service.warmUp(.reading(favourite)) }

        do {
            let selection = try await readSelection(allowingCopy: allowingCopy)
            let language = TranslationLanguages.detect(
                selection, among: TranslationPreferences.languages, favouring: favourite
            )
            let pair = TranslationPair.reading(language)
            if let failure = service.blockingFailure(for: pair) {
                service.presenter?(.message(failure.localizedDescription))
                await service.refreshReadiness()
                return
            }
            service.presenter?(.working)
            let text = String(selection.prefix(Self.characterLimit))
            let outcome = try await service.translate(text, using: pair, startedAt: startedAt)
            guard request == latestRequest else { return }
            service.presenter?(.selection(
                text: outcome.text, timing: outcome.timing, wasShortened: text.count < selection.count
            ))
        } catch {
            guard request == latestRequest, reportsMissingText || !(error is SelectionReadFailure) else { return }
            service.presenter?(.message(error.localizedDescription))
        }
    }

    private func readSelection(allowingCopy: Bool) async throws -> String {
        isReading = true
        defer { isReading = false }
        return try await reader.read(allowingCopy: allowingCopy)
    }
}
