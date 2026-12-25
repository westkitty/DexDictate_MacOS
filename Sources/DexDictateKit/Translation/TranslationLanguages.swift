import Foundation
import NaturalLanguage

/// The languages the user has added, as identifiers such as "es" or "zh-TW". English is always
/// the other side of the pair, so it is never in the list.
public enum TranslationLanguages {
    public static let fallback = "es"

    /// Reads the comma-separated list kept in Settings. Never empty.
    public static func parse(_ stored: String) -> [String] {
        var seen = Set<String>()
        let languages = stored.split(separator: ",").map(String.init).filter { seen.insert($0).inserted }
        return languages.isEmpty ? [fallback] : languages
    }

    public static func store(_ languages: [String]) -> String {
        languages.joined(separator: ",")
    }

    /// The language to speak into. Falls back if the chosen one was removed.
    public static func speakLanguage(chosen: String, among languages: [String]) -> String {
        languages.contains(chosen) ? chosen : (languages.first ?? fallback)
    }

    public static func isEnglish(_ identifier: String) -> Bool {
        Locale.Language(identifier: identifier).languageCode == .english
    }

    /// "Spanish", "French", "Chinese, Traditional"…
    public static func name(_ identifier: String, locale: Locale = .current) -> String {
        let language = Locale.Language(identifier: identifier)
        guard let code = language.languageCode?.identifier else { return identifier }
        // Two kinds of Chinese are offered, so the script has to be part of the name.
        let name = code == "zh"
            ? locale.localizedString(forIdentifier: recognizerLanguage(identifier).rawValue)
            : locale.localizedString(forLanguageCode: code)
        return name ?? identifier
    }

    /// Which added language `text` is written in. Very short text can fit several languages, so
    /// the one the user speaks into is slightly favoured.
    static func detect(_ text: String, among languages: [String], favouring favourite: String) -> String {
        guard languages.count > 1 else { return languages.first ?? favourite }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = languages.map(recognizerLanguage)
        recognizer.languageHints = Dictionary(
            languages.map { (recognizerLanguage($0), $0 == favourite ? 0.6 : 0.4) },
            uniquingKeysWith: max
        )
        recognizer.processString(text)
        guard let detected = recognizer.dominantLanguage else { return favourite }
        return languages.first { recognizerLanguage($0) == detected } ?? favourite
    }

    private static func recognizerLanguage(_ identifier: String) -> NLLanguage {
        let language = Locale.Language(identifier: identifier)
        let code = language.languageCode?.identifier ?? identifier
        guard code == "zh" else { return NLLanguage(rawValue: code) }
        let isTraditional = language.maximalIdentifier.contains("Hant")
        return isTraditional ? .traditionalChinese : .simplifiedChinese
    }
}

public extension TranslationPair {
    static func speaking(into language: String) -> Self { Self(source: "en", target: language) }
    static func reading(_ language: String) -> Self { Self(source: language, target: "en") }

    /// The side that isn't English.
    var otherLanguage: String { TranslationLanguages.isEnglish(source) ? target : source }
    var targetName: String { TranslationLanguages.name(target) }
}
