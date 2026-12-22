import SwiftUI
import AVFoundation
import Combine
import DexDictateKit

/// Application entry point. Configures the `MenuBarExtra` scene and wires together
/// `TranscriptionEngine`, `PermissionManager`, and `Settings`.
@main
struct DexDictateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    // Use shared engine to ensure Intents modify the same instance
    @StateObject private var engine = TranscriptionEngine.shared
    @StateObject private var permissionManager = PermissionManager.shared
    @StateObject private var scanner = AudioDeviceScanner()
    private var profileManager: ProfileManager { appDelegate.profileManager }
    @StateObject private var benchmarkCaptureController = BenchmarkCaptureWindowController()
    @StateObject private var settings = AppSettings.shared
    @StateObject private var menuBarIconController = MenuBarIconController.shared
    @StateObject private var modelCatalog = WhisperModelCatalog.shared
    @StateObject private var adaptiveBenchmarkController = AdaptiveBenchmarkController()
    @StateObject private var benchmarkResultsStore = BenchmarkResultsStore.shared
    
    // These controllers have an app lifetime even if the popover never opens.
    private var hudController: FloatingHUDController { appDelegate.hudController }
    private var historyController: HistoryWindowController { appDelegate.historyController }
    private var helpController: HelpWindowController { appDelegate.helpController }
    // Settings Controller
    @StateObject private var settingsWindowController = SettingsWindowController()
    // Packet 14: display-only live preview, default off.
    private var livePreviewController: LivePreviewController { appDelegate.livePreviewController }

    init() {
        Safety.setupDirectories()
        // Last-resort net: record any uncaught Obj-C exception to local diagnostics before exit.
        CrashReporter.install()
        _ = ApplicationContextTracker.shared
    }

    var body: some Scene {
        MenuBarExtra {
            Group {
                if settings.useSlimPopover {
                    // Packet 09 — new slim popover contract. Stage A: reachable only via
                    // this debug flag (default off). Stage B flips the default to true.
                    PopoverRootView(
                        engine: engine,
                        permissionManager: permissionManager,
                        settings: settings,
                        profileManager: profileManager,
                        livePreviewController: livePreviewController,
                        onDetachHistory: {
                            MainActorAction.run { historyController.show() }
                        },
                        onOpenHelp: {
                            MainActorAction.run { helpController.show() }
                        },
                        onOpenSettings: {
                            MainActorAction.run {
                                settingsWindowController.show(
                                    scanner: scanner,
                                    benchmarkCaptureController: benchmarkCaptureController,
                                    historyController: historyController,
                                    profileManager: profileManager,
                                    adaptiveBenchmarkController: adaptiveBenchmarkController
                                )
                            }
                        },
                        onRequestOnboardingDebug: {
                            MainActorAction.run { appDelegate.presentOnboardingForDebug() }
                        }
                    )
                } else {
                    AntiGravityMainView(
                        engine: engine,
                        permissionManager: permissionManager,
                        settings: settings,
                        scanner: scanner,
                        profileManager: profileManager,
                        benchmarkCaptureController: benchmarkCaptureController,
                        menuBarIconController: menuBarIconController,
                        modelCatalog: modelCatalog,
                        adaptiveBenchmarkController: adaptiveBenchmarkController,
                        benchmarkResultsStore: benchmarkResultsStore,
                        onDetachHistory: {
                            MainActorAction.run { historyController.show() }
                        },
                        onOpenHelp: {
                            MainActorAction.run { helpController.show() }
                        },
                        onOpenSettings: {
                            MainActorAction.run {
                                settingsWindowController.show(
                                    scanner: scanner,
                                    benchmarkCaptureController: benchmarkCaptureController,
                                    historyController: historyController,
                                    profileManager: profileManager,
                                    adaptiveBenchmarkController: adaptiveBenchmarkController
                                )
                            }
                        },
                        onRequestOnboardingDebug: {
                            MainActorAction.run { appDelegate.presentOnboardingForDebug() }
                        }
                    )
                }
            }
            .onAppear {
                // Fires every time the MenuBarExtra popover opens.
                permissionManager.startMonitoring(engine: engine)
                permissionManager.refreshPermissions()
                profileManager.synchronizeBundledVocabulary(with: engine.vocabularyManager)
                profileManager.refreshDynamicContent()
                ExperimentFlags.applyRuntimeSettings(settings)
                modelCatalog.refresh()

                let modelResolution = modelCatalog.resolveSelection(savedID: settings.activeWhisperModelID)
                if modelResolution.resolvedID != settings.activeWhisperModelID {
                    settings.activeWhisperModelID = modelResolution.resolvedID
                }

                historyController.setup(engine: engine, vocabularyManager: engine.vocabularyManager)
                adaptiveBenchmarkController.start(engine: engine)
                // Packet 13: observes TranscriptionHistory (not TranscriptionEngine) for
                // newly-committed transcripts. Idempotent — safe on every popover open.
                SmartCleanupCoordinator.shared.start(history: engine.history)

                // Engine already running (started at launch). Nothing more to do.
                // `engine.state` alone can't distinguish "launch startup is still in flight"
                // (state hasn't caught up to non-.stopped yet) from "launch startup never ran"
                // (onboarding gated it) — didAttemptEngineStartAtLaunch does. Without also
                // checking it, opening the popover fast enough after launch could re-run this
                // whole fallback concurrently with launch's own startup, duplicating restored
                // history entries.
                guard engine.state == .stopped, !appDelegate.didAttemptEngineStartAtLaunch else { return }

                // Fallback: onboarding just completed or launch startup was skipped.
                permissionManager.requestPermissions()
                permissionManager.requestMicrophoneIfNeeded()
                engine.setPermissionManager(permissionManager)

                if let activeModel = modelCatalog.activeDescriptor(settings: settings) {
                    engine.loadWhisperModel(descriptor: activeModel)
                }

                if settings.persistHistory {
                    Task {
                        let saved = await HistoryPersistenceManager.loadAsync()
                        if !saved.isEmpty {
                            for item in saved {
                                engine.history.insert(item)
                            }
                        }
                    }
                }

                Task {
                    await engine.startSystem()
                }

                // Show/hide is decided once, centrally, in FloatingHUDController.refreshVisibility() —
                // it's already visible if Live Preview needs its caption surface, independent
                // of this setting; this call just accounts for the persistent setting too.
                hudController.refreshVisibility()
            }
            .onChange(of: settings.showFloatingHUD) { _, _ in
                hudController.refreshVisibility()
            }
            .onChange(of: settings.useExperimentalNanoHUD) { _, _ in
                hudController.refreshVisibility()
            }
            .onChange(of: settings.localizationMode) { _, _ in
                profileManager.synchronizeFromSettings()
                profileManager.synchronizeBundledVocabulary(with: engine.vocabularyManager)
                profileManager.refreshDynamicContent()
            }
            .onChange(of: settings.activeWhisperModelID) { _, _ in
                modelCatalog.refresh()
                if engine.state == .ready || engine.state == .stopped,
                   let activeModel = modelCatalog.activeDescriptor(settings: settings) {
                    engine.loadWhisperModel(descriptor: activeModel)
                }
            }
            .onChange(of: settings.utteranceEndPreset) { _, _ in
                if engine.state == .ready || engine.state == .stopped {
                    ExperimentFlags.applyRuntimeSettings(settings)
                }
            }
            .onChange(of: settings.enableTrailingTrimExperiment) { _, _ in
                if engine.state == .ready || engine.state == .stopped {
                    ExperimentFlags.applyRuntimeSettings(settings)
                }
            }
            .onChange(of: settings.enableSilenceTrim) { _, _ in
                if engine.state == .ready || engine.state == .stopped {
                    ExperimentFlags.applyRuntimeSettings(settings)
                }
            }
            .onChange(of: engine.lastDictationCompletionAt) { _, newValue in
                if newValue != nil {
                    adaptiveBenchmarkController.noteDictationFinished()
                }
            }
            .onReceive(engine.history.$items.debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)) { items in
                if settings.persistHistory {
                    Task {
                        await HistoryPersistenceManager.saveAsync(items)
                    }
                }
            }
        } label: {
            MenuBarStatusLabel(
                engine: engine,
                settings: settings,
                menuBarIconController: menuBarIconController
            )
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarStatusLabel: View {
    @ObservedObject var engine: TranscriptionEngine
    @ObservedObject var settings: AppSettings
    @ObservedObject var menuBarIconController: MenuBarIconController
    @State private var isPulsing = false
    private let pulseTimer = Timer.publish(every: 0.75, on: .main, in: .common).autoconnect()

    private var isActive: Bool {
        engine.state == .listening || engine.state == .transcribing
    }

    private var activeStatusText: String {
        engine.state == .transcribing ? "Processing" : "Recording"
    }

    var body: some View {
        Group {
            if isActive {
                activeLabel
            } else {
                idleLabel
            }
        }
        .onAppear { isPulsing = isActive }
        .onChange(of: isActive) { _, newValue in
            isPulsing = newValue
        }
        .onReceive(pulseTimer) { _ in
            guard isActive else {
                isPulsing = false
                return
            }

            withAnimation(.easeInOut(duration: 0.28)) {
                isPulsing.toggle()
            }
        }
    }

    @ViewBuilder
    private var idleLabel: some View {
        switch settings.menuBarDisplayMode {
        case .micAndText:
            HStack(spacing: 4) {
                Image(systemName: "mic.fill")
                Text("DexDictate")
            }
        case .micOnly:
            Image(systemName: "mic.fill")
        case .customIcon:
            if let selectedIcon = menuBarIconController.selectedIcon(using: settings),
               let image = menuBarIconController.menuBarImage(for: selectedIcon) {
                MenuBarDexIcon(image: image, isActive: false, isPulsing: false)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "mic.fill")
                    Text("DexDictate")
                }
            }
        case .logoOnly:
            if let image = menuBarIconController.appLogoMenuBarImage() {
                MenuBarDexIcon(image: image, isActive: false, isPulsing: false)
            } else {
                Image(systemName: "mic.fill")
            }
        case .emojiIcon:
            MenuBarEmojiIcon(emoji: settings.selectedMenuBarEmoji, isActive: false, isPulsing: false)
        }
    }

    @ViewBuilder
    private var activeLabel: some View {
        switch settings.menuBarDisplayMode {
        case .micAndText:
            HStack(spacing: 4) {
                Image(systemName: "waveform.circle.fill")
                    .foregroundStyle(.red)
                Text(activeStatusText)
                    .foregroundStyle(.red)
            }
        case .micOnly:
            HStack(spacing: 4) {
                Image(systemName: "waveform.circle.fill")
                    .foregroundStyle(.red)
                Text(activeStatusText)
                    .foregroundStyle(.red)
            }
        case .customIcon:
            if let selectedIcon = menuBarIconController.selectedIcon(using: settings),
               let image = menuBarIconController.menuBarImage(for: selectedIcon) {
                HStack(spacing: 4) {
                    MenuBarDexIcon(image: image, isActive: true, isPulsing: isPulsing)
                    Text(activeStatusText)
                        .foregroundStyle(.red)
                }
            } else {
                Image(systemName: "waveform.circle.fill")
                    .foregroundStyle(.red)
            }
        case .logoOnly:
            if let image = menuBarIconController.appLogoMenuBarImage() {
                HStack(spacing: 4) {
                    MenuBarDexIcon(image: image, isActive: true, isPulsing: isPulsing)
                    Text(activeStatusText)
                        .foregroundStyle(.red)
                }
            } else {
                Image(systemName: "waveform.circle.fill")
                    .foregroundStyle(.red)
            }
        case .emojiIcon:
            HStack(spacing: 4) {
                MenuBarEmojiIcon(emoji: settings.selectedMenuBarEmoji, isActive: true, isPulsing: isPulsing)
                Text(activeStatusText)
                    .foregroundStyle(.red)
            }
        }
    }
}

