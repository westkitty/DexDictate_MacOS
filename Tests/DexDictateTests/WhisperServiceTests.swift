import XCTest
@testable import DexDictateKit

final class WhisperServiceTests: XCTestCase {
    func testLiveDictationParamsStayLatencyOptimized() {
        let params = WhisperService.makeParams(for: .speed, mode: .liveDictation)

        XCTAssertTrue(params.single_segment)
        XCTAssertEqual(params.max_tokens, 128)
        XCTAssertTrue(params.no_context)
        XCTAssertTrue(params.speed_up)
        XCTAssertTrue(params.suppress_non_speech_tokens)
    }

    func testImportedFileParamsAllowFullFileDecoding() {
        let params = WhisperService.makeParams(for: .speed, mode: .importedFile)

        XCTAssertFalse(params.single_segment)
        XCTAssertEqual(params.max_tokens, 0)
        XCTAssertFalse(params.no_context)
        XCTAssertFalse(params.speed_up)
        XCTAssertTrue(params.suppress_non_speech_tokens)
    }

    /// A request made while the silent warm-up is still running must wait its turn. It used to
    /// be rejected as busy and delivered as an empty transcript, losing the dictation.
    @MainActor
    func testRequestDuringWarmUpIsTranscribedRatherThanDropped() async throws {
        let sampleURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("sample_corpus/sample.wav")
        guard FileManager.default.fileExists(atPath: sampleURL.path),
              let modelURL = Safety.resourceBundle.url(forResource: "tiny.en", withExtension: "bin") else {
            throw XCTSkip("Sample audio or the embedded tiny.en model is missing.")
        }
        let audio = try AudioFileImporter.loadSamples(from: sampleURL)
        let frames = AudioResampler.resampleToWhisper(audio.samples, fromRate: audio.sampleRate)

        let service = WhisperService()
        service.loadModel(url: modelURL)
        XCTAssertTrue(service.isTranscribing, "loading the model should have started its warm-up")

        let text = await withCheckedContinuation { continuation in
            service.ontranscriptionComplete = { continuation.resume(returning: $0) }
            _ = service.transcribe(audioFrames: frames)
        }

        XCTAssertFalse(text.isEmpty)
    }
}
