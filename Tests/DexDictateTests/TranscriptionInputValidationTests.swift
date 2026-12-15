import XCTest
@testable import DexDictateKit

final class TranscriptionInputValidationTests: XCTestCase {
    func testZeroSamplesAreRejectedBeforeTranscription() {
        XCTAssertEqual(
            TranscriptionInputValidation.rejection(sampleCount: 0, sampleRate: 16_000),
            .noAudio
        )
    }

    func testAudioShorterThanMinimumIsRejectedBeforeTranscription() {
        XCTAssertEqual(
            TranscriptionInputValidation.rejection(sampleCount: 4_799, sampleRate: 16_000),
            .tooShort
        )
    }

    func testThreeHundredMillisecondsOfAudioIsAccepted() {
        XCTAssertNil(
            TranscriptionInputValidation.rejection(sampleCount: 4_800, sampleRate: 16_000)
        )
    }

    func testNonFiniteSampleRateIsRejectedBeforeTranscription() {
        XCTAssertEqual(
            TranscriptionInputValidation.rejection(sampleCount: 100, sampleRate: .infinity),
            .noAudio
        )
        XCTAssertEqual(
            TranscriptionInputValidation.rejection(sampleCount: 100, sampleRate: .nan),
            .noAudio
        )
    }
    func testNonFiniteSamplesAreRejectedBeforeProviderDispatch() {
        XCTAssertEqual(
            TranscriptionInputValidation.rejection(samples: [0.1, .nan, 0.2], sampleRate: 16_000),
            .nonFiniteSamples
        )
        XCTAssertEqual(
            TranscriptionInputValidation.rejection(samples: [0.1, .infinity], sampleRate: 16_000),
            .nonFiniteSamples
        )
    }

    func testNearSilentCaptureIsClassifiedWithoutRejectingDuration() {
        let samples = Array(repeating: Float(0.0001), count: 4_800)
        XCTAssertNil(TranscriptionInputValidation.rejection(samples: samples, sampleRate: 16_000))
        XCTAssertEqual(
            TranscriptionInputValidation.captureQuality(samples: samples, sampleRate: 16_000),
            .silent
        )
    }

    func testHealthyCaptureQualityIsDistinctFromSilentAndCapped() {
        let samples = Array(repeating: Float(0.05), count: 4_800)
        XCTAssertEqual(
            TranscriptionInputValidation.captureQuality(samples: samples, sampleRate: 16_000),
            .healthy
        )
        XCTAssertEqual(
            TranscriptionInputValidation.captureQuality(samples: samples, sampleRate: 16_000, wasCapped: true),
            .capped
        )
    }

}