private struct MenuBarDexIcon: View {
    let image: NSImage
    let isActive: Bool
    let isPulsing: Bool

    var body: some View {
        HStack(spacing: 2) {
            ZStack {
                if isActive {
                    Circle()
                        .fill(Color.red.opacity(isPulsing ? 0.28 : 0.14))
                        .frame(width: 22, height: 22)
                }

                Image(nsImage: image)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .foregroundStyle(isActive ? .red : .primary)
                    .frame(width: 19, height: 19)
                    .scaleEffect(isActive && isPulsing ? 1.06 : 1)
            }

            if isActive {
                MenuBarRecordingBadge(isPulsing: isPulsing)
            }
        }
    }
}

private struct MenuBarEmojiIcon: View {
    let emoji: String
    let isActive: Bool
    let isPulsing: Bool

    var body: some View {
        HStack(spacing: 2) {
            ZStack {
                if isActive {
                    Circle()
                        .fill(Color.red.opacity(isPulsing ? 0.28 : 0.14))
                        .frame(width: 22, height: 22)
                }

                Text(emoji)
                    .font(.system(size: 17))
                    .frame(width: 20, height: 20)
                    .scaleEffect(isActive && isPulsing ? 1.07 : 1)
            }

            if isActive {
                MenuBarRecordingBadge(isPulsing: isPulsing)
            }
        }
    }
}

