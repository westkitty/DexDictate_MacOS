import CoreGraphics
import Foundation

/// Turns pictures of one window into the English that belongs on top of it. Pictures are only
/// held while they are read; translations are kept in memory until it is switched off.
@MainActor
public final class ScreenTranslator {
    public struct Label: Equatable, Identifiable, Sendable {
        public let id: Int
        public let english: String
        public let source: ScreenText
    }

    typealias Reader = @Sendable (CGImage, CGSize, [String]) async throws -> [ScreenText]
    private static let cacheLimit = 500
    private static let slowStart: Duration = .seconds(3)

    public private(set) var labels: [Label] = [] {
        didSet { if labels != oldValue { onChange?(labels) } }
    }
    public var onChange: (([Label]) -> Void)?
    public var onFailure: ((String) -> Void)?
    /// Called once if the accurate reader isn't ready soon. macOS prepares it the first time an app
    /// uses it, which has taken from 40 s to over 3 minutes.
    public var onSlowStart: (() -> Void)?
    /// Called once if the accurate reader can't be started, so the backup stays in use.
    public var onReaderStuck: (() -> Void)?
    private let service: TranslationService
    private let reader: Reader
    private let backup: Reader
    /// Shortest time between two readings.
    private let rest: Duration
    private var tracker = ScreenChangeTracker()
    private var known: [String: String] = [:]
    private var reading: Task<Void, Never>?
    private var preparing: Task<Void, Never>?
    private var isReaderReady = false
    /// A stuck reader fails again within milliseconds, and has only recovered in a new launch.
    private var preparationsLeft = 3
    private var wantsRereading = false
    private var isActive = false
    private var lastReadAt: ContinuousClock.Instant?

    public convenience init() {
        self.init(
            service: .shared,
            reader: { try await ScreenTextReader.messages(in: $0, size: $1, languages: $2) },
            backup: { try await ScreenTextReader.messages(in: $0, size: $1, languages: $2, isBackup: true) }
        )
    }

    init(
        service: TranslationService, rest: Duration = .milliseconds(800),
        reader: @escaping Reader, backup: @escaping Reader
    ) {
        self.service = service
        self.reader = reader
        self.backup = backup
        self.rest = rest
    }

    /// Drops labels whose text has moved or changed, then starts reading if the window needs it.
    /// Reading runs on its own, so scrolling clears old labels at once. `isBusy` keeps it out of
    /// the way while the user is dictating.
    public func update(with image: CGImage, size: CGSize, isBusy: Bool) {
        isActive = true
        guard let grid = ScreenGrid(image: image, size: size) else { return }
        tracker.add(grid)
        dropChangedLabels()
        guard !isBusy, reading == nil, tracker.needsReading || wantsRereading else { return }
        if let lastReadAt, lastReadAt.duration(to: .now) < rest { return }
        tracker.markRead()
        wantsRereading = false
        reading = Task { [weak self] in
            await self?.read(image, size: size)
            guard !Task.isCancelled else { return }
            self?.lastReadAt = .now
            self?.reading = nil
        }
    }

    /// The accurate reader keeps getting ready, so it can be used next time.
    public func stop() {
        isActive = false
        wantsRereading = false
        reading?.cancel()
        reading = nil
        tracker = ScreenChangeTracker()
        known = [:]
        labels = []
    }

    /// Uses the backup reader until the accurate one is ready.
    private func texts(in image: CGImage, size: CGSize, languages: [String]) async throws -> [ScreenText] {
        if isReaderReady {
            do {
                return try await reader(image, size, languages)
            } catch {
                try Task.checkCancellation()
                isReaderReady = false
            }
        }
        prepareReader(with: image, size: size, languages: languages)
        do {
            return try await backup(image, size, languages)
        } catch {
            // The backup may not know the language. The window is read again once the other is ready.
            if preparing != nil || wantsRereading { return [] }
            throw error
        }
    }

    /// Gets the accurate reader ready by using it once, then has the window read again.
    private func prepareReader(with image: CGImage, size: CGSize, languages: [String]) {
        guard preparing == nil, preparationsLeft > 0 else { return }
        preparationsLeft -= 1
        let notice = Task { [weak self] in
            try? await Task.sleep(for: Self.slowStart)
            if !Task.isCancelled, self?.isActive == true { self?.onSlowStart?() }
        }
        preparing = Task { [weak self, reader] in
            var failure: Error?
            do { _ = try await reader(image, size, languages) } catch { failure = error }
            notice.cancel()
            self?.finishPreparing(failure)
        }
    }

    private func finishPreparing(_ failure: Error?) {
        preparing = nil
        isReaderReady = failure == nil
        wantsRereading = isActive
        guard let failure else { return }
        Safety.log("Accurate screen text reader failed: \(failure)", category: .transcription)
        if preparationsLeft == 0, isActive { onReaderStuck?() }
    }

    private func read(_ image: CGImage, size: CGSize) async {
        let languages = TranslationPreferences.languages
        do {
            let found = try await texts(in: image, size: size, languages: languages).compactMap { text in
                ScreenText.foreignLanguage(of: text.text, among: languages).map { (text: text, language: $0) }
            }
            try Task.checkCancellation()
            let texts = found.map(\.text)
            showKnown(texts)
            for (language, group) in Dictionary(grouping: found, by: \.language) {
                try await translate(group.map(\.text.text), from: language)
            }
            showKnown(texts)
        } catch {
            guard !Task.isCancelled else { return }
            let failure: Error = error is TranslationFailure ? error : ScreenTextReader.NotReady()
            onFailure?(failure.localizedDescription)
        }
    }

    private func translate(_ texts: [String], from language: String) async throws {
        var seen = Set<String>()
        let missing = texts.filter { known[$0] == nil && seen.insert($0).inserted }
        guard !missing.isEmpty else { return }
        let pair = TranslationPair.reading(language)
        if service.blockingFailure(for: pair) != nil { await service.refreshReadiness() }
        if let failure = service.blockingFailure(for: pair) { throw failure }
        // A slow or failed attempt is tried again the next time the window is read.
        let results = await service.preview(missing, using: pair)
        try Task.checkCancellation()
        guard let results else { return }
        if known.count > Self.cacheLimit { known = [:] }
        for (text, english) in zip(missing, results) { known[text] = english }
    }

    private func dropChangedLabels() {
        labels.removeAll { tracker.hasChanged(in: $0.source.box) }
    }

    private func showKnown(_ texts: [ScreenText]) {
        labels = texts.enumerated().compactMap { index, text in
            guard let english = known[text.text], Self.isWorthShowing(english, for: text.text) else { return nil }
            return Label(id: index, english: english, source: text)
        }
        // The window may have scrolled while it was being read.
        dropChangedLabels()
    }

    /// Names and words that are the same in English need no label.
    static func isWorthShowing(_ english: String, for original: String) -> Bool {
        func letters(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter(\.isLetter)
        }
        return !letters(english).isEmpty && letters(english) != letters(original)
    }
}
