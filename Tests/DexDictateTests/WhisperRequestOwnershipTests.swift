import XCTest
@testable import DexDictateKit

/// Deterministic backend: every native call parks until the test completes it, so ordering,
/// overlap, cancellation and drain behaviour can be asserted without timing assumptions.
@MainActor
final class ControlledWhisperBackend: WhisperInferenceBackend {
    struct Call {
        let frameCount: Int
        let mode: WhisperTranscriptionMode
        let decodeProfile: ExperimentFlags.DecodeProfile
        let initialPrompt: String?
    }

    private(set) var calls: [Call] = []
    private var pending: [CheckedContinuation<WhisperRequestOutcome, Never>] = []
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0

    var pendingCount: Int { pending.count }

    func transcribe(
        frames: [Float],
        mode: WhisperTranscriptionMode,
        decodeProfile: ExperimentFlags.DecodeProfile,
        initialPrompt: String?
    ) async -> WhisperRequestOutcome {
        calls.append(Call(frameCount: frames.count, mode: mode, decodeProfile: decodeProfile, initialPrompt: initialPrompt))
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        let result = await withCheckedContinuation { continuation in
            pending.append(continuation)
        }
        inFlight -= 1
        return result
    }

    /// Completes the oldest parked native call ("native work finished").
    func completeNext(_ result: WhisperRequestOutcome) {
        guard !pending.isEmpty else {
            XCTFail("No native call is in flight")
            return
        }
        pending.removeFirst().resume(returning: result)
    }
}

@MainActor
func waitUntil(
    timeout: TimeInterval = 2.0,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @MainActor () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline {
            XCTFail("Timed out waiting for condition", file: file, line: line)
            return
        }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
}

