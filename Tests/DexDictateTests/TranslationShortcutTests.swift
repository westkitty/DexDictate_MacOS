import CoreGraphics
import XCTest
@testable import DexDictateKit

private let shift = CGEventFlags.maskShift.rawValue
private let option = CGEventFlags.maskAlternate.rawValue
private let controlOption = CGEventFlags.maskControl.rawValue | option
private let middleMouse = AppSettings.UserShortcut.defaultMiddleMouse

private func key(_ code: UInt16, _ modifiers: UInt64 = 0) -> AppSettings.UserShortcut {
    AppSettings.UserShortcut(keyCode: code, mouseButton: nil, modifiers: modifiers, displayString: "Test")
}

private func mouse(_ button: Int, _ modifiers: UInt64 = 0) -> AppSettings.UserShortcut {
    AppSettings.UserShortcut(keyCode: nil, mouseButton: button, modifiers: modifiers, displayString: "Test")
}

final class TranslationShortcutMatchingTests: XCTestCase {
    func testShiftPlusTriggerChoosesTranslationOnlyWhenEnabled() {
        func mode(_ held: UInt64, enabled: Bool) -> DictationOutputMode {
            TranslationShortcutPolicy.outputMode(trigger: middleMouse, heldModifiers: held, isEnabled: enabled)
        }
        XCTAssertEqual(mode(shift, enabled: true), .translate(.englishToSpanish))
        XCTAssertEqual(mode(0, enabled: true), .dictate)
        XCTAssertEqual(mode(shift, enabled: false), .dictate)
    }

    func testATriggerThatAlreadyUsesShiftKeepsDictating() {
        let mode = TranslationShortcutPolicy.outputMode(
            trigger: key(0x31, shift), heldModifiers: shift, isEnabled: true
        )
        XCTAssertEqual(mode, .dictate)
    }

    func testDefaultSelectionShortcutIsExactlyControlOptionT() {
        let shortcuts = TranslationShortcuts(
            trigger: middleMouse, speak: nil, selection: TranslationPreferences.defaultSelectionShortcut
        )
        func action(_ modifiers: UInt64) -> TranslationShortcutAction? {
            shortcuts.action(for: ShortcutPress(input: .key(0x11), phase: .down, modifiers: modifiers))
        }
        XCTAssertEqual(action(controlOption), .selection)
        XCTAssertNil(action(controlOption | shift))
        XCTAssertNil(action(0))
    }

    func testOptionMiddleMouseTranslatesWhilePlainMiddleMouseStillDictates() {
        let shortcuts = TranslationShortcuts(trigger: middleMouse, speak: mouse(2, option), selection: nil)
        func action(_ modifiers: UInt64) -> TranslationShortcutAction? {
            shortcuts.action(for: ShortcutPress(input: .mouseButton(2), phase: .down, modifiers: modifiers))
        }
        XCTAssertEqual(action(option), .speak)
        XCTAssertNil(action(0))
    }

    func testLeftAndRightModifierKeysBothWork() {
        // The recorder stores which side was pressed (0x20 = left Option, 0x40 = right Option).
        let shortcuts = TranslationShortcuts(trigger: middleMouse, speak: key(0x60, option | 0x20), selection: nil)
        let rightOption = ShortcutPress(input: .key(0x60), phase: .down, modifiers: option | 0x40)
        XCTAssertEqual(shortcuts.action(for: rightOption), .speak)
    }

    func testDictationWinsIfTheTriggerIsLaterSetToTheSameShortcut() {
        let shared = key(0x60)
        let shortcuts = TranslationShortcuts(trigger: shared, speak: shared, selection: nil)
        XCTAssertNil(shortcuts.action(for: ShortcutPress(input: .key(0x60), phase: .down, modifiers: 0)))
    }

    func testNothingMatchesWhileBothFeaturesAreOff() {
        let off = TranslationShortcuts(trigger: middleMouse, speak: nil, selection: nil)
        XCTAssertNil(off.action(for: ShortcutPress(input: .key(0x11), phase: .down, modifiers: controlOption)))
    }
}

final class TranslationShortcutTrackerTests: XCTestCase {
    private let shortcuts = TranslationShortcuts(trigger: middleMouse, speak: mouse(2, option), selection: key(0x60))

