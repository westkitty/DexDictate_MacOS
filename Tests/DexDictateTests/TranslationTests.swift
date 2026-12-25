import AppKit
import CoreGraphics
import XCTest
@testable import DexDictateKit

@MainActor
final class FakeTranslator: TextTranslating {
    var isReady = TranslationReadiness.ready
    var respond: ([String]) async throws -> [String] = { $0.map { "es:\($0)" } }
    private(set) var requests: [[String]] = []
    private(set) var abandonedPairs: [TranslationPair] = []

    func readiness(for pair: TranslationPair) async -> TranslationReadiness { isReady }
    func warmUp(_ pair: TranslationPair) {}
    func abandon(_ pair: TranslationPair) { abandonedPairs.append(pair) }
    func translate(_ lines: [String], using pair: TranslationPair) async throws -> [String] {
        requests.append(lines)
        return try await respond(lines)
    }
}

@MainActor
final class TranslationServiceTests: XCTestCase {
    func testLineBreaksSurviveAndBlankLinesAreNotTranslated() async throws {
        let translator = FakeTranslator()
        let service = TranslationService(translator: translator)

        let outcome = try await service.translate("one\n\ntwo", using: .englishToSpanish)

        XCTAssertEqual(outcome.text, "es:one\n\nes:two")
        XCTAssertEqual(translator.requests, [["one", "two"]])
        XCTAssertEqual(service.recentTimings, [outcome.timing])
    }

    func testEmptyTranslationIsAnError() async {
        let translator = FakeTranslator()
        translator.respond = { $0.map { _ in " " } }
        await assertFailure(.emptyResult, from: TranslationService(translator: translator))
    }

    func testATranslatorThatNeverAnswersTimesOut() async {
        let translator = FakeTranslator()
        translator.respond = { lines in
            try await Task.sleep(for: .seconds(5))
            return lines
        }
        let service = TranslationService(translator: translator, timeLimit: .milliseconds(50))

        await assertFailure(.timedOut, from: service)
        XCTAssertEqual(translator.abandonedPairs, [.englishToSpanish])
    }

    func testMissingLanguageBlocksLaterRequests() async {
        let translator = FakeTranslator()
        translator.isReady = .needsDownload
        let service = TranslationService(translator: translator)
        XCTAssertNil(service.blockingFailure(for: .englishToSpanish), "Nothing is known before the first check")

        await service.refreshReadiness()

        XCTAssertEqual(service.blockingFailure(for: .englishToSpanish), .needsDownload)
    }

    private func assertFailure(_ expected: TranslationFailure, from service: TranslationService) async {
        do {
            _ = try await service.translate("hello", using: .englishToSpanish)
            XCTFail("Expected \(expected)")
        } catch {
            XCTAssertEqual(error as? TranslationFailure, expected)
        }
        XCTAssertTrue(service.recentTimings.isEmpty)
    }
}

final class TranslationShortcutPolicyTests: XCTestCase {
    private let shift = CGEventFlags.maskShift.rawValue
    private let controlOption = CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
    private let mouse = AppSettings.UserShortcut.defaultMiddleMouse

    private func trigger(key: UInt16, modifiers: UInt64) -> AppSettings.UserShortcut {
        AppSettings.UserShortcut(keyCode: key, mouseButton: nil, modifiers: modifiers, displayString: "Test")
    }

    func testShiftChoosesTranslationOnlyWhenEnabled() {
        func mode(_ held: UInt64, enabled: Bool) -> DictationOutputMode {
            TranslationShortcutPolicy.outputMode(trigger: mouse, heldModifiers: held, isEnabled: enabled)
        }
        XCTAssertEqual(mode(shift, enabled: true), .translate(.englishToSpanish))
        XCTAssertEqual(mode(0, enabled: true), .dictate)
        XCTAssertEqual(mode(shift, enabled: false), .dictate)
    }

