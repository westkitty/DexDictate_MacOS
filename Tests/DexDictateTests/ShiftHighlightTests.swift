import XCTest
@testable import DexDictateKit

final class ShiftHighlightTrackerTests: XCTestCase {
    private func gesture(to end: CGPoint, shift: Bool = true, clicks: Int = 1) -> ShiftHighlightTracker.Gesture? {
        var tracker = ShiftHighlightTracker()
        tracker.mouseDown(at: .zero)
        return tracker.mouseUp(at: end, isShiftHeld: shift, clickCount: clicks)
    }

    func testDraggingOrDoubleClickingWithShiftIsAHighlight() {
        XCTAssertEqual(gesture(to: CGPoint(x: 60, y: 2)), .highlight)
        XCTAssertEqual(gesture(to: .zero, clicks: 2), .highlight)
    }

    func testASingleShiftClickIsOnlyAClick() {
        XCTAssertEqual(gesture(to: CGPoint(x: 1, y: 1)), .click)
    }

    func testNothingHappensWithoutShiftOrWithoutAPress() {
        XCTAssertNil(gesture(to: CGPoint(x: 60, y: 2), shift: false))
        var tracker = ShiftHighlightTracker()
        XCTAssertNil(tracker.mouseUp(at: .zero, isShiftHeld: true, clickCount: 1))
    }
}

@MainActor
final class ShiftHighlightTranslationTests: XCTestCase {
    override func setUp() async throws { TranslationPreferences.reset() }
    override func tearDown() async throws { TranslationPreferences.reset() }

    private var shown: [TranslationPresentation] = []

    private func makeController(accessible: String?, copied: String?) -> SelectionTranslationController {
        let service = TranslationService(translator: FakeTranslator())
        service.presenter = { [weak self] in self?.shown.append($0) }
        return SelectionTranslationController(service: service, reader: SelectedTextReader(
            isSensitive: { false }, accessibilitySelection: { accessible }, copySelection: { copied }
        ))
    }

    func testHighlightedTextIsTranslated() async {
        await makeController(accessible: nil, copied: "Hola").translateHighlight(allowingCopy: true)
        guard case .selection? = shown.last else { return XCTFail("Expected a translation") }
    }

    func testAPlainShiftClickNeverCopies() async {
        await makeController(accessible: nil, copied: "Hola").translateHighlight(allowingCopy: false)
        XCTAssertTrue(shown.isEmpty)
    }

    func testMissingTextIsSilentForShiftButReportedForTheHotkey() async {
        let controller = makeController(accessible: nil, copied: nil)
        await controller.translateHighlight(allowingCopy: true)
        XCTAssertTrue(shown.isEmpty)
        await controller.translateSelection()
        XCTAssertEqual(shown.count, 1)
    }

    func testShiftHighlightOnlyWorksWhileTheFeatureIsOn() {
        XCTAssertFalse(TranslationPreferences.isShiftHighlightEnabled)
        UserDefaults.standard.set(true, forKey: TranslationPreferences.selectionKey)
        XCTAssertTrue(TranslationPreferences.isShiftHighlightEnabled)
        UserDefaults.standard.set(false, forKey: TranslationPreferences.shiftHighlightKey)
        XCTAssertFalse(TranslationPreferences.isShiftHighlightEnabled)
    }
}
