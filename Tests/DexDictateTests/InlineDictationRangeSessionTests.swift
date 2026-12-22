import Foundation
import XCTest
@testable import DexDictateKit

final class InlineDictationRangeSessionTests: XCTestCase {
    private func snapshot(_ id: UUID, _ content: String, _ offset: Int, _ length: Int = 0,
                          secure: Bool = false) -> InlineDictationRangeSession.Snapshot {
        .init(identity: id, value: content, selection: NSRange(location: offset, length: length), secure: secure)
    }

    func testUsesUTF16ForOwnedTailAndPreservesUnrelatedText() throws {
        let id = UUID()
        let first = snapshot(id, "before old after", 7, 3)
        var session = try XCTUnwrap(InlineDictationRangeSession(first))
        let draft = try XCTUnwrap(session.propose("👩‍💻 and cat", from: first))
        let seen = snapshot(id, draft.expectedValue, draft.expectedSelection.location)
        XCTAssertTrue(session.verify(draft, observed: seen))
        let final = try XCTUnwrap(session.propose("👩‍💻 and car", from: seen))
        XCTAssertEqual(final.replacement, "r")
        XCTAssertEqual(final.affectedRange, NSRange(location: 19, length: 1))
        XCTAssertEqual(final.expectedValue, "before 👩‍💻 and car after")
        let finalSeen = snapshot(id, final.expectedValue, final.expectedSelection.location)
        XCTAssertTrue(session.verify(final, observed: finalSeen))
        XCTAssertTrue(session.confirmsExistingDraft("👩‍💻 and car", in: finalSeen))
        XCTAssertNil(session.propose("👩‍💻 and car", from: finalSeen))
    }

    func testCannotMoveDraftToAnotherFieldInSameProcess() throws {
        let id = UUID()
        let before = snapshot(id, "seed", 4)
        var session = try XCTUnwrap(InlineDictationRangeSession(before))
        let different = snapshot(UUID(), "seed", 4)
        XCTAssertNil(session.propose("new", from: different))
        XCTAssertTrue(session.invalidated)
        XCTAssertNil(session.propose("still blocked", from: before))
    }

    func testOptimisticSetterWithoutObservedChangeInhibitsFutureWrites() throws {
        let id = UUID()
        let before = snapshot(id, "", 0)
        var session = try XCTUnwrap(InlineDictationRangeSession(before))
        let plan = try XCTUnwrap(session.propose("partial", from: before))
        XCTAssertFalse(session.verify(plan, observed: before))
        XCTAssertTrue(session.invalidated)
        XCTAssertNil(session.propose("final", from: before))
    }

    func testSecureAndSplitGraphemeRangesNeverBind() {
        let id = UUID()
        XCTAssertNil(InlineDictationRangeSession(snapshot(id, "", 0, secure: true)))
        XCTAssertNil(InlineDictationRangeSession(snapshot(id, "👩‍💻", 1)))
    }
}