    func testATriggerThatAlreadyUsesShiftKeepsDictating() {
        let mode = TranslationShortcutPolicy.outputMode(
            trigger: trigger(key: 0x31, modifiers: shift), heldModifiers: shift, isEnabled: true
        )
        XCTAssertEqual(mode, .dictate)
    }

    func testSelectionShortcutNeedsExactlyControlOptionT() {
        XCTAssertEqual(disposition(controlOption), .translate)
        XCTAssertEqual(disposition(controlOption, isAutorepeat: true), .consume)
        XCTAssertEqual(disposition(controlOption | shift), .notMatched)
        XCTAssertEqual(disposition(0), .notMatched)
        XCTAssertEqual(disposition(controlOption, isEnabled: false), .notMatched)
    }

    func testDictationTriggerWinsOverTheSelectionShortcut() {
        XCTAssertEqual(disposition(controlOption, trigger: trigger(key: 0x11, modifiers: controlOption)), .notMatched)
    }

    private func disposition(
        _ modifiers: UInt64,
        isAutorepeat: Bool = false,
        isEnabled: Bool = true,
        trigger: AppSettings.UserShortcut = .defaultMiddleMouse
    ) -> TranslationShortcutPolicy.SelectionDisposition {
        TranslationShortcutPolicy.selectionDisposition(
            input: UndoShortcutEventInput(
                type: .keyDown, keyCode: 0x11, modifiers: modifiers, isAutorepeat: isAutorepeat
            ),
            trigger: trigger,
            isEnabled: isEnabled
        )
    }
}

/// Drives the real engine from the moment speech has been transcribed, with a recording output.
@MainActor
final class SpeakToSpanishTests: XCTestCase {
    private final class RecordingOutput: OutputCoordinating {
        var delivered: [String] = []

        // swiftlint:disable:next function_parameter_count
        func deliver(
            text: String,
            autoPaste: Bool,
            protectSensitiveContexts: Bool,
            insertionMode: InsertionModeOverride,
            targetApplication: OutputTargetApplication?,
            completion: @escaping (OutputDeliveryDecision) -> Void
        ) -> OutputDeliveryDecision {
            delivered.append(text)
            return OutputDeliveryDecision(delivery: .savedOnly)
        }
    }

    private let output = RecordingOutput()
    private let translator = FakeTranslator()
    private var shown: [TranslationPresentation] = []

    private func makeTranscribingEngine(mode: DictationOutputMode) -> TranscriptionEngine {
        let engine = TranscriptionEngine(outputCoordinator: output)
        engine.translationService = TranslationService(translator: translator, timeLimit: .seconds(2))
        engine.translationService.presenter = { [weak self] in self?.shown.append($0) }
        engine.applyLifecycle(.startSystemRequested, context: "test")
        engine.applyLifecycle(.inputMonitorActivated, context: "test")
        engine.applyLifecycle(.transcriptionStarted, context: "test")
        XCTAssertEqual(engine.state, .transcribing)
        engine.currentOutputMode = mode
        return engine
    }

    private func finish(_ engine: TranscriptionEngine, _ text: String) {
        engine.finalizeTranscription(text, isAccuracyRetry: false, sourceHistoryItemID: nil)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Timed out waiting")
    }

    func testPlainDictationNeverUsesTheTranslator() {
        let engine = makeTranscribingEngine(mode: .dictate)
        finish(engine, "Hello there")

        XCTAssertEqual(output.delivered, ["Hello there"], "Delivered immediately, as before")
        XCTAssertEqual(engine.state, .ready)
        XCTAssertTrue(translator.requests.isEmpty)
        XCTAssertNil(engine.history.items.first?.originalText)
        XCTAssertTrue(shown.isEmpty)
    }

