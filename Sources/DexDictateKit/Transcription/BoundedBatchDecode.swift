import Foundation

/// Async timeout that does not structurally join a possibly hung native inference.
/// The native slot remains occupied until the actual operation returns, even after
/// its caller has been released. A late result cannot resolve the caller twice.
@MainActor
final class BoundedBatchDecode {
    enum Failure: LocalizedError, Equatable {
        case busy
        case timedOut

        var errorDescription: String? {
            switch self {
            case .busy: return "Previous decoder operation has not returned."
            case .timedOut: return "Decoder did not return before its recovery deadline."
            }
        }
    }

    private var activeID: UUID?
    private var reply: CheckedContinuation<String, Error>?
    private var deadline: Task<Void, Never>?

    var isBusy: Bool { activeID != nil }

    /// How long to wait before falling back. Healthy decodes have taken 5 s at most, so 8 s is
    /// enough up to 32 s of audio; longer recordings get a quarter of their length.
    static func timeoutNanoseconds(sampleCount: Int) -> UInt64 {
        let seconds = min(120.0, max(8.0, Double(max(0, sampleCount)) / 16_000.0 * 0.25))
        return UInt64(seconds * 1_000_000_000)
    }

    func run(
        timeoutNanoseconds: UInt64,
        operation: @escaping @MainActor () async throws -> String
    ) async throws -> String {
        try Task.checkCancellation()
        guard activeID == nil else { throw Failure.busy }
        let id = UUID()
        activeID = id
        return try await withCheckedThrowingContinuation { continuation in
            reply = continuation
            deadline = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: timeoutNanoseconds)
                } catch {
                    return
                }
                expire(id: id)
            }
            Task { @MainActor in
                let result: Result<String, Error>
                do {
                    result = .success(try await operation())
                } catch {
                    result = .failure(error)
                }
                finish(id: id, result: result)
            }
        }
    }

    private func expire(id: UUID) {
        guard activeID == id, let continuation = reply else { return }
        reply = nil
        deadline = nil
        // Do not clear activeID: cancellation cannot guarantee native inference stopped.
        continuation.resume(throwing: Failure.timedOut)
    }

    private func finish(id: UUID, result: Result<String, Error>) {
        guard activeID == id else { return }
        deadline?.cancel()
        deadline = nil
        activeID = nil
        let continuation = reply
        reply = nil
        continuation?.resume(with: result)
    }
}
