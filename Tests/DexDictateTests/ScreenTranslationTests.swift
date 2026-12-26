import CoreGraphics
import XCTest
@testable import DexDictateKit

private func line(
    _ text: String, x: CGFloat = 20, y: CGFloat, width: CGFloat, height: CGFloat = 16, fontSize: CGFloat? = nil
) -> ScreenText {
    let box = CGRect(x: x, y: y, width: width, height: height)
    return ScreenText(text: text, box: box, lineHeight: height, fontSize: fontSize)
}

final class ScreenTextTests: XCTestCase {
    func testAWrappedMessageIsJoinedAndNamesStaySeparate() {
        let messages = ScreenText.messages(from: [
            line("Carlos", y: 0, width: 40, height: 12),
            line("Estuve trabajando todo el día y ahora estoy en", y: 16, width: 300),
            line("casa.", y: 38, width: 36, height: 9),
            line("Javier", y: 70, width: 36, height: 12),
            line("Hola", y: 86, width: 30),
            line("That sounds great, see you later!", y: 110, width: 210, height: 19),
            line("Luis", y: 136, width: 24, height: 12),
            line("nos vemos mañana en el centro", y: 160, width: 200),
            line("Marcos", y: 178, width: 40, height: 12)
        ])
        XCTAssertEqual(messages.map(\.text), [
            "Carlos", "Estuve trabajando todo el día y ahora estoy en casa.", "Javier", "Hola",
            "That sounds great, see you later!", "Luis", "nos vemos mañana en el centro", "Marcos"
        ])
        XCTAssertEqual(messages[1].box, CGRect(x: 20, y: 16, width: 300, height: 31))
    }

    /// The backup reader draws tighter boxes, which leaves bigger gaps between lines.
    func testAWrappedMessageIsJoinedInBackupReadings() {
        let messages = ScreenText.messages(from: [
            line("Estuve trabajando todo el", x: 17, y: 121, width: 284, height: 14),
            line("día y ahora estoy en casa.", x: 16, y: 138, width: 264, height: 14)
        ])
        XCTAssertEqual(messages.map(\.text), ["Estuve trabajando todo el día y ahora estoy en casa."])
    }

    /// Sizes measured from a web page, where lines sit much further apart than in a chat.
    func testAWebParagraphIsJoinedButLinksAreNot() {
        let messages = ScreenText.messages(from: [
            line("El café es una bebida que se obtiene mediante el", x: 264, y: 62, width: 348, height: 15),
            line("paso de agua caliente a través de los granos", x: 265, y: 89, width: 316, height: 15),
            line("(cafeto); es altamente estimulante", x: 264, y: 115, width: 250, height: 15),
            line("Cultivo y producción del café", x: 60, y: 62, width: 180, height: 14),
            line("Variedades del café", x: 60, y: 90, width: 121, height: 14)
        ])
        XCTAssertEqual(messages.map(\.text), [
            "El café es una bebida que se obtiene mediante el paso de agua caliente a través de los granos "
                + "(cafeto); es altamente estimulante",
            "Cultivo y producción del café", "Variedades del café"
        ])
        XCTAssertEqual(messages.map(\.isWrapped), [true, false, false])
    }

    /// Sizes measured from a menu and a chat.
    func testAWrappedMenuItemIsJoinedButAShortMessageIsNot() {
        let menu = ScreenText.messages(from: [
            line("Conservación y", x: 60, y: 291, width: 90, height: 14, fontSize: 13),
            line("almacenaje del café", x: 60, y: 307, width: 124, height: 11, fontSize: 13),
            line("fabricado", x: 60, y: 323, width: 58, height: 11, fontSize: 13),
            line("Propiedades gustativas", x: 60, y: 351, width: 144, height: 13, fontSize: 13)
        ])
        XCTAssertEqual(menu.map(\.text), ["Conservación y almacenaje del café fabricado", "Propiedades gustativas"])
        let chat = ScreenText.messages(from: [
            line("Javier Rodríguez", y: 332, width: 87, height: 10),
            line("hola", y: 347, width: 25, height: 10),
            line("me gusta mucho tu camisa azul", y: 372, width: 202, height: 14)
        ])
        XCTAssertEqual(chat.map(\.text), ["Javier Rodríguez", "hola", "me gusta mucho tu camisa azul"])
    }

