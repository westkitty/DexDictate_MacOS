import Foundation
import Combine

/// Display-only live preview (Packet 14, Phase L1). Subscribes to the existing streaming
/// provider output the engine already exposes (`TranscriptionEngine.liveTranscript` /
/// `.inputLevel`, both already-`@Published` on the shared singleton) — it does NOT start
/// its own streaming session, does NOT touch any audio tap, and never writes toward the
/// output pipeline. Batch Whisper remains the only committed-output path; this controller
/// has no reference to `WhisperService` or the output coordinator at all.
///
/// "Preview channel, commit channel" per the plan of record (Section 13): this class *is*
/// the entire preview channel. It cannot affect the commit channel because it has no call
/// path into it — confirmed by `LivePreviewInvariantTests`.
///
/// Kill switch caveat (documented, not hidden): a true "the active streaming provider threw
/// an error mid-utterance" signal does not exist anywhere outside forbidden
/// `TranscriptionEngine.swift` — `provider.onError` is a single-slot closure the engine
/// already owns for its own internal wiring (setting it here too would silently overwrite
/// the engine's assignment, corrupting its own `liveTranscript` relay). This controller's
/// kill switch instead watches `TranscriptionProviderRegistry.refreshHealthReport()` (an
/// existing, cheap, public, non-forbidden call) for the resolved provider becoming
/// unavailable mid-session — a real, safe, honest proxy, not a hidden gap. See
/// `docs/refactor_baseline/packet_14/NEEDS_ANDREW.md` for the full writeup of what a
/// precise hook would require.
///
/// Lives in `DexDictateKit` rather than `Sources/DexDictate/LivePreview/` (the path this
/// packet's own goal text suggested) so `LivePreviewInvariantTests` can `@testable import`
/// it without adding a new test-target dependency on the `DexDictate` executable target —
/// avoiding any `Package.swift` change for a `@main`-attributed SwiftUI app target, which
/// carries real risk of destabilizing the whole test target's build. `ObservableObject`
/// classes already live in this module (`TranscriptionHistory`, `AppSettings`,
/// `TranscriptionProviderRegistry`) — this needs no SwiftUI import, just Combine.
@MainActor
public final class LivePreviewController: ObservableObject {
    @Published public private(set) var caption: String = ""
    @Published public private(set) var micLevel: Double = 0
    @Published public private(set) var isFinalizing: Bool = false
    @Published public private(set) var isKilledForSession: Bool = false
    @Published public private(set) var killReason: String?
    /// Non-nil while listening whenever Live Preview is enabled but this session's resolved
    /// provider can't produce partial results (no streaming-capable engine installed/
    /// authorized) — distinguishes "listening, no words yet" from "this session will never
    /// show words" instead of silently showing nothing either way. See `handleResolutionChanged`.
    @Published public private(set) var unavailableReason: String?
    /// True exactly while there is something worth showing to the user — from the moment a
    /// listening session begins through finalizing, until the engine returns to idle.
    /// Independent of any window/HUD settings: this is Live Preview's own authority over
    /// whether *some* visible caption surface should be on screen right now, regardless of
    /// whether the menu-bar popover happens to be open or the general "Show Floating HUD"
    /// setting is on. A window coordinator (`FloatingHUDController`) observes this to decide
    /// when to auto-show/hide a caption surface — see `docs/bug_fixes/live_caption_surface_visibility.md`
    /// for why this exists: enabling Live Preview previously had no visible effect unless the
    /// user separately discovered and enabled an unrelated setting.
    @Published public private(set) var shouldShowCaptionSurface: Bool = false

    private weak var engine: TranscriptionEngine?
    private weak var registry: TranscriptionProviderRegistry?
    private let settings: AppSettings

    private var lifecycleCancellables = Set<AnyCancellable>()
    private var sessionCancellables = Set<AnyCancellable>()
    private var healthCheckTimer: Timer?
    private var didStart = false

