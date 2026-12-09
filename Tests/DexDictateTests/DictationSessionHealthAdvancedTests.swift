import XCTest
@testable import DexDictateKit

final class DictationSessionHealthAdvancedTests: XCTestCase {
    func testPermissionDeniedHasSettingsSpecificRecovery() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session, at: Date(timeIntervalSince1970: 10))

        health.markPermissionDenied(for: session, at: Date(timeIntervalSince1970: 11))

        XCTAssertEqual(health.stage, .permissionDenied)
        XCTAssertEqual(health.recommendation, .openMicrophoneSettings)
        XCTAssertEqual(health.diagnosticCode, "INPUT-PERMISSION")
        XCTAssertEqual(health.terminalAt, Date(timeIntervalSince1970: 11))
        XCTAssertTrue(health.detail.contains("System Settings"))
    }

    func testSilenceStateDistinguishesArmedFromAutomaticStop() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markSilenceArmed(for: session)
        XCTAssertEqual(health.silenceState, .armed)
        health.markSilenceAutoStopped(for: session)
        XCTAssertEqual(health.silenceState, .autoStopped)
        XCTAssertNotNil(health.stoppedAt)
        XCTAssertTrue(health.accessibilitySummary.contains("configured silence interval"))
    }

    func testCommandPrecheckStatesAreIndependentFromFinalStage() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)
        health.markTranscribing(for: session)

        health.markCommandState(.checking, for: session)
        XCTAssertEqual(health.commandState, .checking)
        XCTAssertEqual(health.stage, .transcribing)
        health.markCommandState(.fellThrough, for: session)
        XCTAssertEqual(health.commandState, .fellThrough)
        XCTAssertTrue(health.accessibilitySummary.contains("final dictation"))
    }

    func testLifecycleTimestampsAreContentFreeAndMonotonicByEvent() {
        let session = UUID()
        let start = Date(timeIntervalSince1970: 20)
        let first = Date(timeIntervalSince1970: 21)
        let stop = Date(timeIntervalSince1970: 22)
        let terminal = Date(timeIntervalSince1970: 23)
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session, at: start)
        health.markFirstBuffer(for: session, at: first)
        health.markStopped(for: session, at: stop)
        health.markCompleted(for: session, at: terminal)

        XCTAssertEqual(health.startedAt, start)
        XCTAssertEqual(health.firstBufferAt, first)
        XCTAssertEqual(health.stoppedAt, stop)
        XCTAssertEqual(health.terminalAt, terminal)
        XCTAssertFalse(health.diagnosticSummary.contains(session.uuidString))
    }

    func testDiagnosticSummaryIsStableMetadataOnlyText() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session, at: Date(timeIntervalSince1970: 50))
        health.markCapture(sampleCount: 0, sampleRate: 16_000, rejection: .noAudio, for: session)

        let text = health.diagnosticSummary
        XCTAssertTrue(text.contains("code=CAPTURE-NO-AUDIO"))
        XCTAssertTrue(text.contains("stage=captureRejected"))
        XCTAssertTrue(text.contains("quality=noAudio"))
        XCTAssertFalse(text.contains(session.uuidString))
        XCTAssertFalse(text.lowercased().contains("transcript="))
        XCTAssertFalse(text.lowercased().contains("deviceuid"))
    }

    func testFormattedDurationUsesMillisecondsThenSeconds() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)
        health.markCapture(sampleCount: 4_800, sampleRate: 16_000, rejection: nil, for: session)
        XCTAssertEqual(health.formattedDuration, "300 ms")
        health.markCapture(sampleCount: 24_000, sampleRate: 16_000, rejection: nil, for: session)
        XCTAssertEqual(health.formattedDuration, "1.5 s")
    }

    func testNonFiniteCaptureHasDistinctDiagnosticCode() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)
        health.markCapture(sampleCount: 4_800, sampleRate: 16_000, rejection: .nonFiniteSamples, for: session)

        XCTAssertEqual(health.quality, .nonFinite)
        XCTAssertEqual(health.diagnosticCode, "CAPTURE-NONFINITE")
        XCTAssertEqual(health.recommendation, .retryDictation)
    }

    @MainActor
    func testOnlyQuickHoldBeforeFirstBufferIsClassifiedAsCancellation() {
        XCTAssertTrue(
            TranscriptionEngine.shouldClassifyAsCancelledBeforeAudio(
                triggerMode: .holdToTalk,
                firstBufferReceived: false,
                sampleCount: 0,
                heldDurationMs: 120
            )
        )
        XCTAssertFalse(
            TranscriptionEngine.shouldClassifyAsCancelledBeforeAudio(
                triggerMode: .holdToTalk,
                firstBufferReceived: false,
                sampleCount: 0,
                heldDurationMs: 600
            )
        )
        XCTAssertFalse(
            TranscriptionEngine.shouldClassifyAsCancelledBeforeAudio(
                triggerMode: .holdToTalk,
                firstBufferReceived: true,
                sampleCount: 0,
                heldDurationMs: 120
            )
        )
        XCTAssertFalse(
            TranscriptionEngine.shouldClassifyAsCancelledBeforeAudio(
                triggerMode: .toggle,
                firstBufferReceived: false,
                sampleCount: 0,
                heldDurationMs: 120
            )
        )
    }

    func testAccuracyRetryStatesExplainOriginalPreservation() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markAccuracyRetry(.running, for: session)
        XCTAssertEqual(health.accuracyRetryState, .running)
        health.markAccuracyRetry(.originalPreserved, for: session)
        XCTAssertEqual(health.accuracyRetryState, .originalPreserved)
        XCTAssertTrue(health.accessibilitySummary.contains("original result was preserved"))
        XCTAssertTrue(health.diagnosticSummary.contains("accuracyRetry=originalPreserved"))
    }

    func testFailedDeliveryKeepsActionableRecoveryAfterCompletion() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)
        health.markDelivery(.failed, for: session)
        health.markCompleted(for: session)

        XCTAssertEqual(health.deliveryState, .failed)
        XCTAssertEqual(health.recommendation, .reviewDelivery)
        XCTAssertEqual(health.diagnosticCode, "DELIVERY-FAILED")
        XCTAssertTrue(health.detail.contains("remains in History"))
    }

    func testMediaTimeoutIsDistinctFromNoPlayingMedia() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markMediaResult(pausedCount: 0, didTimeout: true, for: session)

        XCTAssertEqual(health.mediaState, .timedOut)
        XCTAssertTrue(health.accessibilitySummary.contains("dictation continued normally"))
    }

    @MainActor
    func testOnlyUnverifiedPasteBecomesPendingDeliveryVerification() {
        XCTAssertEqual(
            TranscriptionEngine.sessionDeliveryState(for: .requestedButUnverified, awaitingVerification: true),
            .pendingVerification
        )
        XCTAssertEqual(
            TranscriptionEngine.sessionDeliveryState(for: .savedOnly, awaitingVerification: true),
            .savedOnly
        )
        XCTAssertEqual(
            TranscriptionEngine.sessionDeliveryState(for: .copiedOnly(reason: "secure"), awaitingVerification: true),
            .copiedOnly
        )
        XCTAssertEqual(
            TranscriptionEngine.sessionDeliveryState(for: .requestedButUnverified, awaitingVerification: false),
            .requestedUnverified
        )
    }

    func testTerminalOutcomeRecommendationsAreDeterministic() {
        let cases: [(DictationSessionHealth.Stage, DictationSessionHealth.Recommendation)] = [
            (.noSpeech, .retryDictation),
            (.captureRejected, .checkMicrophone),
            (.inputFailed, .checkMicrophone),
            (.permissionDenied, .openMicrophoneSettings),
            (.cancelled, .retryDictation),
            (.routeFallback, .checkInputSelection),
            (.routeFailed, .inspectRoute)
        ]

        for (stage, expected) in cases {
            let session = UUID()
            var health = DictationSessionHealth.idle
            health.begin(sessionID: session)
            switch stage {
            case .noSpeech: health.markNoSpeech(for: session)
            case .captureRejected: health.markCapture(sampleCount: 0, sampleRate: 16_000, rejection: .noAudio, for: session)
            case .inputFailed: health.markInputFailed(for: session)
            case .permissionDenied: health.markPermissionDenied(for: session)
            case .cancelled: health.markCancelled(for: session)
            case .routeFallback: health.markRouteRecovered(usedFallback: true, for: session)
            case .routeFailed: health.markRouteFailed(for: session)
            default: XCTFail("Unexpected terminal fixture")
            }
            XCTAssertEqual(health.recommendation, expected, "Unexpected recommendation for \(stage)")
        }

        let session = UUID()
        var deliveryFailure = DictationSessionHealth.idle
        deliveryFailure.begin(sessionID: session)
        deliveryFailure.markDelivery(.failed, for: session)
        deliveryFailure.markCompleted(for: session)
        XCTAssertEqual(deliveryFailure.recommendation, .reviewDelivery)
    }

    @MainActor
    func testImportedFileTranscriptionDoesNotOwnDictationSessionHealth() {
        XCTAssertTrue(TranscriptionEngine.shouldRecordDictationSessionHealth(importedFileName: nil))
        XCTAssertFalse(TranscriptionEngine.shouldRecordDictationSessionHealth(importedFileName: "meeting.wav"))
    }

}