    func testReleasingTheModifierFirstStillEndsTheHold() {
        var tracker = TranslationShortcutTracker()
        let down = ShortcutPress(input: .mouseButton(2), phase: .down, modifiers: option)
        let upWithoutOption = ShortcutPress(input: .mouseButton(2), phase: .released, modifiers: 0)

        XCTAssertEqual(tracker.handle(down, shortcuts: shortcuts), .began(.speak))
        XCTAssertEqual(tracker.handle(upWithoutOption, shortcuts: shortcuts), .ended(.speak))
        XCTAssertEqual(tracker.handle(upWithoutOption, shortcuts: shortcuts), .notMatched)
    }

    func testHoldingAKeyTriggersOnce() {
        var tracker = TranslationShortcutTracker()
        let press = { ShortcutPress(input: .key(0x60), phase: $0, modifiers: 0) }

        XCTAssertEqual(tracker.handle(press(.down), shortcuts: shortcuts), .began(.selection))
        XCTAssertEqual(tracker.handle(press(.autorepeat), shortcuts: shortcuts), .consumed)
        XCTAssertEqual(tracker.handle(press(.released), shortcuts: shortcuts), .ended(.selection))
    }

    func testAMissedReleaseDoesNotBlockTheNextPress() {
        var tracker = TranslationShortcutTracker()
        let down = ShortcutPress(input: .key(0x60), phase: .down, modifiers: 0)
        XCTAssertEqual(tracker.handle(down, shortcuts: shortcuts), .began(.selection))
        XCTAssertEqual(tracker.handle(down, shortcuts: shortcuts), .began(.selection))
    }
}

final class TranslationShortcutProblemTests: XCTestCase {
    private func problem(
        _ shortcut: AppSettings.UserShortcut,
        other: AppSettings.UserShortcut = TranslationPreferences.defaultSelectionShortcut
    ) -> String? {
        TranslationShortcutPolicy.problem(with: shortcut, for: .speak, trigger: middleMouse, taken: [.selection: other])
    }

    func testUsableShortcutsAreAccepted() {
        XCTAssertNil(problem(key(0x60)), "F5 alone")
        XCTAssertNil(problem(key(0x01, controlOption)), "Control-Option-S")
        XCTAssertNil(problem(mouse(3)), "Side button")
        XCTAssertNil(problem(mouse(2, option)), "Option + middle button")
        XCTAssertNil(problem(TranslationShortcutPolicy.shiftedTrigger(middleMouse)))
    }

    func testUnsafeOrDuplicateShortcutsAreRefused() {
        let command = CGEventFlags.maskCommand.rawValue
        XCTAssertNotNil(problem(mouse(0)), "Left click")
        XCTAssertNotNil(problem(mouse(1)), "Right click")
        XCTAssertNotNil(problem(key(0x01)), "S would fire while typing")
        XCTAssertNotNil(problem(key(0x01, shift)), "Capital S would fire while typing")
        XCTAssertNotNil(problem(middleMouse), "The dictation trigger")
        XCTAssertNotNil(problem(key(0x11, controlOption)), "The other translation shortcut")
        XCTAssertNotNil(problem(key(0x08, command)), "Copy")
        XCTAssertNotNil(problem(key(0x09, command)), "Paste")
        XCTAssertNotNil(problem(key(0x31, command)), "Spotlight")
        XCTAssertNotNil(problem(key(0x06, command | controlOption)), "Undo Last Dictation")
    }
}

@MainActor
final class ShortcutCaptureGateTests: XCTestCase {
    func testGateClosesByItselfAndOnlyAppliesInFront() {
        defer { ShortcutCaptureGate.close() }
        XCTAssertFalse(ShortcutCaptureGate.isOpen(isAppActive: true))

        ShortcutCaptureGate.open()
        XCTAssertTrue(ShortcutCaptureGate.isOpen(isAppActive: true))
        XCTAssertFalse(ShortcutCaptureGate.isOpen(isAppActive: false))
        let afterLimit = Date().addingTimeInterval(ShortcutCaptureGate.timeLimit + 1)
        XCTAssertFalse(ShortcutCaptureGate.isOpen(now: afterLimit, isAppActive: true))

        ShortcutCaptureGate.close()
        XCTAssertFalse(ShortcutCaptureGate.isOpen(isAppActive: true))
    }
}
