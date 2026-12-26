import Foundation

/// Shared entry point for both translation features: readiness, time limit and timings.
@MainActor
public final class TranslationService: ObservableObject {
    public static let shared = TranslationService()

    @Published public private(set) var readiness: [TranslationPair: TranslationReadiness] = [:]
    /// Every language that can be paired with English on this Mac.
    @Published public private(set) var supportedLanguages: [String] = []
    /// Newest first. Holds numbers only, never the translated text.
    @Published public private(set) var recentTimings: [TranslationTiming] = []

    /// Set by the app to show results in the translation panel.
    public var presenter: ((TranslationPresentation) -> Void)?

    /// Set by the app to start or stop translating the window in front.
    public var toggleScreen: (() -> Void)?

    private let translator: TextTranslating
    private let timeLimit: Duration
    private let recheckDelay: Duration

    public convenience init() {
        if #available(macOS 26, *) {
            self.init(translator: AppleTextTranslator())
        } else {
            self.init(translator: UnavailableTextTranslator())
        }
    }

    init(
        translator: TextTranslating,
        timeLimit: Duration = .seconds(8),
        recheckDelay: Duration = .milliseconds(500)
    ) {
        self.translator = translator
        self.timeLimit = timeLimit
        self.recheckDelay = recheckDelay
    }

    /// macOS briefly reports a downloaded language as missing while its translation service
    /// starts up, so "needs download" only counts once it has been repeated.
    public func refreshReadiness() async {
        var unsettled = TranslationPreferences.languages.flatMap {
            [TranslationPair.speaking(into: $0), .reading($0)]
        }
        for attempt in 0...3 {
            if attempt > 0 { try? await Task.sleep(for: recheckDelay) }
            var missing: [TranslationPair] = []
            for pair in unsettled {
                let answer = await translator.readiness(for: pair)
                if answer == .needsDownload { missing.append(pair) } else { readiness[pair] = answer }
            }
            unsettled = missing
            if unsettled.isEmpty { return }
        }
        for pair in unsettled { readiness[pair] = .needsDownload }
    }

    public func loadSupportedLanguages() async {
        supportedLanguages = await translator.supportedLanguages().filter { !TranslationLanguages.isEnglish($0) }
    }

    /// Whether `language` works in both directions. `nil` until it has been checked.
    public func readiness(of language: String) -> TranslationReadiness? {
        guard let speaking = readiness[.speaking(into: language)], let reading = readiness[.reading(language)] else {
            return nil
        }
        return speaking == .ready ? reading : speaking
    }

    /// Why a translation can't start right now, from the last check. `nil` if it can, or if
    /// nothing has been checked yet.
    func blockingFailure(for pair: TranslationPair) -> TranslationFailure? {
        readiness[pair].flatMap { TranslationFailure(blocking: $0, for: pair) }
    }

    func warmUp(_ pair: TranslationPair) {
        translator.warmUp(pair)
    }

    /// Translates `text`, keeping its line breaks. `startedAt` is when the user finished their
    /// part, so the timing can show the whole wait as well as the translation alone.
    public func translate(
        _ text: String,
        using pair: TranslationPair,
        startedAt: ContinuousClock.Instant? = nil
    ) async throws -> TranslationOutcome {
        let began = ContinuousClock.now
        var lines = text.components(separatedBy: .newlines)
        let filled = lines.indices.filter { !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty }
        guard !filled.isEmpty else { throw TranslationFailure.emptyResult }

        let source = filled.map { lines[$0] }
        let translated: [String]
        do {
            translated = try await withTimeLimit { try await self.translator.translate(source, using: pair) }
        } catch {
            if (error as? TranslationFailure) == .needsDownload(pair) { readiness[pair] = .needsDownload }
            if (error as? TranslationFailure) == .timedOut { translator.abandon(pair) }
            throw error
        }
        guard translated.count == filled.count,
              translated.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            throw TranslationFailure.emptyResult
        }
        for (index, line) in zip(filled, translated) { lines[index] = line }

        let ended = ContinuousClock.now
        let timing = TranslationTiming(
            pair: pair,
            characterCount: text.count,
            translationMs: Self.milliseconds(ended - began),
            totalMs: startedAt.map { Self.milliseconds(ended - $0) }
        )
        recentTimings.insert(timing, at: 0)
        recentTimings = Array(recentTimings.prefix(20))
        Safety.log("Translation \(pair.source)→\(pair.target): \(timing.summary), \(text.count) chars", category: .transcription)
        return TranslationOutcome(text: lines.joined(separator: "\n"), timing: timing)
    }

    /// Translates words still being spoken. `nil` if that didn't work; nothing is recorded.
    func preview(_ lines: [String], using pair: TranslationPair) async -> [String]? {
        guard blockingFailure(for: pair) == nil else { return nil }
        guard !lines.isEmpty else { return [] }
        let result = try? await withTimeLimit { try await self.translator.translate(lines, using: pair) }
        return result?.count == lines.count ? result : nil
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration / .milliseconds(1))
    }

    /// Returns at the deadline even if the system translator never comes back.
    private func withTimeLimit(_ work: @escaping @MainActor () async throws -> [String]) async throws -> [String] {
        let limit = timeLimit
        return try await withCheckedThrowingContinuation { continuation in
            let reply = SingleReply(continuation)
            let deadline = Task { @MainActor in
                try await Task.sleep(for: limit)
                reply.send(.failure(TranslationFailure.timedOut))
            }
            Task { @MainActor in
                do {
                    reply.send(.success(try await work()))
                } catch {
                    reply.send(.failure(error))
                }
                deadline.cancel()
            }
        }
    }
}

/// Lets the result and the deadline race, answering the caller exactly once.
@MainActor
private final class SingleReply {
    private var continuation: CheckedContinuation<[String], Error>?

    init(_ continuation: CheckedContinuation<[String], Error>) {
        self.continuation = continuation
    }

    func send(_ result: Result<[String], Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}
