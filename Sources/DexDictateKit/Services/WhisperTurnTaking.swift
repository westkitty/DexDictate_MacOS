import Foundation
import SwiftWhisper

extension Whisper {
    /// SwiftWhisper rejects overlapping calls, which would lose the audio as an empty transcript,
    /// and stays busy briefly after delivering a result. So wait (up to `timeout`) for it first.
    /// The completion-handler call sets `inProgress` before returning. Awaiting the async one
    /// leaves the main actor first, letting two requests both see it as free.
    @MainActor
    func transcribeWhenFree(audioFrames: [Float], timeout: TimeInterval = 5.0) async throws -> [Segment] {
        let deadline = Date().addingTimeInterval(timeout)
        while inProgress && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // A superseded request that has not started yet must not take the instance.
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            transcribe(audioFrames: audioFrames) { continuation.resume(with: $0) }
        }
    }
}
