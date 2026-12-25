import CoreGraphics
import Foundation

/// What a recording should become once it has been transcribed.
public enum DictationOutputMode: Equatable, Sendable {
    case dictate
    case translate(TranslationPair)
}

public struct TranslationPair: Hashable, Sendable {
    public let source: String
    public let target: String

    public static let englishToSpanish = Self(source: "en", target: "es")
    public static let spanishToEnglish = Self(source: "es", target: "en")
}

public enum TranslationReadiness: Equatable, Sendable {
    case ready, needsDownload, unsupportedPair, unsupportedOS
}

public enum TranslationFailure: LocalizedError, Equatable {
    case needsDownload, unsupportedPair, unsupportedOS, timedOut, emptyResult
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .needsDownload:
            return "Spanish isn't downloaded. Open DexDictate Settings → Translation."
        case .unsupportedPair:
            return "This Mac can't translate between English and Spanish."
        case .unsupportedOS:
            return "Translation needs macOS 26 or later."
        case .timedOut:
            return "Translation took too long."
        case .emptyResult:
            return "Translation came back empty."
        case .failed(let detail):
            return "Translation failed: \(detail)"
        }
    }

    init?(blocking readiness: TranslationReadiness) {
        switch readiness {
        case .ready: return nil
        case .needsDownload: self = .needsDownload
        case .unsupportedPair: self = .unsupportedPair
        case .unsupportedOS: self = .unsupportedOS
        }
    }
}

/// Translates lines of text on this Mac. One result per input line, in the same order.
@MainActor
public protocol TextTranslating: AnyObject {
    func readiness(for pair: TranslationPair) async -> TranslationReadiness
    /// Loads the model early so the first real translation doesn't pay for it.
    func warmUp(_ pair: TranslationPair)
    func translate(_ lines: [String], using pair: TranslationPair) async throws -> [String]
    /// Drops anything still running for `pair` after it missed its deadline.
    func abandon(_ pair: TranslationPair)
}

public struct TranslationTiming: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let date = Date()
    public let pair: TranslationPair
    public let characterCount: Int
    /// Time spent in the translator only.
    public let translationMs: Int
    /// Time since the user finished their part (stopped speaking, or pressed the shortcut).
    public let totalMs: Int?

    public var summary: String {
        let translation = "Translated in \(Self.seconds(translationMs))"
        guard let totalMs else { return translation }
        return "\(translation) · \(Self.seconds(totalMs)) in total"
    }

    private static func seconds(_ milliseconds: Int) -> String {
        String(format: "%.2f s", Double(milliseconds) / 1000)
    }
}

public struct TranslationOutcome: Equatable, Sendable {
    public let text: String
    public let timing: TranslationTiming
}

/// What the small translation panel should show.
public enum TranslationPresentation: Equatable {
    case working
    case english(text: String, timing: TranslationTiming, wasShortened: Bool)
    case spanish(text: String, timing: TranslationTiming)
    case message(String)
}

/// Both switches are off until the user turns them on. Read from the event tap, so these are
/// plain `UserDefaults` lookups rather than a main-actor settings object.
public enum TranslationPreferences {
    public static let speakKey = "translationSpeakSpanishEnabled"
    public static let selectionKey = "translationSelectionEnabled"

    static var isSpeakEnabled: Bool { UserDefaults.standard.bool(forKey: speakKey) }
    static var isSelectionEnabled: Bool { UserDefaults.standard.bool(forKey: selectionKey) }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: speakKey)
        UserDefaults.standard.removeObject(forKey: selectionKey)
    }
}

/// Pure shortcut decisions, kept out of the event tap so they can be tested.
public enum TranslationShortcutPolicy {
    enum SelectionDisposition: Equatable {
        case notMatched, consume, translate
    }

    /// Virtual key code for "T"; the Translate Selection shortcut is ⌃⌥T.
    static let selectionKeyCode: Int64 = 0x11
    private static let selectionModifiers = CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
    private static let relevantModifiers = selectionModifiers
        | CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue

    /// ⇧ can only mean "translate" when it isn't already part of the dictation trigger.
    public static func triggerAlreadyUsesShift(_ trigger: AppSettings.UserShortcut) -> Bool {
        trigger.modifiers & CGEventFlags.maskShift.rawValue != 0
    }

    static func outputMode(
        trigger: AppSettings.UserShortcut,
        heldModifiers: UInt64,
        isEnabled: Bool
    ) -> DictationOutputMode {
        guard isEnabled, !triggerAlreadyUsesShift(trigger),
              heldModifiers & CGEventFlags.maskShift.rawValue != 0 else { return .dictate }
        return .translate(.englishToSpanish)
    }

    static func selectionDisposition(
        input: UndoShortcutEventInput,
        trigger: AppSettings.UserShortcut,
        isEnabled: Bool
    ) -> SelectionDisposition {
        guard isEnabled, input.type == .keyDown, input.keyCode == selectionKeyCode,
              input.modifiers & relevantModifiers == selectionModifiers else { return .notMatched }
        // The dictation trigger always wins if the user chose an overlapping one.
        if let triggerKey = trigger.keyCode, Int64(triggerKey) == selectionKeyCode,
           TriggerShortcutConflictChecker.modifiersMatch(required: trigger.modifiers, held: input.modifiers) {
            return .notMatched
        }
        return input.isAutorepeat ? .consume : .translate
    }
}
