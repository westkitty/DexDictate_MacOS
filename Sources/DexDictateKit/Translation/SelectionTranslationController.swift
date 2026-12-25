import Foundation

/// The Highlight → English shortcut: read the highlighted Spanish, translate it, show the English. Independent of the
/// dictation engine, so it works while a recording is being transcribed.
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

    func translateSelection() async {
        // Overlapping reads could save each other's temporary clipboard contents.
        guard !isReading else { return }
        latestRequest += 1
        let request = latestRequest
        let startedAt = ContinuousClock.now

        if let failure = service.blockingFailure(for: .spanishToEnglish) {
            service.presenter?(.message(failure.localizedDescription))
            await service.refreshReadiness()
            return
        }
        service.warmUp(.spanishToEnglish)

        do {
            let selection = try await readSelection()
            service.presenter?(.working)
            let text = String(selection.prefix(Self.characterLimit))
            let outcome = try await service.translate(text, using: .spanishToEnglish, startedAt: startedAt)
            guard request == latestRequest else { return }
            service.presenter?(.english(
                text: outcome.text, timing: outcome.timing, wasShortened: text.count < selection.count
            ))
        } catch {
            guard request == latestRequest else { return }
            service.presenter?(.message(error.localizedDescription))
        }
    }

    private func readSelection() async throws -> String {
        isReading = true
        defer { isReading = false }
        return try await reader.read()
    }
}