    public init(settings: AppSettings = .shared) {
        self.settings = settings
    }

    deinit {
        // Without this, an instance deallocated without going through endSession()/
        // killForSession() (e.g. replaced by a new controller elsewhere without the old
        // one's session ever ending) would leave its repeating 2s health-check timer
        // running indefinitely — harmless since `[weak self]` makes the closure a no-op,
        // but a real perpetual-timer leak.
        healthCheckTimer?.invalidate()
    }

    /// Idempotent — safe to call on every popover open, matching this app's existing
    /// `historyController.setup(...)` / `adaptiveBenchmarkController.start(engine:)` pattern.
    public func start(engine: TranscriptionEngine) {
        guard !didStart else { return }
        didStart = true
        self.engine = engine
        self.registry = engine.transcriptionProviderRegistry

        // No `.receive(on:)` here — `TranscriptionEngine` is itself `@MainActor`, so
        // `state` changes are already guaranteed to publish on the main actor. Adding an
        // explicit redispatch only delayed the "Finalizing…" handoff by one run-loop tick
        // for no benefit (bug sweep fix — this delay also made a lifecycle regression
        // test flaky, since the assignment was no longer synchronous with the state change).
        engine.$state
            .sink { [weak self] state in self?.handleStateChanged(state) }
            .store(in: &lifecycleCancellables)

        // Subscribed once for this controller's whole lifetime, not per-session: ordering
        // between this and the `$state` transition to `.listening` isn't guaranteed —
        // `TranscriptionEngine.startListening()` flips `state` to `.listening` (triggering
        // `beginSession()` above) *before* it calls `resolveActiveProvider()` (which publishes
        // here). Subscribing once and re-checking on every publish, rather than reading
        // `registry.lastResolution` synchronously inside `beginSession()`, means this session's
        // real resolution is always picked up once it lands, regardless of which fired first.
        engine.transcriptionProviderRegistry.$lastResolution
            .sink { [weak self] resolution in self?.handleResolutionChanged(resolution) }
            .store(in: &lifecycleCancellables)

        // The engine's own per-session record of what actually started (or failed to
        // start). `lastResolution` only says what the resolver *selected*; a selected
        // provider can still throw from `startTranscription()`, and before this the user
        // saw a silently blank caption area in that case.
        engine.$livePreviewDiagnostics
            .sink { [weak self] _ in self?.handleDiagnosticsChanged() }
            .store(in: &lifecycleCancellables)
    }

    private func handleStateChanged(_ state: EngineState) {
        if state == .listening {
            // "Killed for session" means exactly that: one session. Previously the flag
            // was never cleared, so a single transient provider outage permanently
            // disabled live captions until the app was relaunched.
            resetKillSwitchForNewSession()
        }
        guard settings.livePreviewEnabled, !isKilledForSession else {
            endSession(clearImmediately: true)
            return
        }
        switch state {
        case .listening:
            beginSession()
        case .transcribing:
            // Visible handoff: captions fade to "Finalizing…" until the committed result
            // arrives and replaces it (PopoverResultView / FloatingHUD already do that part).
            isFinalizing = true
            stopThrottledSubscriptions()
        default:
            // Bug sweep fix: once the engine leaves .listening/.transcribing there is
            // nothing left to preview or finalize — always fully reset here. Passing
            // `false` previously left `isFinalizing` stuck `true` forever after the first
            // completed dictation (the (.transcribing, .transcriptionCompleted) -> .ready
            // transition hit this branch), showing a permanent "Finalizing…" badge until
            // the next listening session reset it in `beginSession()`.
            endSession(clearImmediately: true)
        }
    }

    private func handleResolutionChanged(_ resolution: TranscriptionProviderRegistry.Resolution?) {
        guard settings.livePreviewEnabled, !isKilledForSession, engine?.state == .listening else { return }
        updateUnavailableReason(from: resolution)
    }