    func testTheBetterOfTwoReadingsIsKept() {
        let first = [line("Pequ8ño", y: 0, width: 50), line("Grande", y: 30, width: 50)]
        let second = [
            line("Pequeño", y: 1, width: 50), line("Gr8nde", y: 30, width: 50), line("Claro", y: 60, width: 40)
        ]
        let best = ScreenText.best(of: first, second) { $0.filter(\.isNumber).count }
        XCTAssertEqual(best.map(\.text), ["Pequeño", "Grande", "Claro"])
    }

    func testSmallPicturesAreEnlargedForReading() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 100, height: 50, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let larger = ScreenTextReader.enlarged(image, toWidth: 300)
        XCTAssertEqual([larger.width, larger.height], [300, 150])
        XCTAssertEqual(ScreenTextReader.enlarged(image, toWidth: 80).width, 100)
    }

    func testOnlyForeignTextIsTranslated() {
        func language(_ text: String) -> String? { ScreenText.foreignLanguage(of: text, among: ["es"]) }
        XCTAssertEqual(language("Hola, ¿cómo estás hoy?"), "es")
        XCTAssertNil(language("That sounds great, see you later!"))
        XCTAssertNil(language("12:45"))
        XCTAssertNil(language("https://ejemplo.com/hola"))
        XCTAssertNil(language("es.wikipedia.org/wiki/Café"))
        XCTAssertEqual(language("Hola.muy bien, gracias"), "es")
    }

    func testVisionLanguagesIncludeEnglish() {
        let languages = ScreenTextReader.recognitionLanguages(
            for: ["es", "zh-TW", "xx"], supported: ["en-US", "es-ES", "zh-Hans", "zh-Hant"]
        )
        XCTAssertEqual(languages, ["es-ES", "zh-Hant", "en-US"])
    }
}

final class ScreenChangeTrackerTests: XCTestCase {
    /// `video` changes the first tile, `text` the last one.
    private func grid(video: UInt8 = 0, text: UInt8 = 0) -> ScreenGrid {
        ScreenGrid(columns: 3, rows: 1) { column, _ in column == 0 ? video : (column == 2 ? text : 0) }
    }

    private let textBox = CGRect(x: 90, y: 2, width: 20, height: 10)

    func testReadsOnceThenOnlyAfterTextChangesAndSettles() {
        var tracker = ScreenChangeTracker()
        tracker.add(grid())
        tracker.add(grid())
        XCTAssertTrue(tracker.needsReading, "First look")
        tracker.markRead()
        tracker.add(grid())
        XCTAssertFalse(tracker.needsReading)
        XCTAssertFalse(tracker.hasChanged(in: textBox))

        tracker.add(grid(text: 200))
        XCTAssertFalse(tracker.needsReading, "Still moving")
        XCTAssertTrue(tracker.hasChanged(in: textBox), "The old label goes at once")
        tracker.add(grid(text: 200))
        XCTAssertTrue(tracker.needsReading)
    }

    func testVideoNeitherTriggersReadingNorHidesText() {
        var tracker = ScreenChangeTracker()
        tracker.add(grid())
        tracker.markRead()
        for shade in [UInt8(50), 100, 150] {
            tracker.add(grid(video: shade))
            XCTAssertFalse(tracker.needsReading)
            XCTAssertFalse(tracker.hasChanged(in: textBox))
        }
    }
}

@MainActor
final class ScreenTranslatorTests: XCTestCase {
    private let translator = FakeTranslator()
    private let size = CGSize(width: 80, height: 40)
    private let hello = line("Hola, ¿cómo estás hoy?", x: 2, y: 2, width: 60)

    private func image(shade: CGFloat = 1) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(gray: shade, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        return try XCTUnwrap(context.makeImage())
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Timed out waiting")
    }

    private func look(_ sut: ScreenTranslator, shade: CGFloat = 1, isBusy: Bool = false) throws {
        sut.update(with: try image(shade: shade), size: size, isBusy: isBusy)
    }