private struct MenuBarRecordingBadge: View {
    let isPulsing: Bool

    var body: some View {
        Image(systemName: "record.circle.fill")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.red)
            .scaleEffect(isPulsing ? 1.18 : 0.9)
            .shadow(color: .red.opacity(0.45), radius: isPulsing ? 3 : 1)
    }
}


// MARK: - Main View

/// Root content view for the menu bar popover.
struct AntiGravityMainView: View {
    @ObservedObject var engine: TranscriptionEngine
    @ObservedObject var permissionManager: PermissionManager
    @ObservedObject var settings: AppSettings
    @ObservedObject var scanner: AudioDeviceScanner
    @ObservedObject var profileManager: ProfileManager
    @ObservedObject var benchmarkCaptureController: BenchmarkCaptureWindowController
    @ObservedObject var menuBarIconController: MenuBarIconController
    @ObservedObject var modelCatalog: WhisperModelCatalog
    @ObservedObject var adaptiveBenchmarkController: AdaptiveBenchmarkController
    @ObservedObject var benchmarkResultsStore: BenchmarkResultsStore
    @State private var expandedHistory: Bool = false
    @State private var isDroppingFile: Bool = false
    @State private var cachedWatermarkImage: NSImage? = nil
    @State private var isQuickSettingsExpanded: Bool = false