    private func handleDiagnosticsChanged() {
        guard settings.livePreviewEnabled, !isKilledForSession, engine?.state == .listening else { return }
        updateUnavailableReason(from: registry?.lastResolution)
    }

    private func resetKillSwitchForNewSession() {
        guard isKilledForSession || killReason != nil else { return }
        isKilledForSession = false
        killReason = nil
    }

    private func updateUnavailableReason(from resolution: TranscriptionProviderRegistry.Resolution?) {
        unavailableReason = Self.unavailableReason(
            liveTranscriptionEnabled: settings.liveTranscriptionEnabled,
            resolution: resolution,
            diagnostics: engine?.livePreviewDiagnostics
        )
    }

    /// Pure decision for the "why are there no live words" message.
    ///
    /// - Live Transcription deliberately off: never explain (that is a choice, not a gap).
    /// - Resolver selected no streaming provider: explain the engine limitation.
    /// - Resolver selected one but it failed to start this session: say so, so the user
    ///   is not left staring at a blank caption area that looks identical to "no speech yet".
    nonisolated static func unavailableReason(
        liveTranscriptionEnabled: Bool,
        resolution: TranscriptionProviderRegistry.Resolution?,
        diagnostics: LivePreviewSessionDiagnostics?
    ) -> String? {
        guard liveTranscriptionEnabled, let resolution else { return nil }
        if !resolution.usesLiveStreaming {
            return "Live text is unavailable with the selected transcription engine (\(resolution.selectedProviderDisplayName)). Final transcription will still appear when recording ends."
        }
        if let diagnostics,
           diagnostics.requestedProviderID != nil,
           diagnostics.activeProviderID == nil,
           diagnostics.startFailure != nil {
            return "Live text could not start with \(resolution.selectedProviderDisplayName). Final transcription will still appear when recording ends."
        }
        return nil
    }

    private func beginSession() {
        guard let engine else { return }
        isFinalizing = false
        caption = ""
        micLevel = 0
        shouldShowCaptionSurface = true
        updateUnavailableReason(from: registry?.lastResolution)

        engine.$liveTranscript
            .throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] text in self?.caption = text }
            .store(in: &sessionCancellables)

        // Same reasoning as the `$state` subscription above — no redispatch needed.
        engine.$inputLevel
            .sink { [weak self] level in self?.micLevel = level }
            .store(in: &sessionCancellables)

        startHealthWatch()
    }

    private func endSession(clearImmediately: Bool) {
        stopThrottledSubscriptions()
        healthCheckTimer?.invalidate()
        healthCheckTimer = nil
        // The surface itself always hides once a session ends, independent of whether the
        // text content clears immediately — there is nothing left to show once `endSession`
        // runs, regardless of `clearImmediately`.
        shouldShowCaptionSurface = false
        if clearImmediately {
            caption = ""
            micLevel = 0
            isFinalizing = false
            unavailableReason = nil
        }
    }

    private func stopThrottledSubscriptions() {
        sessionCancellables.removeAll()
    }

    // MARK: - Kill switch (see class doc for the honest caveat)

    private func startHealthWatch() {
        healthCheckTimer?.invalidate()
        healthCheckTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkProviderHealth() }
        }
    }

    private func checkProviderHealth() {
        // Watch the provider the engine actually started for this session, not merely the
        // registry's latest selection (which can differ when the selected one failed to start).
        guard let registry, let activeID = engine?.activeLivePreviewProviderID else { return }
        let report = registry.refreshHealthReport()
        if report[activeID]?.isAvailable == false {
            let name = registry.lastResolution.flatMap {
                $0.selectedProviderID == activeID ? $0.selectedProviderDisplayName : nil
            } ?? activeID.rawValue
            killForSession(reason: "\(name) became unavailable")
        }
    }

    func killForSession(reason: String) {
        guard !isKilledForSession else { return }
        isKilledForSession = true
        killReason = reason
        endSession(clearImmediately: true)
        Safety.log("LivePreview — disabled for this session: \(reason)", category: .transcription)
    }
}
