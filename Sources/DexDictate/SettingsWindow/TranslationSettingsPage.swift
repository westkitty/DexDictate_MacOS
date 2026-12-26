import DexDictateKit
import SwiftUI
import Translation

/// Settings → Translation. Both features are off until switched on here.
struct TranslationSettingsPage: View {
    @AppStorage(TranslationPreferences.speakKey) private var isSpeakEnabled = false
    @AppStorage(TranslationPreferences.selectionKey) private var isSelectionEnabled = false
    @AppStorage(TranslationPreferences.shiftHighlightKey) private var isShiftHighlightEnabled = true
    @AppStorage(TranslationPreferences.languagesKey) private var storedLanguages = ""
    @AppStorage(TranslationPreferences.speakLanguageKey) private var storedSpeakLanguage = ""
    @AppStorage(TranslationPreferences.speakShortcutKey) private var speakShortcutData = Data()
    @AppStorage(TranslationPreferences.selectionShortcutKey) private var selectionShortcutData = Data()
    @AppStorage(TranslationPreferences.screenKey) private var isScreenEnabled = false
    @AppStorage(TranslationPreferences.screenShortcutKey) private var screenShortcutData = Data()
    @ObservedObject private var service = TranslationService.shared
    @ObservedObject private var settings = AppSettings.shared

    @State private var testResult: String?
    @State private var isTesting = false

    private var languages: [String] { TranslationLanguages.parse(storedLanguages) }

    private var speakLanguage: String {
        TranslationLanguages.speakLanguage(chosen: storedSpeakLanguage, among: languages)
    }

    private var speakName: String { TranslationLanguages.name(speakLanguage) }

    private var canEnable: Bool {
        languages.contains { language in
            let readiness = service.readiness(of: language)
            return readiness != .unsupportedOS && readiness != .unsupportedPair
        }
    }

    /// Languages that can still be added, by name.
    private var addableLanguages: [String] {
        service.supportedLanguages
            .filter { !languages.contains($0) }
            .sorted { TranslationLanguages.name($0) < TranslationLanguages.name($1) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SurfaceTokens.settingsSectionSpacing) {
                Text(SettingsPage.translation.title)
                    .font(.title2.bold())
                note("Translated on this Mac by Apple's Translation framework. Your messages aren't sent anywhere.")

                languageSection
                Divider()
                speakSection
                selectionSection
                screenSection
                Divider()
                testSection
                timings
            }
            .padding(SurfaceTokens.settingsPagePadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .task {
            await service.loadSupportedLanguages()
            await service.refreshReadiness()
        }
    }

    private var languageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Languages")
                .font(.headline)
            ForEach(languages, id: \.self) { language in
                TranslationLanguageRow(
                    language: language,
                    readiness: service.readiness(of: language),
                    onRemove: languages.count > 1 ? { remove(language) } : nil,
                    onFinished: { await service.refreshReadiness() }
                )
            }
            Menu("Add language…") {
                ForEach(addableLanguages, id: \.self) { language in
                    Button(TranslationLanguages.name(language)) { add(language) }
                }
            }
            .fixedSize()
            .disabled(addableLanguages.isEmpty)
            if !canEnable {
                WarningCallout(text: "Translation needs macOS 26 or later.")
            }
            note("Removing a language here doesn't delete its download. macOS keeps those in System Settings → General → Language & Region → Translation Languages.")
        }
    }

    private func add(_ language: String) {
        storedLanguages = TranslationLanguages.store(languages + [language])
        Task { await service.refreshReadiness() }
    }

    private func remove(_ language: String) {
        storedLanguages = TranslationLanguages.store(languages.filter { $0 != language })
    }

    private var selectionShortcut: AppSettings.UserShortcut {
        TranslationPreferences.decode(selectionShortcutData) ?? TranslationPreferences.defaultSelectionShortcut
    }

    private var customSpeakShortcut: AppSettings.UserShortcut? {
        TranslationPreferences.decode(speakShortcutData)
    }

    private var speakShortcut: AppSettings.UserShortcut {
        customSpeakShortcut ?? TranslationShortcutPolicy.shiftedTrigger(settings.userShortcut)
    }

    private var speakSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Speak → \(speakName)", isOn: $isSpeakEnabled)
                .disabled(!canEnable)
            if languages.count > 1 {
                Picker("Speak into:", selection: Binding(get: { speakLanguage }, set: { storedSpeakLanguage = $0 })) {
                    ForEach(languages, id: \.self) { Text(TranslationLanguages.name($0)).tag($0) }
                }
                .fixedSize()
            }
            ShortcutRecorder(title: "Hotkey:", displayString: speakShortcut.displayString) { candidate in
                if let problem = problem(with: candidate, for: .speak) { return .init(wasSaved: false, message: problem) }
                speakShortcutData = TranslationPreferences.encode(candidate)
                return .init(wasSaved: true, message: nil)
            }
            if customSpeakShortcut != nil {
                Button("Use Shift + dictation trigger") { speakShortcutData = Data() }
                    .controlSize(.small)
            }
            note(settings.triggerMode == .holdToTalk
                 ? "Hold the hotkey while you speak English. The \(speakName) is pasted at your cursor."
                 : "Press the hotkey, speak English, then press it or your dictation trigger to stop. The \(speakName) is pasted at your cursor.")
            if customSpeakShortcut == nil, TranslationShortcutPolicy.triggerAlreadyUsesShift(settings.userShortcut) {
                WarningCallout(text: "Your dictation trigger already uses Shift, so this needs its own hotkey.")
            } else if let problem = problem(with: speakShortcut, for: .speak), customSpeakShortcut != nil {
                WarningCallout(text: problem)
            }
        }
    }

    private var selectionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Highlight → English", isOn: $isSelectionEnabled)
                .disabled(!canEnable)
            Toggle("Hold Shift while highlighting", isOn: $isShiftHighlightEnabled)
                .disabled(!canEnable || !isSelectionEnabled)
            note("The English appears when you let go of the mouse. If holding Shift selects too much, start dragging first, then press Shift before you let go.")
            ShortcutRecorder(title: "Hotkey:", displayString: selectionShortcut.displayString) { candidate in
                if let problem = problem(with: candidate, for: .selection) { return .init(wasSaved: false, message: problem) }
                selectionShortcutData = TranslationPreferences.encode(candidate)
                return .init(wasSaved: true, message: nil)
            }
            if selectionShortcut != TranslationPreferences.defaultSelectionShortcut {
                Button("Use Control-Option-T") { selectionShortcutData = Data() }
                    .controlSize(.small)
            }
            note(languages.count > 1
                 ? "Or highlight text in any language above, then press the hotkey. Very short text can be mistaken for a similar language."
                 : "Or highlight \(speakName) text, then press the hotkey.")
            note("Some apps only share highlighted text through Copy. DexDictate then copies it for a moment and puts your clipboard back. A clipboard-history app may still record it.")
            if let problem = problem(with: selectionShortcut, for: .selection) {
                WarningCallout(text: problem)
            }
        }
    }

    private var screenShortcut: AppSettings.UserShortcut {
        TranslationPreferences.decode(screenShortcutData) ?? TranslationPreferences.defaultScreenShortcut
    }

    private var screenSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Window → English", isOn: $isScreenEnabled)
                .disabled(!canEnable)
            ShortcutRecorder(title: "Hotkey:", displayString: screenShortcut.displayString) { candidate in
                if let problem = problem(with: candidate, for: .screen) { return .init(wasSaved: false, message: problem) }
                screenShortcutData = TranslationPreferences.encode(candidate)
                return .init(wasSaved: true, message: nil)
            }
            if screenShortcut != TranslationPreferences.defaultScreenShortcut {
                Button("Use Control-Option-R") { screenShortcutData = Data() }
                    .controlSize(.small)
            }
            note("Click a window, then press the hotkey. Text in your added languages is covered with English in red until you press it again.")
            note("macOS asks for Screen Recording the first time. DexDictate only looks at the window you picked, reads it on this Mac and doesn't save pictures.")
            if let problem = problem(with: screenShortcut, for: .screen) {
                WarningCallout(text: problem)
            }
        }
    }

    private func problem(with shortcut: AppSettings.UserShortcut, for action: TranslationShortcutAction) -> String? {
        TranslationShortcutPolicy.problem(
            with: shortcut,
            for: action,
            trigger: settings.userShortcut,
            taken: [.speak: speakShortcut, .selection: selectionShortcut, .screen: screenShortcut]
        )
    }

    private var testSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Translate a test phrase") {
                Task { await runTest() }
            }
            .disabled(isTesting || service.readiness(of: speakLanguage) != .ready)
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
                Text("\(timing.date.formatted(date: .omitted, time: .standard)) · To \(timing.pair.targetName) · \(timing.characterCount) characters · \(timing.summary)")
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
            let outcome = try await service.translate("Good morning! Can we meet tomorrow at three?", using: .speaking(into: speakLanguage))
            testResult = "\(outcome.text)\n\(outcome.timing.summary)"
        } catch {
            testResult = error.localizedDescription
        }
    }
}

