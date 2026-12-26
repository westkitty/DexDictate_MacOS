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
    case needsDownload(TranslationPair), unsupportedPair(TranslationPair)
    case unsupportedOS, timedOut, emptyResult
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .needsDownload(let pair):
            return "\(TranslationLanguages.name(pair.otherLanguage)) isn't downloaded. Open DexDictate Settings → Translation."
        case .unsupportedPair(let pair):
            return "This Mac can't translate between English and \(TranslationLanguages.name(pair.otherLanguage))."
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

    init?(blocking readiness: TranslationReadiness, for pair: TranslationPair) {
        switch readiness {
        case .ready: return nil
        case .needsDownload: self = .needsDownload(pair)
        case .unsupportedPair: self = .unsupportedPair(pair)
        case .unsupportedOS: self = .unsupportedOS
        }
    }
}

/// Translates lines of text on this Mac. One result per input line, in the same order.
@MainActor
public protocol TextTranslating: AnyObject {
    /// Identifiers of every language this Mac can translate, English included.
    func supportedLanguages() async -> [String]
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
    /// Highlighted text, now in English. Added to a list that stays until closed.
    case selection(original: String, text: String, timing: TranslationTiming, wasShortened: Bool)
    /// What was just pasted. Closes by itself.
    case pasted(english: String, text: String, timing: TranslationTiming)
    /// Still speaking. `translation` trails the English and is empty at first.
    case live(english: String, translation: String, pair: TranslationPair)
    /// The recording is over. A result, if there is one, follows straight away.
    case liveEnded
    case message(String)
}

/// Every feature is off until the user turns it on. Read from the event tap, so these are
/// plain `UserDefaults` lookups rather than a main-actor settings object.
public enum TranslationPreferences {
    public static let speakKey = "translationSpeakSpanishEnabled"
    public static let selectionKey = "translationSelectionEnabled"
    public static let shiftHighlightKey = "translationShiftHighlight"
    public static let languagesKey = "translationLanguages"
    public static let speakLanguageKey = "translationSpeakLanguage"
    public static let speakShortcutKey = "translationSpeakShortcut"
    public static let selectionShortcutKey = "translationSelectionShortcut"
    public static let screenKey = "translationScreenEnabled"
    public static let screenShortcutKey = "translationScreenShortcut"

    /// ⌃⌥T
    public static let defaultSelectionShortcut = AppSettings.UserShortcut(
        keyCode: 0x11, mouseButton: nil, modifiers: 0xC0000, displayString: "Ctrl+Opt+T"
    )

    /// ⌃⌥R
    public static let defaultScreenShortcut = AppSettings.UserShortcut(
        keyCode: 0x0F, mouseButton: nil, modifiers: 0xC0000, displayString: "Ctrl+Opt+R"
    )

    public static var isScreenEnabled: Bool { UserDefaults.standard.bool(forKey: screenKey) }

    public static var screenShortcut: AppSettings.UserShortcut {
        decode(UserDefaults.standard.data(forKey: screenShortcutKey)) ?? defaultScreenShortcut
    }

    static var isSpeakEnabled: Bool { UserDefaults.standard.bool(forKey: speakKey) }
    static var isSelectionEnabled: Bool { UserDefaults.standard.bool(forKey: selectionKey) }

    /// On unless switched off, but only while Highlight → English itself is on.
    public static var isShiftHighlightEnabled: Bool {
        isSelectionEnabled && (UserDefaults.standard.object(forKey: shiftHighlightKey) as? Bool ?? true)
    }

    static var languages: [String] {
        TranslationLanguages.parse(UserDefaults.standard.string(forKey: languagesKey) ?? "")
    }

    static var speakLanguage: String {
        TranslationLanguages.speakLanguage(
            chosen: UserDefaults.standard.string(forKey: speakLanguageKey) ?? "", among: languages
        )
    }

    static var speakPair: TranslationPair { .speaking(into: speakLanguage) }

    /// `nil` means ⇧ + the dictation trigger, which follows the trigger if it changes.
    static var speakShortcut: AppSettings.UserShortcut? {
        decode(UserDefaults.standard.data(forKey: speakShortcutKey))
    }

    static var selectionShortcut: AppSettings.UserShortcut {
        decode(UserDefaults.standard.data(forKey: selectionShortcutKey)) ?? defaultSelectionShortcut
    }

    /// Shared with the Settings page, which observes the raw stored data.
    public static func decode(_ data: Data?) -> AppSettings.UserShortcut? {
        data.flatMap { try? JSONDecoder().decode(AppSettings.UserShortcut.self, from: $0) }
    }

    public static func encode(_ shortcut: AppSettings.UserShortcut) -> Data {
        (try? JSONEncoder().encode(shortcut)) ?? Data()
    }

    static func reset() {
        for key in [
            speakKey, selectionKey, shiftHighlightKey, languagesKey, speakLanguageKey, speakShortcutKey, selectionShortcutKey,
            screenKey, screenShortcutKey
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}
