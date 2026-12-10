import ApplicationServices
import XCTest
@testable import DexDictateKit

/// Records every delivery; optionally keeps the asynchronous completion so a test can fire a
/// "late" verification result after Stop.
final class RecordingOutputCoordinator: OutputCoordinating {
    private(set) var deliveredTexts: [String] = []
    private(set) var cancelPendingCount = 0
    var synchronousDecision = OutputDeliveryDecision(delivery: .savedOnly)
    private(set) var storedCompletions: [(OutputDeliveryDecision) -> Void] = []

    // Shape is fixed by the OutputCoordinating requirement (same exception as the protocol).
    // swiftlint:disable:next function_parameter_count
    func deliver(
        text: String,
        autoPaste: Bool,
        protectSensitiveContexts: Bool,
        insertionMode: InsertionModeOverride,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDeliveryDecision) -> Void
    ) -> OutputDeliveryDecision {
        deliveredTexts.append(text)
        storedCompletions.append(completion)
        return synchronousDecision
    }

    func cancelPendingDeliveries() {
        cancelPendingCount += 1
    }
}

private actor NoOpBrowserMediaController: BrowserMediaControlling {
    func pauseIfNeeded() async -> BrowserMediaPauseSession? { nil }
    func resume(session: BrowserMediaPauseSession) async {}
}

/// Regression coverage for transcription session ownership (queued triggers, stuck
/// Transcribing, failure-vs-silence, Stop invalidation and restart) driven through the real
/// `TranscriptionEngine` with a deterministic Whisper backend. Microphone capture is replaced
/// by the internal `beginCommittedTranscriptionForTesting` seam; everything downstream
/// (dispatch, Whisper request, result handling, history, delivery) is production code.
@MainActor
final class TranscriptionSessionOwnershipTests: XCTestCase {
    private var backend: ControlledWhisperBackend!
    private var output: RecordingOutputCoordinator!
    private var engine: TranscriptionEngine!
    private var savedSettings: [String: Any] = [:]

    /// One second of a non-silent tone at 16 kHz — passes capture validation.
    private let utterance: [Float] = (0..<16_000).map { Float(sin(Double($0) * 0.05) * 0.2) }

    override func setUp() async throws {
        let settings = AppSettings.shared
        savedSettings = [
            "autoPaste": settings.autoPaste,
            "commandModeEnabled": settings.commandModeEnabled,
            "autoRetrySuspiciousResults": settings.autoRetrySuspiciousResults,
            "preferredPrimaryEngineID": settings.preferredPrimaryEngineID,
            "persistSessionHealth": settings.persistSessionHealth,
            "enableContextInjection": settings.enableContextInjection
        ]
        settings.autoPaste = true
        settings.commandModeEnabled = false
        settings.autoRetrySuspiciousResults = false
        settings.preferredPrimaryEngineID = TranscriptionProviderID.whisperKit.rawValue
        settings.persistSessionHealth = false
        settings.enableContextInjection = false

        backend = ControlledWhisperBackend()
        output = RecordingOutputCoordinator()
        engine = TranscriptionEngine(
            outputCoordinator: output,
            browserMediaController: NoOpBrowserMediaController(),
            whisperService: WhisperService(testingBackend: backend)
        )
        engine.enterReadyStateForTesting()
        XCTAssertEqual(engine.state, .ready)
    }

    override func tearDown() async throws {
        let settings = AppSettings.shared
        settings.autoPaste = savedSettings["autoPaste"] as? Bool ?? true
        settings.commandModeEnabled = savedSettings["commandModeEnabled"] as? Bool ?? true
        settings.autoRetrySuspiciousResults = savedSettings["autoRetrySuspiciousResults"] as? Bool ?? true
        settings.preferredPrimaryEngineID = savedSettings["preferredPrimaryEngineID"] as? String ?? ""
        settings.persistSessionHealth = savedSettings["persistSessionHealth"] as? Bool ?? false
        settings.enableContextInjection = savedSettings["enableContextInjection"] as? Bool ?? false
        engine = nil
        output = nil
        backend = nil
    }

    private func beginUtterance() async {
        XCTAssertNotNil(engine.beginCommittedTranscriptionForTesting(samples: utterance))
        XCTAssertEqual(engine.state, .transcribing)
        await waitUntil { self.backend.pendingCount == 1 }
    }

    // MARK: - Queued triggers never invalidate active inference

    func testQueuedHoldPressDuringInferenceDoesNotOrphanResultOrStickInTranscribing() async {
        let historyBefore = engine.history.items.count
        await beginUtterance()

        engine.handleTrigger(down: true)
        XCTAssertTrue(engine.pendingStartRequest, "A press while transcribing is queued intent")
        XCTAssertEqual(engine.state, .transcribing, "Queued intent must not disturb active work")
        engine.handleTrigger(down: false)
        XCTAssertFalse(engine.pendingStartRequest, "Hold release withdraws the queued start")

        backend.completeNext(.transcribed("Please send the quarterly report today"))
        await waitUntil { self.engine.state == .ready }

        XCTAssertEqual(engine.history.items.count, historyBefore + 1, "The in-flight result must still be committed")
        XCTAssertEqual(output.deliveredTexts.count, 1, "Final output is delivered exactly once")
        XCTAssertEqual(engine.activityPhase, .ready)
    }

