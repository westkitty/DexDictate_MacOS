import XCTest
@testable import DexDictateKit

@MainActor
final class TranslationLanguageTests: XCTestCase {
    override func setUp() async throws { TranslationPreferences.reset() }
    override func tearDown() async throws { TranslationPreferences.reset() }

    private func useLanguages(_ languages: [String], speakInto: String) {
        UserDefaults.standard.set(TranslationLanguages.store(languages), forKey: TranslationPreferences.languagesKey)
        UserDefaults.standard.set(speakInto, forKey: TranslationPreferences.speakLanguageKey)
    }

    func testSpanishIsTheOnlyLanguageUntilMoreAreAdded() {
        XCTAssertEqual(TranslationPreferences.languages, ["es"])
        XCTAssertEqual(TranslationPreferences.speakPair, .englishToSpanish)
    }

    func testRemovingTheSpokenLanguageFallsBackToOneThatIsLeft() {
        useLanguages(["fr", "de"], speakInto: "es")
        XCTAssertEqual(TranslationPreferences.speakLanguage, "fr")
    }

    func testStoredListIgnoresDuplicatesAndIsNeverEmpty() {
        XCTAssertEqual(TranslationLanguages.parse("es,fr,es"), ["es", "fr"])
        XCTAssertEqual(TranslationLanguages.parse(""), ["es"])
    }

    func testTheHotkeyTranslatesIntoTheChosenLanguage() {
        useLanguages(["es", "fr"], speakInto: "fr")
        let mode = TranslationShortcutPolicy.outputMode(
            trigger: .defaultMiddleMouse, heldModifiers: CGEventFlags.maskShift.rawValue, isEnabled: true
        )
        XCTAssertEqual(mode, .translate(.speaking(into: "fr")))
    }

    func testEnglishIsNeverOfferedAsALanguageToAdd() async {
        let service = TranslationService(translator: FakeTranslator())
        await service.loadSupportedLanguages()
        XCTAssertEqual(service.supportedLanguages, ["es", "fr"])
    }

    func testEveryAddedLanguageIsCheckedInBothDirections() async {
        useLanguages(["es", "fr"], speakInto: "es")
        let service = TranslationService(translator: FakeTranslator())
        XCTAssertNil(service.readiness(of: "fr"))
        await service.refreshReadiness()
        XCTAssertEqual(service.readiness(of: "fr"), .ready)
        XCTAssertNil(service.readiness(of: "de"), "Languages that weren't added aren't checked")
    }

    func testAMissingLanguageIsNamedInTheMessage() {
        let message = TranslationFailure.needsDownload(.speaking(into: "fr")).localizedDescription
        XCTAssertTrue(message.contains(TranslationLanguages.name("fr")), message)
    }

    func testBothKindsOfChineseHaveDifferentNames() {
        XCTAssertNotEqual(TranslationLanguages.name("zh"), TranslationLanguages.name("zh-TW"))
    }

    func testDetectionPicksAmongAddedLanguagesOnly() {
        let french = "Bonjour, comment vas-tu aujourd'hui ? J'espère que tout va bien."
        let spanish = "Hola, ¿cómo estás hoy? Espero que todo vaya muy bien."
        XCTAssertEqual(TranslationLanguages.detect(french, among: ["es", "fr", "de"], favouring: "es"), "fr")
        XCTAssertEqual(TranslationLanguages.detect(spanish, among: ["es", "fr", "de"], favouring: "fr"), "es")
        XCTAssertEqual(TranslationLanguages.detect(french, among: ["es"], favouring: "es"), "es")
        XCTAssertEqual(TranslationLanguages.detect("你好，今天過得怎麼樣？", among: ["es", "zh-TW"], favouring: "es"), "zh-TW")
    }

    func testHighlightedTextIsTranslatedFromTheLanguageItIsWrittenIn() async {
        useLanguages(["es", "fr"], speakInto: "es")
        let translator = FakeTranslator()
        let controller = SelectionTranslationController(
            service: TranslationService(translator: translator),
            reader: SelectedTextReader(
                isSensitive: { false },
                accessibilitySelection: { "Bonjour, comment vas-tu aujourd'hui ? J'espère que tout va bien." },
                copySelection: { nil }
            )
        )
        await controller.translateSelection()
        XCTAssertEqual(translator.pairs, [.reading("fr")])
    }
}