    func testTranslationDeliversOnlySpanishAndKeepsTheEnglish() async throws {
        let engine = makeTranscribingEngine(mode: .translate(.englishToSpanish))
        finish(engine, "Hello there")
        XCTAssertTrue(output.delivered.isEmpty, "Nothing may be pasted before the Spanish is ready")

        try await waitUntil { engine.state == .ready }

        XCTAssertEqual(output.delivered, ["es:Hello there"])
        XCTAssertEqual(engine.history.items.first?.text, "es:Hello there")
        XCTAssertEqual(engine.history.items.first?.originalText, "Hello there")
        try await waitUntil { !shown.isEmpty }
        guard case .spanish(let text, _)? = shown.first else { return XCTFail("Expected the Spanish and its timing") }
        XCTAssertEqual(text, "es:Hello there")
    }

    func testFailedTranslationPastesNothingAndKeepsTheEnglish() async throws {
        translator.respond = { _ in throw TranslationFailure.failed("test") }
        let before = NSPasteboard.general.changeCount
        let engine = makeTranscribingEngine(mode: .translate(.englishToSpanish))
        finish(engine, "Hello there")

        try await waitUntil { engine.state == .ready }

        XCTAssertTrue(output.delivered.isEmpty)
        XCTAssertEqual(NSPasteboard.general.changeCount, before)
        XCTAssertEqual(engine.history.items.map(\.text), ["Hello there"])
    }

    func testStoppingWhileTranslatingDropsTheLateResult() async throws {
        translator.respond = { lines in
            try await Task.sleep(for: .milliseconds(100))
            return lines
        }
        let engine = makeTranscribingEngine(mode: .translate(.englishToSpanish))
        finish(engine, "Hello there")
        engine.stopSystem()

        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(output.delivered.isEmpty)
        XCTAssertTrue(shown.isEmpty)
        XCTAssertEqual(engine.state, .stopped)
    }

    func testScratchThatIsACommandNotAMessage() {
        let engine = makeTranscribingEngine(mode: .translate(.englishToSpanish))
        finish(engine, "scratch that")

        XCTAssertEqual(engine.state, .ready)
        XCTAssertTrue(translator.requests.isEmpty)
        XCTAssertTrue(output.delivered.isEmpty)
    }

    func testModeIsFixedAtTheStartAndDoesNotLeakIntoTheNextRecording() {
        let engine = makeTranscribingEngine(mode: .dictate)
        engine.handleTrigger(down: true, mode: .translate(.englishToSpanish))
        XCTAssertEqual(engine.currentOutputMode, .dictate, "A queued press must not change the current recording")

        XCTAssertTrue(engine.admitRequestedOutputMode())
        XCTAssertEqual(engine.currentOutputMode, .translate(.englishToSpanish))
        XCTAssertTrue(engine.admitRequestedOutputMode())
        XCTAssertEqual(engine.currentOutputMode, .dictate)
    }

    func testRecordingIsRefusedBeforeSpeakingWhenSpanishIsMissing() async {
        translator.isReady = .needsDownload
        let engine = makeTranscribingEngine(mode: .dictate)
        await engine.translationService.refreshReadiness()

        engine.requestedOutputMode = .translate(.englishToSpanish)
        XCTAssertFalse(engine.admitRequestedOutputMode())
        XCTAssertEqual(shown.count, 1)

        engine.requestedOutputMode = .dictate
        XCTAssertTrue(engine.admitRequestedOutputMode(), "Plain dictation must still work")
    }
}

@MainActor
final class HighlightToEnglishTests: XCTestCase {
    func testAccessibilityTextIsUsedWithoutTouchingTheClipboard() async throws {
        var didCopy = false
        let reader = SelectedTextReader(
            isSensitive: { false },
            accessibilitySelection: { "Hola" },
            copySelection: { didCopy = true; return nil }
        )
        let text = try await reader.read()
        XCTAssertEqual(text, "Hola")
        XCTAssertFalse(didCopy)
    }

