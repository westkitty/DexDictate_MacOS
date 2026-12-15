import XCTest
@testable import DexDictateKit

final class DictationSessionHealthPersistenceTests: XCTestCase {
    func testSummaryCopiesOnlyOperationalFields() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)
        health.markCapture(sampleCount: 8_000, sampleRate: 16_000, rejection: nil, for: session)
        health.markDelivery(.savedOnly, for: session)

        let summary = DictationSessionHealthSummary(health: health)

        XCTAssertEqual(summary.stage, .captured)
        XCTAssertEqual(summary.durationMilliseconds, 500)
        XCTAssertEqual(summary.deliveryState, .savedOnly)
        XCTAssertFalse(String(describing: summary).contains(session.uuidString))
    }

    func testStoreKeepsNewestBoundedSummaries() {
        let store = DictationSessionHealthStore(fileURL: temporaryStoreURL(), maximumEntries: 2)
        defer { store.clear() }
        var health = DictationSessionHealth.idle
        let session = UUID()
        health.begin(sessionID: session)
        let first = DictationSessionHealthSummary(health: health, createdAt: Date(timeIntervalSince1970: 1))
        let second = DictationSessionHealthSummary(health: health, createdAt: Date(timeIntervalSince1970: 2))
        let third = DictationSessionHealthSummary(health: health, createdAt: Date(timeIntervalSince1970: 3))

        store.save([third, second, first])

        XCTAssertEqual(store.load().map(\.id), [third.id, second.id])
    }

    func testCorruptStoreFailsClosedToEmptyHistory() throws {
        let url = temporaryStoreURL()
        let store = DictationSessionHealthStore(fileURL: url)
        defer { store.clear() }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)

        XCTAssertTrue(store.load().isEmpty)
        let parent = url.deletingLastPathComponent()
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: parent.path)
            .contains(where: { $0.contains("corrupt-") })
        XCTAssertTrue(quarantined)
        try? FileManager.default.removeItem(at: parent)
    }

    @MainActor
    func testHistoryRecordsAndClearsOptInSummaries() {
        let store = DictationSessionHealthStore(fileURL: temporaryStoreURL(), maximumEntries: 2)
        defer { store.clear() }
        let history = DictationSessionHealthHistory(store: store)
        var health = DictationSessionHealth.idle
        health.begin(sessionID: UUID())

        history.record(health)
        XCTAssertEqual(history.entries.count, 1)
        history.clear()
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertTrue(store.load().isEmpty)
    }

    func testSummaryExportContainsNoSessionIdentityOrSpeechContent() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)
        health.markCommandState(.recognized, for: session)
        health.markDelivery(.copiedOnly, for: session)
        let summary = DictationSessionHealthSummary(health: health)

        XCTAssertTrue(summary.exportText.contains("command=recognized"))
        XCTAssertTrue(summary.exportText.contains("delivery=copiedOnly"))
        XCTAssertFalse(summary.exportText.contains(session.uuidString))
        XCTAssertFalse(summary.exportText.lowercased().contains("transcript"))
    }

    func testPendingDeliveryVerificationIsNotPersistenceReady() {
        let session = UUID()
        var health = DictationSessionHealth.idle
        health.begin(sessionID: session)
        health.markDelivery(.pendingVerification, for: session)
        XCTAssertFalse(health.isReadyForPersistence)
        health.markDelivery(.insertedVerified, for: session)
        XCTAssertTrue(health.isReadyForPersistence)
    }

    private func temporaryStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("DexDictateSessionHealthTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("json")
    }
}
