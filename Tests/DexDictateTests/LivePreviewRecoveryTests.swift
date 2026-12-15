import XCTest
@testable import DexDictateKit

/// Regression guards for the live-caption pipeline defects found in the cloud
/// stabilization pass. These are deterministic controller-level tests; they do not
/// (and cannot) prove that words appear on screen on a real Mac.
@MainActor
final class LivePreviewRecoveryTests: XCTestCase {
    private var savedPreview = false
    private var savedLiveTranscription = false

    override func setUp() async throws {
        let settings = AppSettings.shared
        savedPreview = settings.livePreviewEnabled
        savedLiveTranscription = settings.liveTranscriptionEnabled
        settings.livePreviewEnabled = true
        settings.liveTranscriptionEnabled = true
    }

    override func tearDown() async throws {
        let settings = AppSettings.shared
        settings.livePreviewEnabled = savedPreview
        settings.liveTranscriptionEnabled = savedLiveTranscription
    }

    /// Before the fix, `isKilledForSession` was never cleared: one transient provider
    /// outage disabled live captions for every later dictation until relaunch.
    func testKillSwitchResetsWhenNextSessionStarts() {
        let engine = TranscriptionEngine()
        let controller = LivePreviewController(settings: AppSettings.shared)
        controller.start(engine: engine)

        engine.state = .listening
        controller.killForSession(reason: "simulated outage")
        XCTAssertTrue(controller.isKilledForSession)
        XCTAssertFalse(controller.shouldShowCaptionSurface)

        engine.state = .ready
        XCTAssertTrue(controller.isKilledForSession, "kill applies to the rest of the session")

        engine.state = .listening
        XCTAssertFalse(controller.isKilledForSession, "a new session must get a fresh chance")
        XCTAssertNil(controller.killReason)
        XCTAssertTrue(controller.shouldShowCaptionSurface)
    }

    func testCaptionsFlowAgainAfterKilledSession() async {
        let engine = TranscriptionEngine()
        let controller = LivePreviewController(settings: AppSettings.shared)
        controller.start(engine: engine)

        engine.state = .listening
        controller.killForSession(reason: "simulated outage")
        engine.state = .ready

        engine.state = .listening
        engine.liveTranscript = "hello again"
        let deadline = Date().addingTimeInterval(2)
        while controller.caption != "hello again", Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(controller.caption, "hello again")
    }

    // MARK: - Unavailable reason decision table

    private func resolution(streaming: Bool) -> TranscriptionProviderRegistry.Resolution {
        TranscriptionProviderRegistry.Resolution(
            selectedProviderID: streaming ? .appleSpeech : .whisperKit,
            selectedProviderDisplayName: streaming ? "Apple Speech" : "Whisper",
            modeName: "test",
            usesLiveStreaming: streaming,
            fallbackExplanation: nil
        )
    }

    func testNoReasonWhenLiveTranscriptionDeliberatelyOff() {
        XCTAssertNil(LivePreviewController.unavailableReason(
            liveTranscriptionEnabled: false,
            resolution: resolution(streaming: false),
            diagnostics: nil
        ))
    }

    func testReasonWhenNoStreamingProviderSelected() {
        XCTAssertNotNil(LivePreviewController.unavailableReason(
            liveTranscriptionEnabled: true,
            resolution: resolution(streaming: false),
            diagnostics: nil
        ))
    }

    func testReasonWhenSelectedStreamingProviderFailedToStart() {
        var diagnostics = LivePreviewSessionDiagnostics(
            requestedProviderID: .appleSpeech,
            liveTranscriptionEnabled: true,
            startedAt: Date()
        )
        diagnostics.startFailure = "Apple Speech failed to start: kAFAssistantErrorDomain#1101"
        let reason = LivePreviewController.unavailableReason(
            liveTranscriptionEnabled: true,
            resolution: resolution(streaming: true),
            diagnostics: diagnostics
        )
        XCTAssertNotNil(reason, "selected-but-failed must not look identical to 'no speech yet'")
        XCTAssertFalse(reason?.contains("kAFAssistantErrorDomain") ?? true, "user copy must not leak raw error metadata")
    }

    func testNoReasonWhenSelectedStreamingProviderIsActive() {
        var diagnostics = LivePreviewSessionDiagnostics(
            requestedProviderID: .appleSpeech,
            liveTranscriptionEnabled: true,
            startedAt: Date()
        )
        diagnostics.activeProviderID = .appleSpeech
        XCTAssertNil(LivePreviewController.unavailableReason(
            liveTranscriptionEnabled: true,
            resolution: resolution(streaming: true),
            diagnostics: diagnostics
        ))
    }
}