    func testPasswordFieldsAreNeverRead() async {
        var didRead = false
        let reader = SelectedTextReader(
            isSensitive: { true },
            accessibilitySelection: { didRead = true; return "secret" },
            copySelection: { didRead = true; return "secret" }
        )
        do {
            _ = try await reader.read()
            XCTFail("Expected a refusal")
        } catch {
            XCTAssertEqual(error as? SelectionReadFailure, .passwordField)
        }
        XCTAssertFalse(didRead)
    }

    func testCopyFallbackRestoresTheClipboard() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("mine", forType: .string)
        let copier = SelectionCopier(pasteboard: pasteboard, areModifiersHeld: { false }, sendCopy: {
            pasteboard.clearContents()
            return pasteboard.setString("Hola", forType: .string)
        })

        let text = try await copier.copy()

        XCTAssertEqual(text, "Hola")
        XCTAssertEqual(pasteboard.string(forType: .string), "mine")
    }

    func testNothingCopiedLeavesTheClipboardAlone() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("mine", forType: .string)
        let copier = SelectionCopier(
            pasteboard: pasteboard, waitForCopy: .milliseconds(30), areModifiersHeld: { false }, sendCopy: { true }
        )

        let text = try await copier.copy()

        XCTAssertNil(text)
        XCTAssertEqual(pasteboard.string(forType: .string), "mine")
    }

    func testANewRequestReplacesAnUnfinishedOne() async throws {
        let translator = FakeTranslator()
        translator.respond = { lines in
            if lines == ["primero"] { try await Task.sleep(for: .milliseconds(200)) }
            return lines.map { "en:\($0)" }
        }
        let service = TranslationService(translator: translator)
        var shown: [String] = []
        service.presenter = { if case .english(let text, _, _) = $0 { shown.append(text) } }
        var selections = ["primero", "segundo"]
        let controller = SelectionTranslationController(service: service, reader: SelectedTextReader(
            isSensitive: { false }, accessibilitySelection: { selections.removeFirst() }, copySelection: { nil }
        ))

        let first = Task { await controller.translateSelection() }
        try await Task.sleep(for: .milliseconds(50))
        await controller.translateSelection()
        await first.value

        XCTAssertEqual(shown, ["en:segundo"])
    }

    func testLongSelectionsAreShortenedAndSaySo() async {
        let service = TranslationService(translator: FakeTranslator())
        var wasShortened = false
        service.presenter = { if case .english(_, _, let shortened) = $0 { wasShortened = shortened } }
        let long = String(repeating: "a", count: SelectionTranslationController.characterLimit + 1)
        let controller = SelectionTranslationController(service: service, reader: SelectedTextReader(
            isSensitive: { false }, accessibilitySelection: { long }, copySelection: { nil }
        ))

        await controller.translateSelection()

        XCTAssertTrue(wasShortened)
    }
}

final class TranslationPersistenceTests: XCTestCase {
    func testBothFeaturesAreOffByDefaultAndAfterRestoreDefaults() {
        TranslationPreferences.reset()
        XCTAssertFalse(TranslationPreferences.isSpeakEnabled)
        XCTAssertFalse(TranslationPreferences.isSelectionEnabled)

        UserDefaults.standard.set(true, forKey: TranslationPreferences.speakKey)
        UserDefaults.standard.set(true, forKey: TranslationPreferences.selectionKey)
        AppSettings().restoreDefaults()

        XCTAssertFalse(TranslationPreferences.isSpeakEnabled)
        XCTAssertFalse(TranslationPreferences.isSelectionEnabled)
    }

    func testHistorySavedByOlderVersionsStillLoads() throws {
        let saved = Data("""
        {"id":"6F1B0C52-3C0B-4C55-9E0B-0E2C7E1C8A11","text":"hello","createdAt":0,"isAccuracyRetry":false}
        """.utf8)
        let item = try JSONDecoder().decode(HistoryItem.self, from: saved)
        XCTAssertEqual(item.text, "hello")
        XCTAssertNil(item.originalText)
    }
}
