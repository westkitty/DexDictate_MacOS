import XCTest
@testable import DexDictateKit

final class DictationSessionHealthReducerTests: XCTestCase {
    func testBeginResetsPriorTerminalOutcome() {
        let first = UUID()
        let second = UUID()
        var health = DictationSessionHealth.idle

        health.begin(sessionID: first)
        health.markInputFailed(for: first)
        health.begin(sessionID: second)

        XCTAssertEqual(health.stage, .triggerAccepted)
        XCTAssertEqual(health.quality, .unknown)
        XCTAssertEqual(health.recommendation, .none)
        XCTAssertFalse(health.firstBufferReceived)
    }

    func testStaleSessionCannotRewriteActiveHealth() {
        let stale = UUID()
        let active = UUID()
        var health = DictationSessionHealth.idle

        health.begin(sessionID: active)
        health.markInputFailed(for: stale)

        XCTAssertEqual(health.stage, .triggerAccepted)
        XCTAssertEqual(health.recommendation, .none)
    }

    func testFirstBufferIsRecordedOnce() {
        let session = UUID()
        var health = DictationSessionHealth.idle

        health.begin(sessionID: session)
        health.markFirstBuffer(for: session)
        let firstUpdate = health.updatedAt
        health.markFirstBuffer(for: session, at: firstUpdate.addingTimeInterval(10))

        XCTAssertEqual(health.stage, .audioReceived)
        XCTAssertTrue(health.firstBufferReceived)
        XCTAssertEqual(health.updatedAt, firstUpdate)
    }

    func testValidCaptureReportsDurationAndHealthyQuality() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markCapture(sampleCount: 4_800, sampleRate: 16_000, rejection: nil, for: session)

        XCTAssertEqual(health.stage, .captured)
        XCTAssertEqual(health.quality, .healthy)
        XCTAssertEqual(health.durationMilliseconds, 300)
        XCTAssertEqual(health.recommendation, .none)
    }

    func testEmptyCaptureMapsToMicrophoneGuidance() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markCapture(sampleCount: 0, sampleRate: 16_000, rejection: .noAudio, for: session)

        XCTAssertEqual(health.stage, .captureRejected)
        XCTAssertEqual(health.quality, .noAudio)
        XCTAssertEqual(health.recommendation, .checkMicrophone)
    }

    func testInvalidRateDoesNotFabricateCaptureDuration() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markCapture(sampleCount: 100, sampleRate: .infinity, rejection: .noAudio, for: session)

        XCTAssertEqual(health.quality, .invalidRate)
        XCTAssertEqual(health.durationMilliseconds, 0)
    }

    func testShortCaptureMapsToSpeakLongerGuidance() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markCapture(sampleCount: 4_799, sampleRate: 16_000, rejection: .tooShort, for: session)

        XCTAssertEqual(health.quality, .tooShort)
        XCTAssertEqual(health.recommendation, .holdAndSpeakLonger)
        XCTAssertTrue(health.detail.contains("speak a little longer"))
    }

    func testProcessingStagesAdvanceWithoutTextContent() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markPreparing(for: session)
        XCTAssertEqual(health.stage, .preparingAudio)
        health.markTranscribing(for: session)
        XCTAssertEqual(health.stage, .transcribing)
        health.markRetryingAccuracy(for: session)
        XCTAssertEqual(health.stage, .retryingAccuracy)
        health.markFinalizing(for: session)
        XCTAssertEqual(health.stage, .finalizing)
    }

    func testTerminalOutcomesHaveSafeRetryGuidance() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markNoSpeech(for: session)
        XCTAssertEqual(health.stage, .noSpeech)
        XCTAssertEqual(health.recommendation, .retryDictation)
        health.markCompleted(for: session)
        XCTAssertEqual(health.stage, .completed)
        XCTAssertEqual(health.recommendation, .none)
    }

    func testRouteOutcomesDoNotSuggestChangingSystemDefaults() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markRouteRecovered(usedFallback: false, for: session)
        XCTAssertEqual(health.stage, .routeRecovered)
        XCTAssertEqual(health.recommendation, .none)
        health.markRouteRecovered(usedFallback: true, for: session)
        XCTAssertEqual(health.stage, .routeFallback)
        XCTAssertEqual(health.recommendation, .checkInputSelection)
        XCTAssertTrue(health.detail.contains("macOS defaults were not changed"))
    }

    func testRouteFailureRequestsInspectionRatherThanMutation() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markRouteFailed(for: session)

        XCTAssertEqual(health.stage, .routeFailed)
        XCTAssertEqual(health.recommendation, .inspectRoute)
    }

    func testAccessibilitySummaryContainsOnlyOperationalMetadata() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)
        health.markFirstBuffer(for: session)
        health.markCapture(sampleCount: 16_000, sampleRate: 16_000, rejection: nil, for: session)

        let summary = health.accessibilitySummary
        XCTAssertTrue(summary.contains("1000 milliseconds"))
        XCTAssertTrue(summary.contains("audio received"))
        XCTAssertFalse(summary.contains(session.uuidString))
    }

    func testMediaStateDistinguishesPendingPauseFromNoMedia() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markMediaPending(for: session)
        XCTAssertEqual(health.mediaState, .pending)
        health.markMediaResult(pausedCount: 0, for: session)
        XCTAssertEqual(health.mediaState, .noMedia)
        health.markMediaResult(pausedCount: 2, for: session)
        XCTAssertEqual(health.mediaState, .paused)
    }

    func testAbsentMediaSessionDoesNotClaimMediaWasPaused() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markMediaResult(pausedCount: nil, for: session)

        XCTAssertEqual(health.mediaState, .unavailableOrSkipped)
        XCTAssertTrue(health.accessibilitySummary.contains("unavailable or skipped"))
    }

    func testPreviewStateIsSeparateFromFinalTranscriptionState() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markPreview(.active, for: session)
        health.markTranscribing(for: session)

        XCTAssertEqual(health.previewState, .active)
        XCTAssertEqual(health.stage, .transcribing)
        XCTAssertTrue(health.accessibilitySummary.contains("cannot commit output"))
    }

    func testPreviewFailureDoesNotChangeCaptureOutcome() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)
        health.markCapture(sampleCount: 4_800, sampleRate: 16_000, rejection: nil, for: session)

        health.markPreview(.failed, for: session)

        XCTAssertEqual(health.stage, .captured)
        XCTAssertEqual(health.quality, .healthy)
        XCTAssertEqual(health.previewState, .failed)
    }

    func testDeliveryStateCanAwaitVerificationWithoutClaimingInsertion() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markDelivery(.pendingVerification, for: session)

        XCTAssertEqual(health.deliveryState, .pendingVerification)
        XCTAssertTrue(health.accessibilitySummary.contains("awaiting verification"))
        XCTAssertFalse(health.accessibilitySummary.contains("insertion was verified"))
    }

    func testVerifiedDeliveryAndCopyOnlyRemainDistinct() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)

        health.markDelivery(.insertedVerified, for: session)
        XCTAssertEqual(health.deliveryState, .insertedVerified)
        health.markDelivery(.copiedOnly, for: session)
        XCTAssertEqual(health.deliveryState, .copiedOnly)
    }

    func testStaleSessionCannotChangeOptionalSessionMetadata() {
        let active = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: active)

        health.markPreview(.failed, for: UUID())
        health.markMediaResult(pausedCount: 1, for: UUID())
        health.markDelivery(.failed, for: UUID())

        XCTAssertEqual(health.previewState, .notRequested)
        XCTAssertEqual(health.mediaState, .notRequested)
        XCTAssertEqual(health.deliveryState, .notAttempted)
    }

}