/// Lets queued main-actor Tasks run without asserting anything.
@MainActor
func drainMainActor(iterations: Int = 20) async {
    for _ in 0..<iterations {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}

@MainActor
final class WhisperRequestOwnershipTests: XCTestCase {
    private let speechFrames = [Float](repeating: 0.1, count: 16_000)

    func testRealRequestQueuedBehindWarmUpReceivesItsOwnTextNotWarmUpSilence() async {
        let backend = ControlledWhisperBackend()
        let service = WhisperService(testingBackend: backend)
        var outcomes: [WhisperRequestOutcome] = []

        service.warmup()
        await waitUntil { backend.pendingCount == 1 }

        let id = service.submit(audioFrames: speechFrames) { outcomes.append($0) }
        XCTAssertNotNil(id)
        await drainMainActor()
        XCTAssertEqual(backend.calls.count, 1, "The real request must wait for warm-up to drain, not be rejected as busy")

        backend.completeNext(.transcribed(""))   // warm-up's own silent result
        await waitUntil { backend.pendingCount == 1 }
        XCTAssertTrue(outcomes.isEmpty, "Warm-up output must never reach a caller")

        backend.completeNext(.transcribed("hello world"))
        await waitUntil { !outcomes.isEmpty }
        await drainMainActor()
        XCTAssertEqual(outcomes, [.transcribed("hello world")])
        XCTAssertEqual(backend.maxInFlight, 1)
    }

    func testBusyAndFailureAreDistinctFromSilence() async {
        let backend = ControlledWhisperBackend()
        let service = WhisperService(testingBackend: backend)
        var outcomes: [WhisperRequestOutcome] = []

        service.submit(audioFrames: speechFrames) { outcomes.append($0) }
        service.submit(audioFrames: speechFrames) { outcomes.append($0) }
        service.submit(audioFrames: speechFrames) { outcomes.append($0) }
        await waitUntil { backend.pendingCount == 1 }
        backend.completeNext(.busy)
        await waitUntil { backend.pendingCount == 1 && outcomes.count == 1 }
        backend.completeNext(.failed("invalidFrames"))
        await waitUntil { backend.pendingCount == 1 && outcomes.count == 2 }
        backend.completeNext(.transcribed(""))
        await waitUntil { outcomes.count == 3 }

        XCTAssertEqual(outcomes[0], .busy)
        if case .failed = outcomes[1] {} else { XCTFail("Expected .failed, got \(outcomes[1])") }
        XCTAssertEqual(outcomes[2], .transcribed(""), "Only a successful empty result means silence")
        XCTAssertEqual(backend.maxInFlight, 1, "Native calls must never overlap")
    }

    func testCancelDeliversExactlyOnceAndLateNativeResultIsDiscardedAfterDrain() async {
        let backend = ControlledWhisperBackend()
        let service = WhisperService(testingBackend: backend)
        var first: [WhisperRequestOutcome] = []
        var second: [WhisperRequestOutcome] = []

        let firstID = service.submit(audioFrames: speechFrames) { first.append($0) }
        await waitUntil { backend.pendingCount == 1 }
        service.cancel(firstID!)
        XCTAssertEqual(first, [.cancelled], "Cancellation is delivered immediately")
        XCTAssertTrue(service.isTranscribing, "Native work is still draining")

        service.submit(audioFrames: speechFrames) { second.append($0) }
        await drainMainActor()
        XCTAssertEqual(backend.calls.count, 1, "A new request must not start while cancelled native work is still running")

        backend.completeNext(.transcribed("stale text"))
        await waitUntil { backend.pendingCount == 1 }
        XCTAssertEqual(first, [.cancelled], "Late native result of a cancelled request is never delivered")

        backend.completeNext(.transcribed("fresh text"))
        await waitUntil { !second.isEmpty }
        XCTAssertEqual(second, [.transcribed("fresh text")])
        await waitUntil { !service.isTranscribing }
    }

    func testCancelAllCancelsQueuedAndActiveRequests() async {
        let backend = ControlledWhisperBackend()
        let service = WhisperService(testingBackend: backend)
        var outcomes: [String: [WhisperRequestOutcome]] = [:]

        service.submit(audioFrames: speechFrames) { outcomes["a", default: []].append($0) }
        service.submit(audioFrames: speechFrames) { outcomes["b", default: []].append($0) }
        await waitUntil { backend.pendingCount == 1 }
        service.cancelAllRequests()
        XCTAssertEqual(outcomes["a"], [.cancelled])
        XCTAssertEqual(outcomes["b"], [.cancelled])

        backend.completeNext(.transcribed("late"))
        await drainMainActor()
        XCTAssertEqual(backend.calls.count, 1, "Cancelled queued request must never reach native code")
        XCTAssertEqual(outcomes["a"], [.cancelled])
        XCTAssertFalse(service.isTranscribing)
    }

    func testLegacyCallbackIsCapturedAtSubmissionNotAtCompletion() async {
        let backend = ControlledWhisperBackend()
        let service = WhisperService(testingBackend: backend)
        var receivedByA: [String] = []
        var receivedByB: [String] = []

        service.ontranscriptionComplete = { receivedByA.append($0) }
        XCTAssertTrue(service.transcribe(audioFrames: speechFrames))
        service.ontranscriptionComplete = { receivedByB.append($0) }

        await waitUntil { backend.pendingCount == 1 }
        backend.completeNext(.transcribed("owned by A"))
        await waitUntil { !receivedByA.isEmpty }
        await drainMainActor()
        XCTAssertEqual(receivedByA, ["owned by A"])
        XCTAssertTrue(receivedByB.isEmpty)
    }

    func testPromptAndProfileAreSnapshottedAtSubmission() async {
        let backend = ControlledWhisperBackend()
        let service = WhisperService(testingBackend: backend)

        service.setInitialPrompt("Quarterly report")
        service.submit(audioFrames: speechFrames, decodeProfile: .accuracy) { _ in }
        service.setInitialPrompt(nil)
        service.submitImportedFile(audioFrames: speechFrames) { _ in }

        await waitUntil { backend.pendingCount == 1 }
        backend.completeNext(.transcribed("x"))
        await waitUntil { backend.calls.count == 2 }

        XCTAssertEqual(backend.calls[0].initialPrompt, "Quarterly report")
        XCTAssertEqual(backend.calls[0].decodeProfile, .accuracy)
        XCTAssertEqual(backend.calls[0].mode, .liveDictation)
        XCTAssertNil(backend.calls[1].initialPrompt)
        XCTAssertEqual(backend.calls[1].mode, .importedFile)
        backend.completeNext(.transcribed("y"))
    }

    func testSubmitWithoutLoadedModelIsRefusedSynchronouslyWithoutCallback() async {
        let service = WhisperService()
        var called = false
        let id = service.submit(audioFrames: speechFrames) { _ in called = true }
        XCTAssertNil(id)
        XCTAssertFalse(service.transcribe(audioFrames: speechFrames))
        await drainMainActor()
        XCTAssertFalse(called)
        XCTAssertFalse(service.isTranscribing)
    }

    /// Real pinned SwiftWhisper + bundled tiny.en: a request issued immediately after model
    /// load (while the automatic warm-up is still running natively) must produce real text,
    /// not the warm-up's silence and not a busy-as-empty result.
    func testRealModelRequestDuringWarmUpProducesSpeechText() async throws {
        guard let modelURL = Safety.resourceBundle.url(forResource: "tiny.en", withExtension: "bin") else {
            throw XCTSkip("Embedded tiny.en model not available in this environment.")
        }
        let projectRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let sampleURL = projectRoot.appendingPathComponent("sample_corpus/sample.wav")
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("sample_corpus/sample.wav not found")
        }
        let (samples, rate) = try AudioFileImporter.loadSamples(from: sampleURL)
        let frames = AudioResampler.resampleToWhisper(samples, fromRate: rate)

        let service = WhisperService()
        service.loadModel(url: modelURL)
        guard service.isModelLoaded else { throw XCTSkip("tiny.en failed to load") }
        XCTAssertTrue(service.isTranscribing, "Warm-up should be in flight right after load")

        var outcomes: [WhisperRequestOutcome] = []
        XCTAssertNotNil(service.submit(audioFrames: frames) { outcomes.append($0) })
        await waitUntil(timeout: 60) { !outcomes.isEmpty }
        await drainMainActor()

        XCTAssertEqual(outcomes.count, 1, "Completion must be delivered exactly once")
        guard case .transcribed(let text) = outcomes.first else {
            return XCTFail("Expected transcribed text, got \(String(describing: outcomes.first))")
        }
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        await waitUntil(timeout: 10) { !service.isTranscribing }
    }
}
