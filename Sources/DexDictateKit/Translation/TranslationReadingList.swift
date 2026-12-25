import Foundation

/// The running list of highlighted text that was translated, oldest first. Kept in memory only
/// and emptied when the panel is closed.
public struct TranslationReadingList: Equatable {
    public struct Entry: Identifiable, Equatable {
        public let id = UUID()
        public let original: String
        public let text: String
        public let timing: TranslationTiming
        public let wasShortened: Bool
    }

    static let entryLimit = 100

    public private(set) var entries: [Entry] = []
    /// Why the last highlight couldn't be translated.
    public private(set) var problem: String?
    private var pending = 0

    public var isWorking: Bool { pending > 0 }

    public init() {}

    public mutating func add(_ presentation: TranslationPresentation) {
        problem = nil
        switch presentation {
        case .working:
            pending += 1
        case .selection(let original, let text, let timing, let wasShortened):
            pending = max(0, pending - 1)
            entries.append(Entry(original: original, text: text, timing: timing, wasShortened: wasShortened))
            entries = Array(entries.suffix(Self.entryLimit))
        case .message(let message):
            pending = max(0, pending - 1)
            problem = message
        case .pasted, .live, .liveEnded:
            break
        }
    }

    public mutating func clearProblem() { problem = nil }
}