    func testForeignTextGetsALabelThatGoesWhenTheWindowChanges() async throws {
        let found = [hello, line("See you later, my friend!", x: 2, y: 22, width: 60)]
        let sut = ScreenTranslator(
            service: TranslationService(translator: translator), rest: .zero,
            reader: { _, _, _ in found }, backup: { _, _, _ in found }
        )
        try look(sut)
        try look(sut)
        try await waitUntil { !sut.labels.isEmpty }
        XCTAssertEqual(sut.labels.map(\.english), ["es:Hola, ¿cómo estás hoy?"])

        try look(sut, shade: 0)
        XCTAssertTrue(sut.labels.isEmpty)
    }

    func testNothingIsReadWhileDictating() async throws {
        let text = hello
        let sut = ScreenTranslator(
            service: TranslationService(translator: translator), rest: .zero,
            reader: { _, _, _ in [text] }, backup: { _, _, _ in [] }
        )
        for _ in 0..<3 { try look(sut, isBusy: true) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(sut.labels.isEmpty)
        XCTAssertTrue(translator.requests.isEmpty)
    }

    func testTheBackupIsUsedUntilTheAccurateReaderIsReady() async throws {
        let rough = line("Holai, ¿cómo estás hoy?", x: 2, y: 2, width: 60), exact = hello
        let sut = ScreenTranslator(
            service: TranslationService(translator: translator), rest: .zero,
            reader: { _, _, _ in
                try await Task.sleep(for: .milliseconds(300))
                return [exact]
            },
            backup: { _, _, _ in [rough] }
        )
        try look(sut)
        try look(sut)
        try await waitUntil { sut.labels.first?.source == rough }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(sut.labels.first?.source, rough, "Labels stay until the window is read again")
        try look(sut)
        try await waitUntil { sut.labels.first?.source == exact }
    }

    func testTheBackupStaysWhenTheAccurateReaderIsStuck() async throws {
        let text = hello
        let sut = ScreenTranslator(
            service: TranslationService(translator: translator), rest: .zero,
            reader: { _, _, _ in throw CocoaError(.featureUnsupported) }, backup: { _, _, _ in [text] }
        )
        var notices = 0, failures: [String] = []
        sut.onReaderStuck = { notices += 1 }
        sut.onFailure = { failures.append($0) }
        for _ in 0..<8 {
            try look(sut)
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(sut.labels.map(\.source), [text])
        XCTAssertEqual(notices, 1)
        XCTAssertEqual(failures, [])
    }

    func testAClearMessageIsShownWhenNoReaderWorks() async throws {
        let sut = ScreenTranslator(
            service: TranslationService(translator: translator), rest: .zero,
            reader: { _, _, _ in throw CocoaError(.featureUnsupported) },
            backup: { _, _, _ in throw CocoaError(.featureUnsupported) }
        )
        var failures: [String] = []
        sut.onFailure = { failures.append($0) }
        for _ in 0..<8 where failures.isEmpty {
            try look(sut)
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(failures, [ScreenTextReader.NotReady().localizedDescription])
        XCTAssertTrue(failures[0].contains("Quit and reopen DexDictate"))
    }

    func testNamesAndSharedWordsGetNoLabel() {
        XCTAssertFalse(ScreenTranslator.isWorthShowing("Carlos", for: "Carlos"))
        XCTAssertFalse(ScreenTranslator.isWorthShowing("Jose!", for: "José"))
        XCTAssertTrue(ScreenTranslator.isWorthShowing("Hello", for: "Hola"))
    }
}

final class ScreenShortcutTests: XCTestCase {
    func testTheHotkeyOnlyWorksWhileTheFeatureIsOn() {
        let press = ShortcutPress(input: .key(0x0F), phase: .down, modifiers: 0xC0000)
        let trigger = AppSettings.UserShortcut.defaultMiddleMouse
        var shortcuts = TranslationShortcuts(trigger: trigger, speak: nil, selection: nil)
        XCTAssertNil(shortcuts.action(for: press))
        shortcuts.screen = TranslationPreferences.defaultScreenShortcut
        XCTAssertEqual(shortcuts.action(for: press), .screen)
        XCTAssertNil(TranslationShortcutPolicy.problem(
            with: TranslationPreferences.defaultScreenShortcut, for: .screen, trigger: trigger,
            taken: [.selection: TranslationPreferences.defaultSelectionShortcut]
        ))
    }
}