    func testRepeatedQueuedPressesStillCommitExactlyOnce() async {
        await beginUtterance()
        for _ in 0..<5 {
            engine.handleTrigger(down: true)
            engine.handleTrigger(down: false)
        }
        backend.completeNext(.transcribed("Ten successive utterances should all land"))
        await waitUntil { self.engine.state == .ready }
        await drainMainActor()
        XCTAssertEqual(output.deliveredTexts.count, 1)
        XCTAssertEqual(backend.calls.count, 1)
    }

    func testToggleQueuedIntentToggles() async {
        await beginUtterance()
        engine.toggleListening()
        XCTAssertTrue(engine.pendingStartRequest)
        engine.toggleListening()
        XCTAssertFalse(engine.pendingStartRequest, "A second toggle press withdraws the queued start")
        backend.completeNext(.transcribed("Toggle mode keeps its result"))
        await waitUntil { self.engine.state == .ready }
        XCTAssertEqual(output.deliveredTexts.count, 1)
    }

    func testReleaseWithoutActiveRecordingIsIgnored() {
        engine.handleTrigger(down: false)
        XCTAssertEqual(engine.state, .ready)
        XCTAssertFalse(engine.pendingStartRequest)
    }

    // MARK: - Failure is not silence

    func testEngineFailureIsReportedAsFailureNotNoSpeech() async {
        let historyBefore = engine.history.items.count
        await beginUtterance()
        backend.completeNext(.failed("native failure"))
        await waitUntil { self.engine.state == .ready }
        if case .transcriptionFailed = engine.resultFeedback {} else {
            XCTFail("Expected .transcriptionFailed, got \(engine.resultFeedback)")
        }
        XCTAssertEqual(engine.history.items.count, historyBefore)
        XCTAssertTrue(output.deliveredTexts.isEmpty)
    }

    func testBusyIsReportedAsFailureNotNoSpeech() async {
        await beginUtterance()
        backend.completeNext(.busy)
        await waitUntil { self.engine.state == .ready }
        if case .transcriptionFailed = engine.resultFeedback {} else {
            XCTFail("Expected .transcriptionFailed, got \(engine.resultFeedback)")
        }
    }

    func testSuccessfulEmptyResultIsNoSpeech() async {
        await beginUtterance()
        backend.completeNext(.transcribed("   "))
        await waitUntil { self.engine.state == .ready }
        XCTAssertEqual(engine.resultFeedback, .noSpeechDetected)
        XCTAssertTrue(output.deliveredTexts.isEmpty)
    }

    // MARK: - Stop invalidates outstanding work; restart works

    func testStopDuringInferenceDiscardsLateResultAndRestartCommitsNewUtterance() async {
        let historyBefore = engine.history.items.count
        await beginUtterance()

        engine.stopSystem()
        XCTAssertEqual(engine.state, .stopped)
        XCTAssertEqual(output.cancelPendingCount, 1, "Stop withdraws pending (undispatched) delivery")

        // Native work cannot be interrupted; its late result must be ignored.
        backend.completeNext(.transcribed("This must never be inserted"))
        await drainMainActor()
        XCTAssertEqual(engine.history.items.count, historyBefore)
        XCTAssertTrue(output.deliveredTexts.isEmpty)
        XCTAssertEqual(engine.state, .stopped)

        // Restart.
        engine.enterReadyStateForTesting()
        XCTAssertEqual(engine.state, .ready)
        await beginUtterance()
        backend.completeNext(.transcribed("Restarted dictation works"))
        await waitUntil { self.engine.state == .ready }
        XCTAssertEqual(output.deliveredTexts, ["Restarted dictation works"])
        XCTAssertEqual(engine.history.items.count, historyBefore + 1)
    }

    func testStopWaitsForNativeDrainBeforeNextInferenceStarts() async {
        await beginUtterance()
        engine.stopSystem()
        engine.enterReadyStateForTesting()
        XCTAssertNotNil(engine.beginCommittedTranscriptionForTesting(samples: utterance))
        await drainMainActor()
        XCTAssertEqual(backend.calls.count, 1, "The new request waits for the stopped request's native work to drain")
        backend.completeNext(.transcribed("stale"))
        await waitUntil { self.backend.calls.count == 2 }
        XCTAssertEqual(backend.maxInFlight, 1)
        backend.completeNext(.transcribed("New utterance after stop"))
        await waitUntil { self.engine.state == .ready }
        XCTAssertEqual(output.deliveredTexts, ["New utterance after stop"])
    }

    func testLateDeliveryVerificationAfterStopCannotRearmUndoOrFeedback() async {
        output.synchronousDecision = OutputDeliveryDecision(delivery: .requestedButUnverified)
        await beginUtterance()
        backend.completeNext(.transcribed("Paste then stop"))
        await waitUntil { self.engine.state == .ready }
        XCTAssertEqual(output.storedCompletions.count, 1)

        engine.stopSystem()
        let feedbackAfterStop = engine.resultFeedback
        let element = AXUIElementCreateSystemWide()
        output.storedCompletions[0](
            OutputDeliveryDecision(
                delivery: .pastedToActiveApp,
                undoContext: DictationUndoContext(
                    insertedText: "Paste then stop",
                    previousFieldValue: "",
                    replacementRange: NSRange(location: 0, length: 0),
                    targetApplication: OutputTargetApplication(bundleIdentifier: "com.example.editor", processIdentifier: 4242),
                    targetElement: element
                )
            )
        )
        XCTAssertFalse(engine.canUndoLastDictation, "A verification result arriving after Stop must not rearm undo")
        XCTAssertEqual(engine.resultFeedback, feedbackAfterStop)
    }
}