    // MenuBarExtra(.window) ignores runtime .frame(height:) changes — the window size is
    // fixed at first presentation. A single constant avoids any attempted resize that macOS
    // silently drops, which was causing the ScrollView to believe no scrolling was needed.
    // The preferred 560 is capped to the usable screen height so the window (and its
    // scrollbar) always stays on-screen on short displays, keeping every panel reachable.
    private var popoverHeight: CGFloat { PopoverSizing.cappedHeight(preferred: 560) }

    /// Fixes the Minimalist theme seam (Packet 11): the header sat on the same
    /// theme-following background as the rest of the popover but its text/icons were
    /// hardcoded white, so under Minimalist (white background) the header title and
    /// buttons were invisible. Follows the same pattern already used a few lines below
    /// for the giant "DEXDICTATE" watermark text.
    private var headerForegroundColor: Color {
        settings.appearanceTheme == .minimalist ? .black : .white
    }

    var onDetachHistory: (() -> Void)?
    var onOpenHelp: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onRequestOnboardingDebug: (() -> Void)?

    var body: some View {
        ZStack {
            if settings.appearanceTheme == .system {
                Color.clear
                    .background(.ultraThinMaterial)
                    .ignoresSafeArea()
            } else {
                settings.themeBackgroundColor
                    .ignoresSafeArea()
            }

            // Large app-icon watermark behind all content — cached to avoid disk I/O on every body re-render.
            if let nsImage = cachedWatermarkImage {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 200, height: 200)
                    .opacity(0.12)
                    .allowsHitTesting(false)
            }
            Text("DEXDICTATE")
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .tracking(4)
                .foregroundStyle(
                    settings.appearanceTheme == .minimalist
                    ? Color.black.opacity(0.12)
                    : Color.white.opacity(0.12)
                )
                .rotationEffect(.degrees(-18))
                .allowsHitTesting(false)

            // Three-region layout:
            //   1. Pinned title bar (never scrolls off)
            //   2. Scrollable body (dictation OR settings depending on state)
            //   3. Pinned status strip
            // The outer frame is a static constant — MenuBarExtra(.window) ignores runtime
            // height changes, so there is no dynamic sizing here.
            VStack(spacing: 0) {

                // ── REGION 1: PINNED TITLE ─────────────────────────────────────
                ZStack {
                    Text("DexDictate")
                        .font(.headline)
                        .foregroundStyle(headerForegroundColor)
                        .frame(maxWidth: .infinity)

                    HStack(spacing: 6) {
                        ChromeIconButton(
                            systemName: "power",
                            accessibilityText: "Quit DexDictate",
                            tint: headerForegroundColor
                        ) {
                            NSApplication.shared.terminate(nil)
                        }
                        Spacer()
                        ChromeIconButton(
                            systemName: "gearshape",
                            accessibilityText: "Open Settings",
                            tint: headerForegroundColor
                        ) {
                            onOpenSettings?()
                        }
                        .help(NSLocalizedString("Settings…", comment: ""))
                        ChromeIconButton(
                            systemName: "questionmark.circle",
                            accessibilityText: "Open Help",
                            tint: headerForegroundColor
                        ) {
                            onOpenHelp?()
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.top, 8)
                .padding(.bottom, 6)

                Divider().opacity(0.2).padding(.horizontal, 12)

                // ── REGION 2: SCROLLABLE BODY ──────────────────────────────────
                // When Quick Settings is collapsed this shows dictation content.
                // When expanded it shows only the settings panels. The two together
                // are taller than the screen, so we swap — same pattern as the
                // experimental UI's screen enum. Both regions scroll independently
                // within the fixed window.
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 0) {
                        if !isQuickSettingsExpanded {
                            VStack(spacing: 15) {
                                if settings.showFlavorTicker {
                                    FlavorTickerView(
                                        text: profileManager.currentFlavorLine?.text ?? "",
                                        animateWhenNeeded: settings.animateFlavorTicker
                                    )
                                }

                                if settings.showDictationStats {
                                    StatsTickerView(
                                        history: engine.history,
                                        animateWhenNeeded: settings.animateFlavorTicker
                                    )
                                }

                                PermissionBannerView(permissionManager: permissionManager)

                                HistoryView(
                                    history: engine.history,
                                    statusText: engine.statusText,
                                    liveTranscript: engine.liveTranscript,
                                    inputLevel: engine.inputLevel,
                                    isListening: engine.state == .listening || engine.state == .transcribing,
                                    expanded: $expandedHistory,
                                    onDetach: onDetachHistory,
                                    silenceCountdown: engine.silenceCountdown
                                )

                                ControlsView(
                                    engine: engine,
                                    adaptiveBenchmarkController: adaptiveBenchmarkController
                                )

                                FooterView(
                                    settings: settings,
                                    onHiddenDebugTrigger: {
                                        onRequestOnboardingDebug?()
                                    }
                                )
                            }
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity)

                            Divider().opacity(0.3)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 4)
                        }

                        QuickSettingsView(
                            engine: engine,
                            settings: settings,
                            scanner: scanner,
                            profileManager: profileManager,
                            benchmarkCaptureController: benchmarkCaptureController,
                            vocabularyManager: engine.vocabularyManager,
                            menuBarIconController: menuBarIconController,
                            modelCatalog: modelCatalog,
                            adaptiveBenchmarkController: adaptiveBenchmarkController,
                            benchmarkResultsStore: benchmarkResultsStore,
                            isExpanded: $isQuickSettingsExpanded
                        )
                    }
                }

