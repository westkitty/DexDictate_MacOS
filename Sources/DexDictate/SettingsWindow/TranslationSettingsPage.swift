import DexDictateKit
import SwiftUI
import Translation

/// Settings → Translation. Both features are off until switched on here.
struct TranslationSettingsPage: View {
    @AppStorage(TranslationPreferences.speakKey) private var isSpeakEnabled = false
    @AppStorage(TranslationPreferences.selectionKey) private var isSelectionEnabled = false
    @ObservedObject private var service = TranslationService.shared
    @ObservedObject private var settings = AppSettings.shared

    @State private var testResult: String?
    @State private var isTesting = false

    private var readiness: TranslationReadiness? {
        let states = [TranslationPair.englishToSpanish, .spanishToEnglish].map { service.readiness[$0] }
        guard states.allSatisfy({ $0 != nil }) else { return nil }
        return states.compactMap { $0 }.first { $0 != .ready } ?? .ready
    }

    private var canEnable: Bool {
        readiness != .unsupportedOS && readiness != .unsupportedPair
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SurfaceTokens.settingsSectionSpacing) {
                Text(SettingsPage.translation.title)
                    .font(.title2.bold())
                note("Translated on this Mac by Apple's Translation framework. Your messages aren't sent anywhere.")

                languageStatus
                Divider()
                speakSection
                selectionSection
                Divider()
                testSection
                timings
            }
            .padding(SurfaceTokens.settingsPagePadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .task { await service.refreshReadiness() }
    }

    @ViewBuilder
    private var languageStatus: some View {
        switch readiness {
        case .ready:
            Label("Spanish is ready", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .needsDownload:
            if #available(macOS 15, *) {
                SpanishDownloadRow { await service.refreshReadiness() }
            }
        case .unsupportedOS, .unsupportedPair:
            WarningCallout(text: "Translation between English and Spanish needs macOS 26 or later.")
        case nil:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking for Spanish…")
            }
        }
    }

    private var speakSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Speak → Spanish", isOn: $isSpeakEnabled)
                .disabled(!canEnable)
            note("Hold ⇧ Shift while you press your dictation trigger (\(settings.userShortcut.displayString)), then speak English. The Spanish is pasted at your cursor.")
            if TranslationShortcutPolicy.triggerAlreadyUsesShift(settings.userShortcut) {
                WarningCallout(text: "Your dictation trigger already uses Shift. Choose one without it to use Speak → Spanish.")
            }
        }
    }

    private var selectionSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Highlight → English", isOn: $isSelectionEnabled)
                .disabled(!canEnable)
            note("Highlight Spanish text and press ⌃⌥T (Control-Option-T).")
            note("Some apps only share highlighted text through Copy. DexDictate then copies it for a moment and puts your clipboard back. A clipboard-history app may still record it.")
        }
    }

    private var testSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Translate a test phrase") {
                Task { await runTest() }
            }
            .disabled(isTesting || readiness != .ready)
            if let testResult {
                Text(testResult)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var timings: some View {
        if !service.recentTimings.isEmpty {
            Text("Recent times")
                .font(.headline)
            ForEach(service.recentTimings) { timing in
                Text("\(timing.date.formatted(date: .omitted, time: .standard)) · \(timing.pair == .englishToSpanish ? "To Spanish" : "To English") · \(timing.characterCount) characters · \(timing.summary)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func runTest() async {
        isTesting = true
        defer { isTesting = false }
        do {
            let outcome = try await service.translate("Good morning! Can we meet tomorrow at three?", using: .englishToSpanish)
            testResult = "\(outcome.text)\n\(outcome.timing.summary)"
        } catch {
            testResult = error.localizedDescription
        }
    }
}

/// macOS shows its own download confirmation when the button is pressed.
@available(macOS 15, *)
private struct SpanishDownloadRow: View {
    let onFinished: () async -> Void
    @State private var configuration: TranslationSession.Configuration?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Spanish isn't downloaded yet", systemImage: "arrow.down.circle")
                Button("Download Spanish…", action: requestDownload)
            }
            if let problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .translationTask(configuration) { session in
            do {
                try await session.prepareTranslation()
            } catch {
                problem = error.localizedDescription
            }
            await onFinished()
        }
    }

    private func requestDownload() {
        problem = nil
        guard configuration == nil else {
            configuration?.invalidate()
            return
        }
        let pair = TranslationPair.englishToSpanish
        if #available(macOS 26.4, *) {
            configuration = .init(source: pair.sourceLanguage, target: pair.targetLanguage, preferredStrategy: .lowLatency)
        } else {
            configuration = .init(source: pair.sourceLanguage, target: pair.targetLanguage)
        }
    }
}
