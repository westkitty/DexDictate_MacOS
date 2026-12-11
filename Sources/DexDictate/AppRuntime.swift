import Foundation
import Combine
import DexDictateKit

/// App-lifetime owner of the controllers that essential runtime behavior depends on.
///
/// Before this existed, the HUD, Live Preview, history window wiring, vocabulary sync,
/// runtime experiment flags, history persistence and every settings observer were wired
/// from the MenuBarExtra popover's `.onAppear` / `.onChange` / `.onReceive`. SwiftUI does
/// not build that content until the popover is first opened, so after a cold launch the
/// hotkey worked but captions, HUD toasts, persisted runtime settings and history saving
/// silently did not until the user happened to open the menu.
///
/// `bootstrapEssentialServices()` is idempotent and is called from:
/// - `AppDelegate.startEngineAtLaunch()` (normal launch, onboarding already complete)
/// - onboarding completion (via the same `startEngineAtLaunch()` path)
/// - the popover's `.onAppear` (harmless no-op after the first call)
///
/// Optional features keep their own privacy gates: SmartCleanup only probes reachability
/// when enabled, the adaptive benchmark only schedules in `.autoIdleBenchmark` mode, and
/// Live Preview does nothing unless `livePreviewEnabled` is on.
@MainActor
final class AppRuntime {
    static let shared = AppRuntime()

    let profileManager = ProfileManager()
    let hudController = FloatingHUDController()
    let historyController = HistoryWindowController()
    let helpController = HelpWindowController()
    let settingsWindowController = SettingsWindowController()
    let livePreviewController = LivePreviewController()
    let adaptiveBenchmarkController = AdaptiveBenchmarkController()

    private(set) var didBootstrapEssentialServices = false
    private var cancellables = Set<AnyCancellable>()
    private var lastObservedSettings: ObservedSettingsSnapshot?

    private init() {}

    func bootstrapEssentialServices(
        engine: TranscriptionEngine = .shared,
        settings: AppSettings = .shared
    ) {
        guard !didBootstrapEssentialServices else { return }
        didBootstrapEssentialServices = true

        // Runtime flags must be in place before the first dictation, not first popover open.
        ExperimentFlags.applyRuntimeSettings(settings)
        profileManager.synchronizeBundledVocabulary(with: engine.vocabularyManager)

        hudController.setup(
            engine: engine,
            profileManager: profileManager,
            livePreviewController: livePreviewController,
            onDetachHistory: { [weak self] in MainActorAction.run { self?.historyController.show() } },
            onOpenHelp: { [weak self] in MainActorAction.run { self?.helpController.show() } }
        )
        historyController.setup(engine: engine, vocabularyManager: engine.vocabularyManager)
        SmartCleanupCoordinator.shared.start(history: engine.history)
        livePreviewController.start(engine: engine)
        adaptiveBenchmarkController.start(engine: engine)
        hudController.refreshVisibility()

        installObservers(engine: engine, settings: settings)
        Safety.log("AppRuntime — essential services bootstrapped", category: .lifecycle)
    }

    // MARK: - Observers (formerly popover-scoped)

    private func installObservers(engine: TranscriptionEngine, settings: AppSettings) {
        lastObservedSettings = ObservedSettingsSnapshot(settings)

        // `AppSettings` is backed by `@AppStorage` on `UserDefaults.standard`, which has no
        // per-key Combine publisher. Diff a snapshot of the keys we act on instead.
        NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleSettingsChanged(engine: engine, settings: settings)
            }
            .store(in: &cancellables)

        engine.$lastDictationCompletionAt
            .compactMap { $0 }
            .sink { [weak self] _ in self?.adaptiveBenchmarkController.noteDictationFinished() }
            .store(in: &cancellables)

        engine.history.$items
            .dropFirst()
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { items in
                guard AppSettings.shared.persistHistory else { return }
                Task { await HistoryPersistenceManager.saveAsync(items) }
            }
            .store(in: &cancellables)
    }

    private func handleSettingsChanged(engine: TranscriptionEngine, settings: AppSettings) {
        let current = ObservedSettingsSnapshot(settings)
        guard let previous = lastObservedSettings, previous != current else { return }
        lastObservedSettings = current

        if previous.showFloatingHUD != current.showFloatingHUD
            || previous.useExperimentalNanoHUD != current.useExperimentalNanoHUD {
            hudController.refreshVisibility()
        }

        if previous.localizationMode != current.localizationMode {
            profileManager.synchronizeFromSettings()
            profileManager.synchronizeBundledVocabulary(with: engine.vocabularyManager)
            profileManager.refreshDynamicContent()
        }

        let engineIdle = engine.state == .ready || engine.state == .stopped
        if previous.activeWhisperModelID != current.activeWhisperModelID {
            let catalog = WhisperModelCatalog.shared
            catalog.refresh()
            if engineIdle, let activeModel = catalog.activeDescriptor(settings: settings) {
                engine.loadWhisperModel(descriptor: activeModel)
            }
        }

        if previous.runtimeFlagInputs != current.runtimeFlagInputs, engineIdle {
            ExperimentFlags.applyRuntimeSettings(settings)
        }
    }
}

/// The subset of settings whose changes require runtime action outside SwiftUI views.
struct ObservedSettingsSnapshot: Equatable {
    struct RuntimeFlagInputs: Equatable {
        let utteranceEndPreset: String
        let enableTrailingTrimExperiment: Bool
        let enableSilenceTrim: Bool
    }

    let showFloatingHUD: Bool
    let useExperimentalNanoHUD: Bool
    let localizationMode: String
    let activeWhisperModelID: String
    let runtimeFlagInputs: RuntimeFlagInputs

    @MainActor
    init(_ settings: AppSettings) {
        showFloatingHUD = settings.showFloatingHUD
        useExperimentalNanoHUD = settings.useExperimentalNanoHUD
        localizationMode = "\(settings.localizationMode)"
        activeWhisperModelID = settings.activeWhisperModelID
        runtimeFlagInputs = RuntimeFlagInputs(
            utteranceEndPreset: "\(settings.utteranceEndPreset)",
            enableTrailingTrimExperiment: settings.enableTrailingTrimExperiment,
            enableSilenceTrim: settings.enableSilenceTrim
        )
    }
}
