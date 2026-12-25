import XCTest
@testable import DexDictateKit

@MainActor
final class LiveTranslationTests: XCTestCase {
    private let translator = FakeTranslator()
    private var shown: [TranslationPresentation] = []

    private func makeService() -> TranslationService {
        let service = TranslationService(translator: translator)
        service.presenter = { [weak self] in self?.shown.append($0) }
        return service
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Timed out waiting")
    }

    private func live(_ english: String, _ translation: String) -> TranslationPresentation {
        .live(english: english, translation: translation, pair: .englishToSpanish)
    }

    func testEnglishShowsAtOnceAndTheTranslationFollows() async throws {
        let sut = LiveTranslation(pause: .milliseconds(1))
        sut.begin(.englishToSpanish, using: makeService())
        sut.update("Hello there")
        XCTAssertEqual(shown, [live("Hello there", "")])
        try await waitUntil { shown.last == live("Hello there", "es:Hello there") }
        sut.end()
        XCTAssertEqual(shown.last, .liveEnded)
    }

    func testFinishedSentencesAreTranslatedOnce() async throws {
        let sut = LiveTranslation(pause: .milliseconds(1))
        let service = makeService()
        sut.begin(.englishToSpanish, using: service)
        sut.update("I am home.")
        try await waitUntil { shown.last == live("I am home.", "es:I am home.") }
        sut.update("I am home. Are you?")
        try await waitUntil { shown.last == live("I am home. Are you?", "es:I am home. es:Are you?") }

        XCTAssertEqual(translator.requests, [["I am home."], ["Are you?"]])
        XCTAssertTrue(service.recentTimings.isEmpty, "Previews aren't results")
    }

    func testAFailedPreviewKeepsShowingTheEnglish() async throws {
        translator.respond = { _ in throw TranslationFailure.emptyResult }
        let sut = LiveTranslation(pause: .milliseconds(1))
        sut.begin(.englishToSpanish, using: makeService())
        sut.update("Hello")
        try await waitUntil { translator.requests.count == 1 }
        sut.update("Hello there")
        XCTAssertEqual(shown.last, live("Hello there", ""))
    }

    func testALateTranslationNeverReachesTheNextRecording() async throws {
        translator.respond = { lines in
            try? await Task.sleep(for: .milliseconds(60))
            return lines.map { "es:\($0)" }
        }
        let sut = LiveTranslation(pause: .milliseconds(1))
        let service = makeService()
        sut.begin(.englishToSpanish, using: service)
        sut.update("First")
        try await waitUntil { translator.requests.count == 1 }
        sut.begin(.englishToSpanish, using: service)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(shown, [live("First", ""), .liveEnded])
    }

    func testPlainDictationShowsNothing() {
        let sut = LiveTranslation()
        sut.update("Hello")
        sut.end()
        XCTAssertTrue(shown.isEmpty)
        XCTAssertTrue(translator.requests.isEmpty)
    }
}
