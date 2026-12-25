import Foundation
import XCTest
@testable import DexDictateKit

@MainActor
final class BoundedBatchDecodeTests: XCTestCase {
    func testFastReturnAndErrorReleaseSlot() async throws {
        let gate = BoundedBatchDecode()
        let value = try await gate.run(timeoutNanoseconds: 2_000_000_000) { "first" }
        XCTAssertEqual(value, "first")
        XCTAssertFalse(gate.isBusy)
        do {
            _ = try await gate.run(timeoutNanoseconds: 2_000_000_000) { throw TestFailure.native }
            XCTFail("Expected native failure")
        } catch TestFailure.native {
            XCTAssertFalse(gate.isBusy)
        }
        let next = try await gate.run(timeoutNanoseconds: 2_000_000_000) { "next" }
        XCTAssertEqual(next, "next")
    }

    func testTimeoutReleasesCallerButQuarantinesNativeSlot() async throws {
        let gate = BoundedBatchDecode()
        let late = LateDecoder()
        do {
            _ = try await gate.run(timeoutNanoseconds: 20_000_000) { await late.wait() }
            XCTFail("Expected deadline")
        } catch BoundedBatchDecode.Failure.timedOut {
            XCTAssertTrue(gate.isBusy)
        }
        do {
            _ = try await gate.run(timeoutNanoseconds: 2_000_000_000) { "must not execute" }
            XCTFail("Started a second native decode")
        } catch BoundedBatchDecode.Failure.busy {
            XCTAssertTrue(gate.isBusy)
        }
        late.release()
        let until = Date().addingTimeInterval(2)
        while gate.isBusy && Date() < until {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(gate.isBusy)
        let next = try await gate.run(timeoutNanoseconds: 2_000_000_000) { "new recording" }
        XCTAssertEqual(next, "new recording")
    }

    func testDeadlineScalesWithRecordingLength() {
        XCTAssertEqual(BoundedBatchDecode.timeoutNanoseconds(sampleCount: 0), 8_000_000_000)
        XCTAssertEqual(BoundedBatchDecode.timeoutNanoseconds(sampleCount: 20 * 16_000), 8_000_000_000)
        XCTAssertEqual(BoundedBatchDecode.timeoutNanoseconds(sampleCount: 60 * 16_000), 15_000_000_000)
        XCTAssertEqual(BoundedBatchDecode.timeoutNanoseconds(sampleCount: Int.max), 120_000_000_000)
    }

    private enum TestFailure: Error {
        case native
    }

    @MainActor
    private final class LateDecoder {
        private var waiter: CheckedContinuation<String, Never>?
        private var released = false

        func wait() async -> String {
            if released { return "late recording" }
            return await withCheckedContinuation { waiter = $0 }
        }

        func release() {
            released = true
            waiter?.resume(returning: "late recording")
            waiter = nil
        }
    }
}
