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
    private static let attempts = 3

    public private(set) var labels: [Label] = [] {
        didSet { if labels != oldValue { onChange?(labels) } }
    }
    public var onChange: (([Label]) -> Void)?
    public var onFailure: ((String) -> Void)?
    /// Called once if reading is taking long. macOS prepares its text reader the first time an
    /// app uses it, which took 40 to 85 s in testing.
    public var onSlowStart: (() -> Void)?
    private let service: TranslationService
    private let reader: Reader
    /// Shortest time between two readings.
    private let rest: Duration
    private var tracker = ScreenChangeTracker()
    private var known: [String: String] = [:]
    private var reading: Task<Void, Never>?
    private var failures = 0
    private var hasRead = false
    private var lastReadAt: ContinuousClock.Instant?

    public convenience init() {
        self.init(service: .shared, reader: { try await ScreenTextReader.messages(in: $0, size: $1, languages: $2) })
    }

    init(service: TranslationService, rest: Duration = .milliseconds(800), reader: @escaping Reader) {
        self.service = service
        self.reader = reader
        self.rest = rest
    }

    /// Drops labels whose text has moved or changed, then starts reading if the window needs it.
    /// Reading runs on its own, so scrolling clears old labels at once. `isBusy` keeps it out of
    /// the way while the user is dictating.
    public func update(with image: CGImage, size: CGSize, isBusy: Bool) {
        guard let grid = ScreenGrid(image: image, size: size) else { return }
        tracker.add(grid)
        dropChangedLabels()
        guard !isBusy, reading == nil, tracker.needsReading else { return }
        if let lastReadAt, lastReadAt.duration(to: .now) < rest { return }
        tracker.markRead()
        reading = Task { [weak self] in
            let notice = self?.noticeIfSlow()
            await self?.read(image, size: size)
            notice?.cancel()
            guard !Task.isCancelled else { return }
            self?.lastReadAt = .now
            self?.reading = nil
        }
    }

    public func stop() {
        reading?.cancel()
        reading = nil
        tracker = ScreenChangeTracker()
        known = [:]
        labels = []
        failures = 0
    }

    private func noticeIfSlow() -> Task<Void, Never>? {
        guard !hasRead, failures == 0 else { return nil }
        return Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled, self?.hasRead == false { self?.onSlowStart?() }
        }
    }

    private func read(_ image: CGImage, size: CGSize) async {
        let languages = TranslationPreferences.languages
        do {
            let found = try await reader(image, size, languages).compactMap { text in
                ScreenText.foreignLanguage(of: text.text, among: languages).map { (text: text, language: $0) }
            }
            try Task.checkCancellation()
            hasRead = true
            failures = 0
            let texts = found.map(\.text)
            showKnown(texts)
            for (language, group) in Dictionary(grouping: found, by: \.language) {
                try await translate(group.map(\.text.text), from: language)
            }
            showKnown(texts)
        } catch {
            guard !Task.isCancelled else { return }
            failures += 1
            // Preparing the text reader failed once in testing and worked on the next try.
            if failures < Self.attempts, !(error is TranslationFailure) {
                tracker.markUnread()
            } else {
                onFailure?(error.localizedDescription)
            }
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