/// One added language: whether it's downloaded, and how to download or remove it.
private struct TranslationLanguageRow: View {
    let language: String
    let readiness: TranslationReadiness?
    let onRemove: (() -> Void)?
    let onFinished: () async -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(TranslationLanguages.name(language))
                .frame(width: 150, alignment: .leading)
            status
            Spacer()
            if let onRemove {
                Button("Remove", action: onRemove)
                    .controlSize(.small)
                    .accessibilityLabel("Remove \(TranslationLanguages.name(language))")
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch readiness {
        case .ready:
            Label("Ready", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .needsDownload:
            if #available(macOS 15, *) {
                TranslationDownloadButton(language: language, onFinished: onFinished)
            }
        case .unsupportedPair, .unsupportedOS:
            Text("Not available on this Mac")
                .foregroundStyle(.secondary)
        case nil:
            ProgressView().controlSize(.small)
        }
    }
}

/// macOS shows its own download confirmation when the button is pressed.
@available(macOS 15, *)
private struct TranslationDownloadButton: View {
    let language: String
    let onFinished: () async -> Void
    @State private var configuration: TranslationSession.Configuration?
    @State private var isDownloading = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(isDownloading ? "Downloading…" : "Download…", action: requestDownload)
                .disabled(isDownloading)
                .accessibilityLabel("Download \(TranslationLanguages.name(language))")
            if let problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .translationTask(configuration) { session in
            do {
                try await session.prepareTranslation()
            } catch {
                problem = error.localizedDescription
            }
            isDownloading = false
            await onFinished()
        }
    }

    private func requestDownload() {
        problem = nil
        isDownloading = true
        guard configuration == nil else {
            configuration?.invalidate()
            return
        }
        let pair = TranslationPair.speaking(into: language)
        if #available(macOS 26.4, *) {
            configuration = .init(source: pair.sourceLanguage, target: pair.targetLanguage, preferredStrategy: .lowLatency)
        } else {
            configuration = .init(source: pair.sourceLanguage, target: pair.targetLanguage)
        }
    }
}
