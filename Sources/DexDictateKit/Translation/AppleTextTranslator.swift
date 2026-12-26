import Foundation
import Translation

/// Apple's on-device Translation framework, used without a window (macOS 26 and later).
@available(macOS 26, *)
@MainActor
final class AppleTextTranslator: TextTranslating {
    private var sessions: [TranslationPair: TranslationSession] = [:]
    private var warmUps: [TranslationPair: Task<Void, Never>] = [:]
    private var lastUsed: [TranslationPair: Date] = [:]
    private static let staysWarmFor: TimeInterval = 60

    private func availability() -> LanguageAvailability {
        if #available(macOS 26.4, *) { return LanguageAvailability(preferredStrategy: .lowLatency) }
        return LanguageAvailability()
    }

    func supportedLanguages() async -> [String] {
        await availability().supportedLanguages.map(\.minimalIdentifier)
    }

    func readiness(for pair: TranslationPair) async -> TranslationReadiness {
        let availability = availability()
        switch await availability.status(from: pair.sourceLanguage, to: pair.targetLanguage) {
        case .installed: return .ready
        case .supported: return .needsDownload
        case .unsupported: return .unsupportedPair
        @unknown default: return .unsupportedPair
        }
    }

    func warmUp(_ pair: TranslationPair) {
        if let used = lastUsed[pair], Date().timeIntervalSince(used) < Self.staysWarmFor { return }
        guard warmUps[pair] == nil else { return }
        let session = session(for: pair)
        warmUps[pair] = Task { [weak self] in
            _ = try? await session.translate("OK")
            self?.warmUps[pair] = nil
            self?.lastUsed[pair] = Date()
        }
    }

    func translate(_ lines: [String], using pair: TranslationPair) async throws -> [String] {
        await warmUps[pair]?.value
        let session = session(for: pair)
        let requests = lines.enumerated().map { index, line in
            TranslationSession.Request(sourceText: line, clientIdentifier: String(index))
        }
        do {
            let responses = try await session.translations(from: requests)
            lastUsed[pair] = Date()
            let byLine = Dictionary(
                responses.map { ($0.clientIdentifier ?? "", $0.targetText) },
                uniquingKeysWith: { first, _ in first }
            )
            return lines.indices.map { byLine[String($0)] ?? "" }
        } catch {
            // A failed session may stay unusable, so the next message gets a new one.
            sessions[pair] = nil
            if TranslationError.notInstalled ~= error { throw TranslationFailure.needsDownload(pair) }
            throw TranslationFailure.failed(error.localizedDescription)
        }
    }

    func abandon(_ pair: TranslationPair) {
        warmUps[pair]?.cancel()
        warmUps[pair] = nil
        sessions[pair]?.cancel()
        sessions[pair] = nil
    }

    private func session(for pair: TranslationPair) -> TranslationSession {
        if let existing = sessions[pair] { return existing }
        let session: TranslationSession
        if #available(macOS 26.4, *) {
            session = TranslationSession(
                installedSource: pair.sourceLanguage, target: pair.targetLanguage, preferredStrategy: .lowLatency
            )
        } else {
            session = TranslationSession(installedSource: pair.sourceLanguage, target: pair.targetLanguage)
        }
        sessions[pair] = session
        return session
    }
}

/// Used on macOS versions without window-free translation.
@MainActor
final class UnavailableTextTranslator: TextTranslating {
    func supportedLanguages() async -> [String] { [] }
    func readiness(for pair: TranslationPair) async -> TranslationReadiness { .unsupportedOS }
    func warmUp(_ pair: TranslationPair) {}
    func abandon(_ pair: TranslationPair) {}
    func translate(_ lines: [String], using pair: TranslationPair) async throws -> [String] {
        throw TranslationFailure.unsupportedOS
    }
}

public extension TranslationPair {
    var sourceLanguage: Locale.Language { Locale.Language(identifier: source) }
    var targetLanguage: Locale.Language { Locale.Language(identifier: target) }
}
