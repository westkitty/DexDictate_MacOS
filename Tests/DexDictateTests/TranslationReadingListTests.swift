import XCTest
@testable import DexDictateKit

final class TranslationReadingListTests: XCTestCase {
    private func selection(_ text: String) -> TranslationPresentation {
        let timing = TranslationTiming(pair: .spanishToEnglish, characterCount: text.count, translationMs: 1, totalMs: 1)
        return .selection(original: "es", text: text, timing: timing, wasShortened: false)
    }

    func testTranslationsAddUpInOrder() {
        var list = TranslationReadingList()
        for text in ["one", "two", "two"] {
            list.add(.working)
            list.add(selection(text))
        }
        XCTAssertEqual(list.entries.map(\.text), ["one", "two", "two"])
        XCTAssertFalse(list.isWorking)
    }

    func testStillWorkingWhileASecondHighlightIsUnfinished() {
        var list = TranslationReadingList()
        list.add(.working)
        list.add(.working)
        list.add(selection("one"))
        XCTAssertTrue(list.isWorking)
    }

    func testAFailureKeepsEarlierTranslations() {
        var list = TranslationReadingList()
        list.add(.working)
        list.add(selection("one"))
        list.add(.working)
        list.add(.message("Translation took too long."))

        XCTAssertEqual(list.entries.map(\.text), ["one"])
        XCTAssertEqual(list.problem, "Translation took too long.")
        XCTAssertFalse(list.isWorking)
        list.clearProblem()
        XCTAssertNil(list.problem)
    }

    func testOldestEntriesGoFirstWhenTheListIsFull() {
        var list = TranslationReadingList()
        for number in 0...TranslationReadingList.entryLimit { list.add(selection("\(number)")) }
        XCTAssertEqual(list.entries.count, TranslationReadingList.entryLimit)
        XCTAssertEqual(list.entries.first?.text, "1")
    }
}