                // ── REGION 3: PINNED UNDO ──────────────────────────────────────
                // Outside the ScrollView and outside the Quick Settings screen swap, so
                // expanding Quick Settings cannot compose it away — see `PopoverUndoFooter`.
                Divider().opacity(0.2).padding(.horizontal, 12)
                PopoverUndoFooter(engine: engine)
            }
        }
        .frame(width: 320, height: popoverHeight)
        .animation(.none, value: isQuickSettingsExpanded)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.cyan.opacity(isDroppingFile ? 0.8 : 0), lineWidth: 2)
                .animation(.easeInOut(duration: 0.15), value: isDroppingFile)
        )
        .sheet(item: importedFileResultBinding) { result in
            ImportedFileTranscriptionSheet(result: result) {
                MainActorAction.run {
                    engine.dismissImportedFileResult()
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDroppingFile) { providers in
            guard engine.state == .ready else { return false }
            providers.first?.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                Task { @MainActor in
                    engine.transcribeAudioFile(url: url)
                }
            }
            return true
        }
        .onAppear {
            cachedWatermarkImage = loadWatermarkImage()
            logResolvedRoute()
        }
        .onChange(of: isQuickSettingsExpanded) { _, _ in
            logResolvedRoute()
        }
        .onChange(of: profileManager.currentWatermarkAsset?.url) { _, _ in
            cachedWatermarkImage = loadWatermarkImage()
        }
    }

    /// Same route diagnostic the slim popover emits, so whichever interface the user is on
    /// says so in the log rather than being inferred. No transcript or field content.
    private func logResolvedRoute() {
        let diagnostic = PopoverRouteDiagnostic(
            route: PopoverRoute.resolve(useSlimPopover: settings.useSlimPopover),
            screen: isQuickSettingsExpanded ? .quickSettings : .main,
            useSlimPopover: settings.useSlimPopover,
            useExperimentalStateFirstUI: settings.useExperimentalStateFirstUI,
            useExperimentalCommandPalette: settings.useExperimentalCommandPalette,
            engineIdentity: String(UInt(bitPattern: ObjectIdentifier(engine).hashValue), radix: 16),
            undoAvailability: engine.undoAvailability
        )
        Safety.log(diagnostic.summary, category: .general)
    }

    private func loadWatermarkImage() -> NSImage? {
        if let assetURL = profileManager.currentWatermarkAsset?.url,
           let nsImage = NSImage(contentsOf: assetURL) {
            return nsImage
        }
        if let url = Safety.resourceBundle.url(forResource: "Assets.xcassets/AppIcon.appiconset/icon", withExtension: "png"),
           let nsImage = NSImage(contentsOf: url) {
            return nsImage
        }
        return nil
    }

    private var importedFileResultBinding: Binding<ImportedFileTranscriptionResult?> {
        Binding(
            get: { engine.importedFileResult },
            set: { newValue in
                if newValue == nil {
                    engine.dismissImportedFileResult()
                }
            }
        )
    }
}

