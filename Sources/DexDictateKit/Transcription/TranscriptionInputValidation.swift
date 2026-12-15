import Foundation

struct TranscriptionCaptureAssessment: Equatable {
    let rejection: TranscriptionInputValidation?
    let quality: DictationSessionHealth.CaptureQuality
    let rms: Float
}

/// Keeps invalid captures out of every transcription backend. The 300 ms floor matches the
/// shortest input accepted by Parakeet and is also enough audio for Whisper to form a frame.
enum TranscriptionInputValidation: Equatable {
    case noAudio
    case tooShort
    case nonFiniteSamples

    static let minimumDurationSeconds = 0.3
    static let nearSilenceRMSThreshold: Float = 0.0005
    static let maximumCaptureSampleCount = 48_000 * 600

    static func rejection(sampleCount: Int, sampleRate: Double) -> Self? {
        guard sampleCount > 0, sampleRate.isFinite, sampleRate > 0 else { return .noAudio }
        return Double(sampleCount) / sampleRate < minimumDurationSeconds ? .tooShort : nil
    }

    static func rejection(samples: [Float], sampleRate: Double) -> Self? {
        assessment(samples: samples, sampleRate: sampleRate).rejection
    }

    /// One pass over captured samples establishes both provider-safety and privacy-safe quality
    /// metadata. This avoids scanning long recordings once for validation and again for RMS.
    static func assessment(
        samples: [Float],
        sampleRate: Double,
        wasCapped: Bool = false
    ) -> TranscriptionCaptureAssessment {
        guard sampleRate.isFinite, sampleRate > 0 else {
            return TranscriptionCaptureAssessment(rejection: .noAudio, quality: .invalidRate, rms: 0)
        }
        guard !samples.isEmpty else {
            return TranscriptionCaptureAssessment(rejection: .noAudio, quality: .noAudio, rms: 0)
        }

        var sumSquares = Double.zero
        for sample in samples {
            guard sample.isFinite else {
                return TranscriptionCaptureAssessment(rejection: .nonFiniteSamples, quality: .nonFinite, rms: 0)
            }
            let value = Double(sample)
            sumSquares += value * value
        }

        let rms = Float((sumSquares / Double(samples.count)).squareRoot())
        if Double(samples.count) / sampleRate < minimumDurationSeconds {
            return TranscriptionCaptureAssessment(rejection: .tooShort, quality: .tooShort, rms: rms)
        }
        if wasCapped || samples.count >= maximumCaptureSampleCount {
            return TranscriptionCaptureAssessment(rejection: nil, quality: .capped, rms: rms)
        }
        if rms < nearSilenceRMSThreshold {
            return TranscriptionCaptureAssessment(rejection: nil, quality: .silent, rms: rms)
        }
        return TranscriptionCaptureAssessment(rejection: nil, quality: .healthy, rms: rms)
    }

    static func captureQuality(
        samples: [Float],
        sampleRate: Double,
        wasCapped: Bool = false
    ) -> DictationSessionHealth.CaptureQuality {
        assessment(samples: samples, sampleRate: sampleRate, wasCapped: wasCapped).quality
    }
}