// MARK: - Custom Views

/// A single segment of a custom segmented control.
struct TriggerSegment: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background(isSelected ? Color.blue.opacity(0.70) : Color.clear)
                .foregroundStyle(isSelected ? .white : .white.opacity(0.60))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Handles early app-lifecycle callbacks.
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    let profileManager = ProfileManager()
    let hudController = FloatingHUDController()
    let historyController = HistoryWindowController()
    let helpController = HelpWindowController()
    let livePreviewController = LivePreviewController()

    /// Set synchronously the moment `startEngineAtLaunch()` is called — before any of its
    /// `await`s run. `DexDictateApp`'s popover `.onAppear` fallback checks this (not just
    /// `engine.state == .stopped`) before repeating the same bootstrap work, because
    /// `engine.state` doesn't actually leave `.stopped` until this method's own `Task` reaches
    /// `engine.startSystem()` — if the popover is opened before that happens, `state` alone
    /// can't distinguish "launch startup is legitimately still in flight" from "launch startup
    /// was skipped (onboarding gated it)". Without this, the fallback re-ran the history-load
    /// Task concurrently with launch's own, and `TranscriptionHistory.insert` doesn't dedupe by
    /// id, so a fast reopen right after launch could duplicate every restored history entry.
    private(set) var didAttemptEngineStartAtLaunch = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if terminateIfDuplicateInstance() { return }
        configureApplicationIcon()
        configureLivePreview()

        if !AppSettings.shared.hasCompletedOnboarding {
            showOnboarding()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                LaunchIntroController.shared.playIfNeeded()
            }

            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            startEngineAtLaunch()
        }
    }

    private func configureLivePreview() {
        let engine = TranscriptionEngine.shared
        historyController.setup(engine: engine, vocabularyManager: engine.vocabularyManager)
        hudController.setup(
            engine: engine,
            profileManager: profileManager,
            livePreviewController: livePreviewController,
            onDetachHistory: { [weak self] in MainActorAction.run { self?.historyController.show() } },
            onOpenHelp: { [weak self] in MainActorAction.run { self?.helpController.show() } }
        )
        livePreviewController.start(engine: engine)
    }

    /// Starts the engine before the user first opens the menu bar popover.
    private func startEngineAtLaunch() {
        didAttemptEngineStartAtLaunch = true
        let engine = TranscriptionEngine.shared
        let permissionManager = PermissionManager.shared
        let settings = AppSettings.shared
        let modelCatalog = WhisperModelCatalog.shared

        permissionManager.startMonitoring(engine: engine)
        permissionManager.refreshPermissions()
        engine.setPermissionManager(permissionManager)

        modelCatalog.refresh()
        let resolution = modelCatalog.resolveSelection(savedID: settings.activeWhisperModelID)
        if resolution.resolvedID != settings.activeWhisperModelID {
            settings.activeWhisperModelID = resolution.resolvedID
        }
        if let activeModel = modelCatalog.activeDescriptor(settings: settings) {
            engine.loadWhisperModel(descriptor: activeModel)
        }

        Task {
            if settings.persistHistory {
                let saved = await HistoryPersistenceManager.loadAsync()
                if !saved.isEmpty {
                    for item in saved { engine.history.insert(item) }
                }
            }
            await engine.startSystem()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
    }

    /// If another DexDictate instance is already running, activate it and terminate this one.
    /// Prevents the duplicate menu-bar item / popover that occurs when more than one copy of
    /// the app is launched (most commonly: two installed bundles sharing one bundle id).
    /// Returns true if this process is terminating as a duplicate.
    private func terminateIfDuplicateInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let pids = running.map { $0.processIdentifier }
        let currentPID = ProcessInfo.processInfo.processIdentifier

        guard let existingPID = InstanceGuard.existingInstancePID(allInstancePIDs: pids, currentPID: currentPID) else {
            return false
        }

        Safety.log(
            "Duplicate DexDictate instance detected (existing pid \(existingPID)); activating it and terminating this launch.",
            category: .lifecycle
        )
        running.first { $0.processIdentifier == existingPID }?.activate(options: [.activateAllWindows])
        NSApp.terminate(nil)
        return true
    }

    private var onboardingWindow: NSWindow?

    private func configureApplicationIcon() {
        let iconCandidates: [URL?] = [
            Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
            Bundle.main.resourceURL?.appendingPathComponent("AppIcon.icns"),
        ]

        for iconURL in iconCandidates.compactMap({ $0 }) {
            guard let icon = NSImage(contentsOf: iconURL) else { continue }
            NSApp.applicationIconImage = icon
            return
        }
    }

    private func showOnboarding() {
        // Reuse existing window if already showing
        if let existing = onboardingWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = NSLocalizedString("Welcome to DexDictate", comment: "Onboarding window title")
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 520, height: 480))
        let onView = OnboardingView(
            settings: AppSettings.shared,
            permissionManager: PermissionManager.shared,
            onboardingWindow: window
        )
        window.contentViewController = NSHostingController(rootView: onView)
        window.center()
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        onboardingWindow = window
    }

    func presentOnboardingForDebug() {
        showOnboarding()
    }
}
