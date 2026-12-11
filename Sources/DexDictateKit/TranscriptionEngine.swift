import SwiftUI
import AVFoundation
import AudioToolbox
import Combine

/// The central coordinator for the speech-recognition pipeline.
@MainActor
public final class TranscriptionEngine: ObservableObject {
    public enum ActivityPhase: Equatable {
        case idle
        case ready
        case listening
        case captured
        case resampling
        case transcribing
        case retryingAccuracy
    }

    public struct RouteHealthSnapshot: Equatable {
        public let activeInputLabel: String
        public let recoveryCount: Int
        public let lastRecoverySucceeded: Bool?
        public let isUsingSystemDefault: Bool
        public let detail: String
        public let updatedAt: Date

        public init(
            activeInputLabel: String,
            recoveryCount: Int,
            lastRecoverySucceeded: Bool?,
            isUsingSystemDefault: Bool,
            detail: String,
            updatedAt: Date
        ) {
            self.activeInputLabel = activeInputLabel
            self.recoveryCount = recoveryCount
            self.lastRecoverySucceeded = lastRecoverySucceeded
            self.isUsingSystemDefault = isUsingSystemDefault
            self.detail = detail
            self.updatedAt = updatedAt
        }
    }

    public struct PerformanceSnapshot: Equatable {
        public let captureStopMs: Int
        public let resampleMs: Int
        public let transcriptionMs: Int
        public let totalMs: Int
        public let createdAt: Date

        public init(
            captureStopMs: Int,
            resampleMs: Int,
            transcriptionMs: Int,
            totalMs: Int,
            createdAt: Date
        ) {
            self.captureStopMs = captureStopMs
            self.resampleMs = resampleMs
            self.transcriptionMs = transcriptionMs
            self.totalMs = totalMs
            self.createdAt = createdAt
        }
    }

    /// Current lifecycle phase of the engine.
    @Published public var state: EngineState = .stopped

    /// Human-readable status description.
    @Published public var statusText = NSLocalizedString("Idle", comment: "Status: Idle")

    /// Live partial transcription.
    @Published public var liveTranscript = ""

    /// Normalized microphone input level (0.0-1.0).
    @Published public var inputLevel: Double = 0

    /// Transcription history.
    @Published public var history = TranscriptionHistory()
    @Published public var resultFeedback: TranscriptionFeedback = .idle
    @Published public private(set) var activityPhase: ActivityPhase = .idle
    @Published public private(set) var lastUtteranceSnapshot: LastUtteranceSnapshot?
    @Published public private(set) var latestHistoryItem: HistoryItem?
    @Published public private(set) var importedFileResult: ImportedFileTranscriptionResult?
    @Published public private(set) var lastDictationCompletionAt: Date?
    @Published public private(set) var routeHealthSnapshot = RouteHealthSnapshot(
        activeInputLabel: "System Default",
        recoveryCount: 0,
        lastRecoverySucceeded: nil,
        isUsingSystemDefault: true,
        detail: "Waiting for microphone activity.",
        updatedAt: Date()
    )
    @Published public private(set) var performanceSnapshot: PerformanceSnapshot?

    /// Metadata-only local session explanation. It never receives transcript, audio, field,
    /// application, or device-UID content and has no path back into providers or output.
    @Published public private(set) var sessionHealth = DictationSessionHealth.idle
    public let sessionHealthHistory = DictationSessionHealthHistory()

    /// Seconds remaining until auto-stop due to silence; `nil` when inactive.
    @Published public private(set) var silenceCountdown: Double? = nil

    public var canUndoLastHistoryRemoval: Bool { history.canRestoreLastRemovedItem }
    // canUndoLastDictation, recordDictationUndoIfNeeded, and undoLastDictation() live in
    // TranscriptionEngine+DictationUndo.swift.
    public var canRetryLastUtterance: Bool {
        AppSettings.shared.enableAccuracyRetry &&
        lastUtteranceSnapshot?.hasAudio == true &&
        state == .ready
    }

    private let audioService = AudioRecorderService()
    private let whisperService: WhisperService
    /// Transcription provider architecture (Whisper, Apple Speech, and real implementations
    /// of Parakeet/Nemotron/Moonshine). See `TranscriptionProviderRegistry` for the fallback
    /// order Live Transcription uses, and `dispatchCommittedTranscription` for the order
    /// that decides which engine's text actually gets committed/pasted.
    public let transcriptionProviderRegistry: TranscriptionProviderRegistry
    /// Set for the duration of a listening session when a streaming provider (Apple Speech or
    /// Nemotron) is driving the live partial preview in `liveTranscript`. `nil` means the
    /// session is plain Whisper-only, identical to Live Transcription being off.
    private var activeLiveProviderID: TranscriptionProviderID?
    /// The streaming provider *actually* driving this session's live captions (nil when none).
    /// Distinct from the registry's `healthReport` (what is available) and `lastResolution`
    /// (the most recent resolution, which may be a settings "next selection").
    @Published public private(set) var activeLivePreviewProviderID: TranscriptionProviderID?
    /// Metadata-only live caption pipeline diagnostics for the current or most recent session.
    /// Counts and timings only — never dictated text.
    @Published public private(set) var livePreviewDiagnostics = LivePreviewSessionDiagnostics()
    private var livePreviewBufferCounter: LivePreviewBufferCounter?
    private let outputCoordinator: OutputCoordinating
    private let browserMediaController: BrowserMediaControlling
    private var activeBrowserMediaPauseSession: BrowserMediaPauseSession?
    public let vocabularyManager = VocabularyManager()
    private let commandProcessor = CommandProcessor()
    public let customCommandsManager = CustomCommandsManager()
    public let appInsertionOverridesManager = AppInsertionOverridesManager()
    // Not `private`: read/written from the TranscriptionEngine+DictationUndo.swift extension.
    let dictationUndoManager: DictationUndoPerforming = DictationUndoManager()

    /// Published mirror of `dictationUndoManager.availability`, so SwiftUI actually re-renders
    /// when undo is armed, cleared, retained, or invalidated — and so the disabled control can
    /// state *why*. The manager stays authoritative; this is only ever written by
    /// `syncUndoAvailability()` in TranscriptionEngine+DictationUndo.swift (hence
    /// `internal(set)`: read-only to the app target, writable inside the kit).
    @Published public internal(set) var undoAvailability: DictationUndoAvailability = .unavailable(.noDictationYet)

    /// Convenience view of the same published value — deliberately computed, so there is no
    /// second Boolean that could disagree with `undoAvailability`.
    public var canUndoLastDictation: Bool { undoAvailability.canUndo }

    /// When the last undo attempt was serviced. A second ⌃⌥⌘Z press that arrives while the
    /// first is still in flight finds no eligibility and would otherwise report "nothing to
    /// undo" *after* the successful undo, clobbering its confirmation — see
    /// `reportUndoUnavailableForShortcut(now:)`.
    /// Not `private`: written from the TranscriptionEngine+DictationUndo.swift extension.
    var lastUndoAttemptAt: Date?
    
    /// Global input monitor.
    private var inputMonitor: InputMonitor?

    /// Pending stop task (debounce).
    private var stopTask: Task<Void, Error>?

    /// Task managing the silence-timeout countdown.
    private var silenceTimeoutTask: Task<Void, Never>?

    private weak var permissionManager: PermissionManager?
    /// Identity of the most recently *accepted* recording session (minted in
    /// `startListening()`, never on a raw trigger press). Owns Session Health attribution.
    private var currentSessionId = UUID()
    /// Ownership token for the unit of work currently allowed to mutate engine state:
    /// a recording session (equal to `currentSessionId`), an imported file, or a manual retry.
    /// Every asynchronous completion (recorder start, browser media, resampling, Moonshine,
    /// Parakeet, Whisper, imports, retries, live partials) compares its captured token with
    /// this value and is discarded when it no longer matches. Only two things replace it:
    /// accepting a new unit of work (which requires `.ready`, so the previous unit has already
    /// resolved its lifecycle) and `stopSystem()`/failure teardown (which resolve the lifecycle
    /// themselves). A queued trigger press never touches it, so it can never orphan inference.
    private var activeWorkToken = UUID()
    // Not `private`: delivery completions are coordinated by TranscriptionEngine+DictationUndo.swift.
    var pendingDeliveryID: UUID?
    /// The focus snapshot belonging to the in-flight delivery. `pendingFocusSnapshot` is
    /// cleared by `finalizeTranscription`'s `defer`, which runs *before* an asynchronous paste
    /// verification completes — so a delivery verified after the fact had no snapshot left to
    /// arm undo with. This one survives until the next delivery cycle begins.
    var pendingDeliveryFocusSnapshot: FocusedElementSnapshot?
    
    /// Optional callback invoked on the main actor after each dictation event that
    /// warrants visible toast feedback. Wire this in the UI layer to drive `ToastState`.
    /// Matches the `onRouteRecoveryResult` pattern — non-blocking, fire-and-forget.
    public var onToast: ((ToastEvent) -> Void)?

    private var cancellables = Set<AnyCancellable>()
    private var lifecycle = EngineLifecycleStateMachine()
    private var lastCapturedUtterance: (samples: [Float], sampleRate: Double)?
    private var pendingImportedFileName: String?
    private var pendingOutputTargetApplication: OutputTargetApplication?
    /// Snapshot of the focused AX element captured at trigger-down (recording start).
    /// Used to detect focus changes during transcription before committing paste.
    /// Not `private`: also read from the TranscriptionEngine+DictationUndo.swift extension.
    var pendingFocusSnapshot: FocusedElementSnapshot?
    private var pendingDictationDomain: DictationDomain = .general
    private var currentRecordingStartedAt: Date?
    private var recentCommittedOutputs: [String] = []
    private var automaticRetryOriginalText: String?

    /// True when a trigger press arrived while the engine was still busy (`.transcribing`)
    /// finishing the *previous* utterance. The event tap consumes the key/mouse event
    /// regardless of whether we act on it, so without this flag that press is silently
    /// dropped — the classic "first press after switching fields does nothing" symptom.
    /// Consumed automatically once the engine transitions back to `.ready`
    /// (see `applyLifecycle`). Hold-to-Talk cancels it on trigger-up if it hasn't fired yet,
    /// since a hold that was released before recording ever started shouldn't start one now.
    /// Read-only outside this file so regression tests can observe queued trigger intent.
    private(set) var pendingStartRequest = false

    // MARK: - Metrics
    private struct MetricsSession {
        var t_trigger_up: Date?
        var t_audio_stop: Date?
        var t_resample_done: Date?
        var t_whisper_submit: Date?
        var t_whisper_done: Date?
        
        var raw_samples: Int = 0
        var trim_samples: Int = 0
        var resample_samples: Int = 0
    }
    private var currentMetrics = MetricsSession()

    /// SF Symbol name reflecting current state.
    public var statusIcon: String {
        switch state {
        case .listening: return "waveform.circle.fill"
        case .transcribing: return "hourglass"
        case .ready: return "waveform.circle"
        case .error: return "exclamationmark.triangle.fill"
        default: return "circle"
        }
    }
    
    public static let shared = TranscriptionEngine()

    public convenience init(
        outputCoordinator: OutputCoordinating = OutputCoordinator(),
        browserMediaController: BrowserMediaControlling = BrowserMediaPauseService(
            settingsProvider: { AppSettings.shared.pauseBrowserMediaDuringDictation }
        )
    ) {
        self.init(
            outputCoordinator: outputCoordinator,
            browserMediaController: browserMediaController,
            whisperService: nil
        )
    }

    /// Designated initializer. `whisperService` is injectable so regression tests can drive
    /// the real engine with a deterministic inference backend.
    init(
        outputCoordinator: OutputCoordinating,
        browserMediaController: BrowserMediaControlling,
        whisperService: WhisperService?
    ) {
        let resolvedWhisperService = whisperService ?? WhisperService()
        self.whisperService = resolvedWhisperService
        self.outputCoordinator = outputCoordinator
        self.browserMediaController = browserMediaController
        self.transcriptionProviderRegistry = TranscriptionProviderRegistry(whisperService: resolvedWhisperService)
        // AudioRecorderService.inputLevel is @MainActor @Published — safe to bind directly.
        audioService.$inputLevel
            .assign(to: &$inputLevel)
        installRouteRecoveryHandler()
    }

    private func installRouteRecoveryHandler() {
        audioService.onRouteRecoveryResult = { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let report):
                Safety.log(
                    "TranscriptionEngine — route recovery succeeded; finalDecision=\(report.finalDecisionDescription), retries=\(report.retryCount), usedSystemDefault=\(report.usedSystemDefault)",
                    category: .audio
                )
                self.recordRouteRecoverySuccess(report)
                if report.shouldClearStoredPreferredUID {
                    AppSettings.shared.inputDeviceUID = ""
                }
                guard self.state == .listening else {
                    Safety.log("TranscriptionEngine — route recovery completed while state=\(self.state); leaving UI untouched", category: .audio)
                    return
                }
                if report.usedSystemDefault {
                    self.statusText = report.recoveryNotice
                        ?? NSLocalizedString("Listening on System Default input.", comment: "Status: Fallback input")
                } else {
                    self.statusText = NSLocalizedString("Listening...", comment: "Status: Listening")
                }
            case .failure(let failure):
                Safety.log(
                    "TranscriptionEngine — route recovery failed; retries=\(failure.retryCount), error=\(failure.underlyingError)",
                    category: .audio
                )
                self.recordRouteRecoveryFailure(failure)
                if failure.shouldClearStoredPreferredUID {
                    AppSettings.shared.inputDeviceUID = ""
                }
                guard self.state == .listening else {
                    Safety.log("TranscriptionEngine — route recovery failure arrived after listening ended; ignoring ready-state reset", category: .audio)
                    return
                }
                self.tearDownFailedListeningSession(context: "routeRecoveryFailed")
                _ = self.applyLifecycle(.audioCaptureFailed, context: "routeRecoveryFailed")
                self.statusText = failure.recoveryNotice
                    ?? NSLocalizedString("Audio device changed. Ready to record.", comment: "Status: Route change")
            }
        }
    }

    // MARK: - System Lifecycle

    public func startSystem() async {
        // Belt-and-suspenders guard: .onAppear already checks engine.state == .stopped,
        // but this prevents double-initialisation if startSystem() is ever called from
        // another code path while the engine is already running.
        guard applyLifecycle(.startSystemRequested, context: "startSystem") else {
            Safety.log("startSystem() skipped — already running (state=\(state))", category: .lifecycle)
            return
        }
        Safety.log("startSystem() called — setting up input monitor", category: .lifecycle)
        statusText = NSLocalizedString("Requesting Access...", comment: "Status: Requesting permissions")
        // Whisper (local CoreML) is always the engine that produces the committed transcript.
        // When Live Transcription is on and Apple Speech is healthy, it additionally drives the
        // live partial preview — see TranscriptionProviderRegistry. Ask for its permission (if
        // undetermined) up front so the first dictation isn't mid-prompt.
        if AppSettings.shared.liveTranscriptionEnabled {
            transcriptionProviderRegistry.appleSpeechProvider.requestAuthorizationIfNeeded()
        }
        // Load any Nemotron/Parakeet/Moonshine models already downloaded from a prior
        // session — zero network activity. Without this, a fully-downloaded model reported
        // "downloaded but not loaded yet" forever, since load state lives in memory and
        // resets every launch while the files persist on disk. Detached from startSystem()'s
        // own completion — model loading can take a moment and must not delay input-monitor
        // setup (the trigger becoming responsive).
        let registry = transcriptionProviderRegistry
        let settings = AppSettings.shared
        Task {
            await registry.loadAlreadyDownloadedModelsIfNeeded(settings: settings)
        }
        setupInputMonitor()
        Safety.log("startSystem() complete — state=\(state)", category: .lifecycle)
    }

    public func stopSystem() {
        // Invalidate every outstanding unit of work first: recorder start, browser media,
        // resampling, Moonshine/Parakeet/Whisper inference, imports, retries and live
        // partials all compare against this token and become no-ops from here on.
        activeWorkToken = UUID()
        stopTask?.cancel()
        stopTask = nil
        pendingStartRequest = false
        // Native Whisper work cannot be interrupted; cancelling delivers `.cancelled` to the
        // request owners now and lets the native call drain safely in the background.
        whisperService.cancelAllRequests()
        // Pending (not yet dispatched) synthetic paste is withdrawn. A paste that has already
        // been dispatched to the target app cannot be recalled; its late verification result
        // is ignored below by clearing the delivery id, so it cannot rearm undo or feedback.
        outputCoordinator.cancelPendingDeliveries()
        pendingDeliveryID = nil
        pendingDeliveryFocusSnapshot = nil
        lastCapturedUtterance = nil
        silenceTimeoutTask?.cancel()
        silenceTimeoutTask = nil
        silenceCountdown = nil
        resumeActiveBrowserMediaSession()
        inputMonitor?.stop()
        audioService.stopRecording()
        audioService.onRawAudioBuffer = nil
        audioService.onFirstAudioBuffer = nil
        activeStreamingProvider?.stopTranscription()
        transcriptionProviderRegistry.appleSpeechProvider.cancelTranscription()
        setActiveLiveProvider(nil)
        _ = applyLifecycle(.systemStopped, context: "stopSystem")
        statusText = NSLocalizedString("Idle", comment: "Status: Idle")
        liveTranscript = ""
        inputLevel = 0
        resultFeedback = .idle
        activityPhase = .idle
        pendingImportedFileName = nil
        importedFileResult = nil
        pendingOutputTargetApplication = nil
        pendingFocusSnapshot = nil
        pendingDictationDomain = .general
        currentRecordingStartedAt = nil
        automaticRetryOriginalText = nil
        if sessionHealth.stage != .idle {
            sessionHealth.markCancelled(for: currentSessionId)
        }
        whisperService.setInitialPrompt(nil)
        // Stopping the system invalidates the focus/AX context a pending undo depends on.
        disarmUndo(reason: .engineStopped)
    }

    public func rebuildAudioAfterCoreAudioReset() async -> Result<String, Error> {
        Safety.log("TranscriptionEngine — Core Audio reset postflight started, state=\(state)", category: .audio)
        let preferredUID = AppSettings.shared.inputDeviceUID

        if !preferredUID.isEmpty {
            let knownDevices = AudioDeviceManager.inputDevices()
            if !knownDevices.contains(where: { $0.uid == preferredUID }) {
                Safety.log(
                    "TranscriptionEngine — preferred input uid='\(preferredUID)' no longer exists after Core Audio reset; clearing stored selection",
                    category: .audio
                )
                AppSettings.shared.inputDeviceUID = ""
            }
        }

        guard state == .listening else {
            statusText = "Core Audio reset complete. Audio devices reloaded."
            Safety.log("TranscriptionEngine — Core Audio reset postflight complete; no active dictation engine to restart", category: .audio)
            return .success("Core Audio reset complete. Audio devices reloaded.")
        }

        silenceTimeoutTask?.cancel()
        silenceTimeoutTask = nil
        silenceCountdown = nil
        inputLevel = 0
        liveTranscript = ""
        statusText = "Restarting audio input..."

        return await withCheckedContinuation { continuation in
            audioService.rebuildAfterCoreAudioReset(preferredInputUID: AppSettings.shared.inputDeviceUID) { [weak self] result in
                guard let self else {
                    continuation.resume(returning: .success("Core Audio reset complete."))
                    return
                }

                switch result {
                case .success(let report):
                    if let report {
                        self.recordRouteRecoverySuccess(report)
                        if report.shouldClearStoredPreferredUID {
                            AppSettings.shared.inputDeviceUID = ""
                        }
                    }
                    self.statusText = "Core Audio reset complete. Audio input restarted."
                    self.startSilenceCountdownIfNeeded()
                    Safety.log("TranscriptionEngine — Core Audio reset postflight engine restart succeeded", category: .audio)
                    continuation.resume(returning: .success("Core Audio reset complete. Audio input restarted."))
                case .failure(let error):
                    if self.state == .listening {
                        self.tearDownFailedListeningSession(context: "coreAudioResetRestartFailure")
                        _ = self.applyLifecycle(.audioCaptureFailed, context: "coreAudioResetRestartFailure")
                    }
                    self.statusText = "Core Audio reset completed, but DexDictate could not restart audio input."
                    Safety.log("TranscriptionEngine — Core Audio reset postflight engine restart failed: \(error)", category: .audio)
                    continuation.resume(returning: .failure(error))
                }
            }
        }
    }
    
    /// True once the Whisper model has been successfully loaded into memory.
    /// Used by `.onAppear` to skip redundant 74 MB model reloads when the engine
    /// is stopped and restarted (e.g. user clicks "Stop Dictation" then opens the menu again).
    public var isModelLoaded: Bool { whisperService.isModelLoaded }

    public func loadWhisperModel(url: URL) {
        whisperService.loadModel(url: url)
    }

    public func loadWhisperModel(
        descriptor: WhisperModelDescriptor,
        decodeProfile: ExperimentFlags.DecodeProfile? = nil
    ) {
        whisperService.ensureModelLoaded(descriptor: descriptor, decodeProfile: decodeProfile)
    }

    public func loadEmbeddedWhisperModel() {
        whisperService.loadEmbeddedModel()
    }

    public func setPermissionManager(_ manager: PermissionManager) {
        self.permissionManager = manager
    }

    public func retryInputMonitor() {
        inputMonitor?.stop()
        inputMonitor = nil
        setupInputMonitor()
    }

    func handleInputMonitorFailure() {
        guard applyLifecycle(.inputMonitorFailed, context: "input monitor failure") else {
            return
        }

        statusText = "Grant Accessibility Permission"
    }

    // MARK: - Trigger Handling

    /// Toggle mode: one press starts, the next press stops. A press while the previous
    /// utterance is still transcribing is queued intent only (a second press withdraws it);
    /// it never changes the identity of the work that is already running.
    public func toggleListening() {
        switch state {
        case .listening:
            stopListening()
        case .ready:
            resultFeedback = .idle
            startListening()
        case .transcribing:
            pendingStartRequest.toggle()
            Safety.log(
                "toggleListening() — engine busy (state=\(state)); pendingStartRequest=\(pendingStartRequest)",
                category: .lifecycle
            )
        default:
            Safety.log("toggleListening() ignored — state=\(state)", category: .lifecycle)
        }
    }

    /// Hold-to-Talk: press starts (or continues, during the release tail) a session; release
    /// schedules the stop. A press while transcribing is queued intent that release withdraws.
    /// Session identity is assigned only when a recording is actually accepted
    /// (`startListening()`), never on a raw press, so queued presses cannot orphan inference.
    public func handleTrigger(down: Bool) {
        if down {
            let cancelledPendingStop = stopTask != nil
            stopTask?.cancel()
            stopTask = nil
            switch state {
            case .ready:
                resultFeedback = .idle
                startListening()
            case .listening:
                Safety.log(
                    "Trigger re-pressed while listening (pendingStopCancelled=\(cancelledPendingStop)) — continuing session=\(currentSessionId.uuidString)",
                    category: .lifecycle
                )
            case .transcribing:
                Safety.log("handleTrigger(down: true) — engine busy (state=\(state)); queuing start", category: .lifecycle)
                pendingStartRequest = true
            default:
                Safety.log("handleTrigger(down: true) ignored — state=\(state)", category: .lifecycle)
            }
        } else {
            // A hold that ended before the queued start could fire must not start one now.
            pendingStartRequest = false
            guard state == .listening else {
                Safety.log("Trigger released with no active recording — state=\(state)", category: .lifecycle)
                return
            }
            Safety.log("Trigger released — session=\(currentSessionId.uuidString)", category: .lifecycle)
            currentMetrics.t_trigger_up = Date()
            scheduleStop()
        }
    }

    /// True when `token` still owns the engine's current unit of work.
    private func isCurrentWork(_ token: UUID) -> Bool {
        activeWorkToken == token
    }

    /// Shared cleanup for a listening session that ended without producing audio for
    /// transcription (recorder start failure, route-recovery failure, Core Audio reset
    /// failure). Releases the live provider, audio callbacks, timers, focus/target context,
    /// browser media and activity state, and retires the session's work token so any late
    /// asynchronous callback for it is ignored. Callers apply the lifecycle transition and
    /// status text. Undo supersession performed at session start is intentionally preserved.
    private func tearDownFailedListeningSession(context: String) {
        Safety.log("Tearing down failed listening session — context=\(context)", category: .lifecycle)
        activeWorkToken = UUID()
        stopTask?.cancel()
        stopTask = nil
        silenceTimeoutTask?.cancel()
        silenceTimeoutTask = nil
        silenceCountdown = nil
        stopLiveProviderSessionIfNeeded()
        audioService.onRawAudioBuffer = nil
        audioService.onFirstAudioBuffer = nil
        resultFeedback = .idle
        pendingOutputTargetApplication = nil
        pendingFocusSnapshot = nil
        pendingDictationDomain = .general
        currentRecordingStartedAt = nil
        inputLevel = 0
        liveTranscript = ""
        activityPhase = .ready
        resumeActiveBrowserMediaSession()
    }

    /// Resolves a transcription that ended without text because the engine failed or was busy
    /// — deliberately distinct from "no speech detected" (`.transcribed("")`).
    private func handleTranscriptionFailure(_ outcome: WhisperRequestOutcome, context: String) {
        Safety.log(
            "Transcription failed — outcome=\(WhisperService.outcomeSummary(outcome)) context=\(context)",
            category: .transcription
        )
        let message = outcome == .busy
            ? NSLocalizedString("The transcription engine was busy. Please try again.", comment: "Status: transcription busy")
            : NSLocalizedString("Transcription failed. Please try again.", comment: "Status: transcription failed")
        resumeActiveBrowserMediaSession()
        pendingImportedFileName = nil
        pendingOutputTargetApplication = nil
        pendingFocusSnapshot = nil
        automaticRetryOriginalText = nil
        whisperService.setInitialPrompt(nil)
        statusText = message
        liveTranscript = ""
        resultFeedback = .transcriptionFailed(reason: message)
        activityPhase = .ready
        _ = applyLifecycle(.transcriptionCompleted, context: "transcription failed (\(context))")
    }

    private func rejectCapturedAudio(
        _ rejection: TranscriptionInputValidation,
        sampleCount: Int,
        sampleRate: Double
    ) {
        let durationMilliseconds = sampleRate > 0
            ? Int((Double(sampleCount) / sampleRate) * 1_000)
            : 0
        let message: String
        switch rejection {
        case .noAudio:
            message = "No audio captured. Check your microphone and try again."
        case .tooShort:
            message = "Recording was too short. Hold the trigger and speak a little longer."
        case .nonFiniteSamples:
            message = "Audio capture contained invalid samples. Try the dictation again."
        }

        Safety.log(
            "Capture rejected before transcription — reason=\(rejection), samples=\(sampleCount), sampleRate=\(sampleRate), durationMs=\(durationMilliseconds)",
            category: .audio
        )
        sessionHealth.markCapture(
            sampleCount: sampleCount,
            sampleRate: sampleRate,
            rejection: rejection,
            for: currentSessionId
        )
        audioService.onFirstAudioBuffer = nil
        lastCapturedUtterance = nil
        statusText = message
        liveTranscript = message
        resultFeedback = .captureFailed(reason: message)
        activityPhase = .ready
        pendingOutputTargetApplication = nil
        automaticRetryOriginalText = nil
        whisperService.setInitialPrompt(nil)
        recordTerminalSessionHealthIfEnabled()
        resumeActiveBrowserMediaSession()

        switch state {
        case .listening:
            _ = applyLifecycle(.audioCaptureFailed, context: "capture rejected")
        case .transcribing:
            _ = applyLifecycle(.transcriptionCompleted, context: "capture rejected")
        default:
            Safety.log("Capture rejection arrived after lifecycle completed; no transition required", category: .lifecycle)
        }
    }

    // MARK: - Private

    private func setupInputMonitor() {
        // Stop the old monitor (and cancel any pending retry) before replacing it.
        // Without this, the old monitor's 5-second retry fires after we've already
        // created a new tap, producing a duplicate CGEvent tap.
        inputMonitor?.stop()
        inputMonitor = InputMonitor(engine: self)
        inputMonitor?.start()
        // Only advance to .ready if the tap was created successfully.
        // If tapCreate failed, InputMonitor queues a Task { state = .error } — but we
        // must NOT overwrite it with .ready here (that Task runs after this function
        // returns, so the ordering would be: .ready set here → .error set by Task).
        // Instead, check the tap synchronously via isEventTapActive.
        if inputMonitor?.isEventTapActive == true {
            _ = applyLifecycle(.inputMonitorActivated, context: "input monitor active")
            statusText = NSLocalizedString("Ready", comment: "Status: Ready")
            activityPhase = .ready
        }
        // If tap failed, state stays .initializing until the InputMonitor Task sets .error.
    }

    static func shouldClassifyAsCancelledBeforeAudio(
        triggerMode: AppSettings.TriggerMode,
        firstBufferReceived: Bool,
        sampleCount: Int,
        heldDurationMs: Int?
    ) -> Bool {
        guard triggerMode == .holdToTalk, !firstBufferReceived, sampleCount == 0,
              let heldDurationMs else { return false }
        return heldDurationMs < Int(TranscriptionInputValidation.minimumDurationSeconds * 1_000)
    }

    private func cancelBeforeAudioCapture() {
        let message = "Trigger released before audio arrived. Hold a little longer and try again."
        sessionHealth.markCancelled(for: currentSessionId)
        audioService.onFirstAudioBuffer = nil
        lastCapturedUtterance = nil
        statusText = message
        liveTranscript = message
        resultFeedback = .captureFailed(reason: message)
        activityPhase = .ready
        pendingOutputTargetApplication = nil
        automaticRetryOriginalText = nil
        whisperService.setInitialPrompt(nil)
        recordTerminalSessionHealthIfEnabled()
        resumeActiveBrowserMediaSession()
        if state == .listening {
            _ = applyLifecycle(.audioCaptureFailed, context: "cancelled before first audio buffer")
        }
    }

    private func scheduleStop() {
        // Keep a short tail to avoid clipping final phonemes while minimizing perceived latency.
        let baseDelayMs = ExperimentFlags.stopTailDelayMs
        let recordingDurationMs = currentRecordingStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) }
        let stopDelayMs: UInt64
        if AppSettings.shared.adaptiveTailDelayEnabled {
            stopDelayMs = AdaptiveTailDelayHeuristic.resolvedDelayMs(
                baseDelayMs: baseDelayMs,
                recordingDurationMs: recordingDurationMs,
                recentOutputs: recentCommittedOutputs
            )
        } else {
            stopDelayMs = baseDelayMs
        }
        Safety.log("scheduleStop() — scheduling stop after \(stopDelayMs)ms (base=\(baseDelayMs)ms)")
        stopTask?.cancel()
        let sessionId = activeWorkToken

        stopTask = Task {
            try? await Task.sleep(nanoseconds: stopDelayMs * 1_000_000)
            if !Task.isCancelled && isCurrentWork(sessionId) {
                Safety.log("scheduleStop() — \(stopDelayMs)ms elapsed, calling stopListening()")
                stopListening()
            } else {
                if Task.isCancelled {
                    Safety.log("scheduleStop() — Task was cancelled, not calling stopListening()")
                } else {
                    Safety.log("scheduleStop() — sessionId mismatch, not calling stopListening()")
                }
            }
        }
    }

    private func startListening() {
        Safety.log("startListening() called — state=\(state)")
        guard state == .ready else {
            Safety.log("startListening() BLOCKED — state is \(state), must be .ready")
            return
        }
        // The recording is accepted here: this — not the raw trigger press — is where a
        // session gets its identity, for both Hold-to-Talk and Toggle.
        let sessionId = UUID()
        currentSessionId = sessionId
        activeWorkToken = sessionId
        sessionHealth.begin(sessionID: sessionId)
        currentMetrics = MetricsSession()
        Safety.log("Recording accepted — session=\(sessionId.uuidString)", category: .lifecycle)
        beginDeliveryCycle()
        lastCapturedUtterance = nil

        // Request microphone permission if needed (deferred from onboarding)
        permissionManager?.requestMicrophoneIfNeeded()

        // Guard against blocking CoreAudio calls when mic is not yet authorised.
        // applyInputDevice() calls AudioUnitSetProperty() which can block the main
        // thread indefinitely when TCC permission has been revoked (e.g. after
        // `tccutil reset All`), deadlocking the main actor and preventing the
        // trigger-release Task from ever running.
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        Safety.log("startListening() — mic authorizationStatus=\(micStatus.rawValue)")
        guard micStatus == .authorized else {
            Safety.log("startListening() — microphone not authorized (status=\(micStatus.rawValue)) — aborting to avoid deadlock")
            sessionHealth.markPermissionDenied(for: currentSessionId)
            state = .ready
            statusText = micStatus == .denied
                ? NSLocalizedString("Microphone access denied. Enable in System Settings.", comment: "Status: Mic denied")
                : NSLocalizedString("Microphone permission required. Grant access when prompted.", comment: "Status: Mic not determined")
            recordTerminalSessionHealthIfEnabled()
            return
        }

        guard applyLifecycle(.listeningStarted, context: "startListening") else {
            Safety.log("startListening() BLOCKED — lifecycle rejected listening start from \(state)", category: .lifecycle)
            return
        }
        statusText = NSLocalizedString("Listening...", comment: "Status: Listening")
        liveTranscript = ""
        resultFeedback = .idle
        inputLevel = 0
        activityPhase = .listening
        pendingOutputTargetApplication = captureOutputTargetApplication()
        pendingFocusSnapshot = FocusedElementSnapshot.captureFromSystem()
        pendingDictationDomain = DictationDomainBias.resolvedDomain(
            mode: AppSettings.shared.dictationDomainMode,
            bundleIdentifier: pendingOutputTargetApplication?.bundleIdentifier
        )
        currentRecordingStartedAt = Date()
        automaticRetryOriginalText = nil
        let inputDeviceUID = AppSettings.shared.inputDeviceUID
        sessionHealth.markOpeningInput(for: sessionId)
        audioService.onFirstAudioBuffer = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sessionHealth.markFirstBuffer(for: sessionId)
            }
        }
        requestRecorderStart(inputDeviceUID: inputDeviceUID, sessionId: sessionId)

        // Re-request if the user missed or dismissed the one-shot prompt in startSystem() —
        // requestAuthorizationIfNeeded() is a no-op once authorization is anything other than
        // .notDetermined, so this is safe to call on every listen. It can't help *this*
        // session (the OS dialog is asynchronous; the user hasn't answered it yet), but means
        // the very next attempt already sees Apple Speech available instead of silently
        // falling back to Whisper-only forever because a passive launch-time prompt was easy
        // to miss and nothing ever asked again.
        if AppSettings.shared.liveTranscriptionEnabled {
            transcriptionProviderRegistry.appleSpeechProvider.requestAuthorizationIfNeeded()
        }

        let providerResolution = transcriptionProviderRegistry.resolveActiveProvider(
            liveTranscriptionEnabled: AppSettings.shared.liveTranscriptionEnabled
        )
        setActiveLiveProvider(providerResolution.usesLiveStreaming ? providerResolution.selectedProviderID : nil)
        startLiveProviderSessionIfNeeded(sessionId: sessionId)

        if AppSettings.shared.playStartSound {
            SoundPlayer.play(AppSettings.shared.selectedStartSound)
        }

        requestBrowserMediaPause(sessionId: sessionId)
    }

    private func requestRecorderStart(inputDeviceUID: String, sessionId: UUID) {
        Safety.log("Recorder start requested — session=\(sessionId.uuidString)", category: .audio)
        audioService.startRecordingAsync(inputDeviceUID: inputDeviceUID) { [weak self] result in
            guard let self else { return }
            guard self.isCurrentWork(sessionId) else {
                Safety.log("Recorder start completed for a stale session; ignoring result", category: .audio)
                return
            }
            guard self.state == .listening else {
                Safety.log("Recorder start completed after trigger release; stop path owns the session", category: .audio)
                return
            }

            switch result {
            case .failure(let error):
                self.sessionHealth.markInputFailed(for: sessionId)
                Safety.log("ERROR: startListening() — audio engine failed: \(error) — resetting state to .ready")
                let userFacingMessage = self.userFacingAudioStartFailureMessage(for: error)
                let desc = userFacingMessage.lowercased()
                if desc.contains("permission") || desc.contains("unauthorized") {
                    self.statusText = NSLocalizedString("Microphone access lost. Please check system preferences.", comment: "Status: Permission revoked during recording")
                    self.permissionManager?.refreshPermissions()
                } else {
                    self.statusText = userFacingMessage
                }
                self.tearDownFailedListeningSession(context: "audio start failure")
                self.recordTerminalSessionHealthIfEnabled()
                _ = self.applyLifecycle(.audioCaptureFailed, context: "audio start failure")
            case .success(let report):
                self.sessionHealth.markListening(for: sessionId)
                Safety.log(
                    "Audio engine started successfully — finalDecision=\(report.finalDecisionDescription), retries=\(report.retryCount), usedSystemDefault=\(report.usedSystemDefault)",
                    category: .audio
                )
                self.recordAudioStart(report)
                if report.shouldClearStoredPreferredUID {
                    AppSettings.shared.inputDeviceUID = ""
                }
                if report.usedSystemDefault {
                    self.statusText = report.recoveryNotice
                        ?? NSLocalizedString("Listening on System Default input.", comment: "Status: Fallback input")
                }
                Safety.log("Audio engine started successfully — accumulating audio until trigger release", category: .audio)
                self.startSilenceCountdownIfNeeded()
            }
        }
    }

    private func requestBrowserMediaPause(sessionId: UUID) {
        let controller = browserMediaController
        sessionHealth.markMediaPending(for: sessionId)
        Safety.log("Browser media pause requested — session=\(sessionId.uuidString)", category: .audio)
        Task { [weak self] in
            let session = await controller.pauseIfNeeded()
            guard let self else {
                if let session { await controller.resume(session: session) }
                return
            }
            guard self.isCurrentWork(sessionId) else {
                Safety.log("Browser media pause completed for a stale session; resuming media", category: .audio)
                if let session { await controller.resume(session: session) }
                return
            }
            guard self.state == .listening || self.state == .transcribing else {
                Safety.log("Browser media pause completed after dictation ended; resuming media", category: .audio)
                if let session { await controller.resume(session: session) }
                return
            }
            self.activeBrowserMediaPauseSession = session
            let pausedCount = session.map { entry in
                entry.entries.reduce(0) { $0 + $1.pausedCount }
            }
            self.sessionHealth.markMediaResult(
                pausedCount: pausedCount,
                didTimeout: session?.hadAutomationTimeout == true,
                for: sessionId
            )
            Safety.log("Browser media pause completed — session=\(sessionId.uuidString)", category: .audio)
        }
    }

    /// Returns the concrete streaming provider for `activeLiveProviderID`, if it's one that
    /// can actually drive the live preview (Apple Speech or Nemotron — both real, both
    /// `TranscriptionProvider & StreamingAudioReceiving`). `nil` for anything else (e.g. plain
    /// Whisper compatibility, or a provider that turned out unavailable).
    private var activeStreamingProvider: (any TranscriptionProvider & StreamingAudioReceiving)? {
        switch activeLiveProviderID {
        case .appleSpeech: return transcriptionProviderRegistry.appleSpeechProvider
        case .nemotron35ASRStreaming06B: return transcriptionProviderRegistry.nemotronProvider
        default: return nil
        }
    }

    /// Single writer for the actually-active live provider, mirrored to the published
    /// `activeLivePreviewProviderID` so observers never confuse it with the registry's most
    /// recent resolution (`lastResolution`, which may be a settings-screen "next selection").
    private func setActiveLiveProvider(_ id: TranscriptionProviderID?) {
        activeLiveProviderID = id
        if activeLivePreviewProviderID != id {
            activeLivePreviewProviderID = id
        }
    }

    /// Starts a live-preview streaming session on `activeLiveProviderID` if the resolver picked
    /// one for this listening session (Apple Speech or Nemotron). The Whisper batch pipeline
    /// below is unaffected either way: it still produces the committed transcript exactly as
    /// before this provider architecture existed. Partials are display-only and are accepted
    /// only while this exact session is still listening.
    private func startLiveProviderSessionIfNeeded(sessionId: UUID) {
        let counter = LivePreviewBufferCounter()
        livePreviewBufferCounter = counter
        livePreviewDiagnostics = LivePreviewSessionDiagnostics(
            requestedProviderID: activeLiveProviderID,
            liveTranscriptionEnabled: AppSettings.shared.liveTranscriptionEnabled,
            startedAt: Date()
        )
        guard let provider = activeStreamingProvider else {
            if AppSettings.shared.liveTranscriptionEnabled {
                sessionHealth.markPreview(.unavailable, for: sessionId)
                livePreviewDiagnostics.startFailure = transcriptionProviderRegistry.lastResolution?.fallbackExplanation
                    ?? "No streaming provider is available."
                Safety.log(
                    "Live preview — no streaming provider for session=\(sessionId.uuidString): \(livePreviewDiagnostics.startFailure ?? "")",
                    category: .transcription
                )
            }
            return
        }
        let providerName = provider.displayName
        do {
            try provider.startTranscription()
            wireLiveProviderCallbacks(provider, sessionId: sessionId, counter: counter)
            livePreviewDiagnostics.activeProviderID = activeLiveProviderID
            sessionHealth.markPreview(.active, for: sessionId)
            Safety.log("Live preview — \(providerName) session started (session=\(sessionId.uuidString))", category: .transcription)
        } catch {
            setActiveLiveProvider(nil)
            let summary = TranscriptionEngine.metadataSummary(of: error)
            livePreviewDiagnostics.startFailure = "\(providerName) failed to start: \(summary)"
            sessionHealth.markPreview(.failed, for: sessionId)
            Safety.log("Live preview — \(providerName) failed to start: \(summary)", category: .transcription)
        }
    }

    private func wireLiveProviderCallbacks(
        _ provider: any TranscriptionProvider & StreamingAudioReceiving,
        sessionId: UUID,
        counter: LivePreviewBufferCounter
    ) {
        let providerName = provider.displayName
        provider.onPartialResult = { [weak self] text in
            guard let self, self.state == .listening, self.isCurrentWork(sessionId) else { return }
            self.recordLivePartialReceived()
            self.liveTranscript = text
        }
        provider.onFinalResult = nil
        provider.onError = { [weak self] error in
            let summary = TranscriptionEngine.metadataSummary(of: error)
            Safety.log("Live preview — \(providerName) error: \(summary)", category: .transcription)
            guard let self, self.isCurrentWork(sessionId) else { return }
            self.livePreviewDiagnostics.lastErrorSummary = summary
        }
        audioService.onRawAudioBuffer = { [weak provider] buffer in
            counter.increment()
            provider?.appendAudioBuffer(buffer)
        }
    }

    private func recordLivePartialReceived() {
        livePreviewDiagnostics.partialResultCount += 1
        if livePreviewDiagnostics.firstPartialLatencyMs == nil, let startedAt = livePreviewDiagnostics.startedAt {
            livePreviewDiagnostics.firstPartialLatencyMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            Safety.log(
                "Live preview — first partial after \(livePreviewDiagnostics.firstPartialLatencyMs ?? -1)ms (\(livePreviewBufferCounter?.value ?? 0) buffers forwarded)",
                category: .transcription
            )
        }
    }

    /// Error metadata (domain/code/type) only — never a message that could echo dictated text.
    static func metadataSummary(of error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain)#\(nsError.code)"
    }

    /// Tears down the live-preview session, if one is active, before the Whisper batch flow
    /// takes over to produce the committed transcript.
    private func stopLiveProviderSessionIfNeeded() {
        if let counter = livePreviewBufferCounter {
            livePreviewDiagnostics.buffersForwarded = counter.value
            livePreviewDiagnostics.endedAt = Date()
            livePreviewBufferCounter = nil
            Safety.log(
                "Live preview — session summary: requested=\(livePreviewDiagnostics.requestedProviderID?.rawValue ?? "none") active=\(livePreviewDiagnostics.activeProviderID?.rawValue ?? "none") buffers=\(livePreviewDiagnostics.buffersForwarded) partials=\(livePreviewDiagnostics.partialResultCount) firstPartialMs=\(livePreviewDiagnostics.firstPartialLatencyMs.map { "\($0)" } ?? "none") startFailure=\(livePreviewDiagnostics.startFailure ?? "none") lastError=\(livePreviewDiagnostics.lastErrorSummary ?? "none")",
                category: .transcription
            )
        }
        guard let provider = activeStreamingProvider else { return }
        audioService.onRawAudioBuffer = nil
        provider.onPartialResult = nil
        provider.onError = nil
        provider.stopTranscription()
        setActiveLiveProvider(nil)
        sessionHealth.markPreview(.stopped, for: currentSessionId)
    }

    private func resumeActiveBrowserMediaSession() {
        guard let session = activeBrowserMediaPauseSession else { return }
        activeBrowserMediaPauseSession = nil
        let ctrl = browserMediaController
        Task { await ctrl.resume(session: session) }
    }

    private func userFacingAudioStartFailureMessage(for error: Error) -> String {
        if let recoveryFailure = error as? AudioRecorderRecoveryFailure,
           let description = recoveryFailure.errorDescription,
           !description.isEmpty {
            return description
        }

        if case let DictationError.audioEngineSetupFailed(message) = error,
           message.contains("-10868")
                || message.contains("kAudioOutputUnitErr_InvalidDevice")
                || message.contains("coreaudio.avfaudio error -10868")
        {
            return "DexDictate could not open the microphone. If this keeps happening, restart macOS audio and try again."
        }

        return error.localizedDescription
    }

    /// Pure decision extracted for testability (no audio engine / timers involved).
    ///
    /// Hold-to-Talk's entire contract (stated verbatim in Settings: "records only while the
    /// trigger is pressed") is that the user controls start/stop by holding/releasing the
    /// key — a silence-based auto-stop firing while the key is still held silently breaks
    /// that contract mid-dictation (e.g. a natural pause to think or breathe stops the
    /// recording out from under the user, who is still holding the trigger). The Silence
    /// Timeout setting exists as a safety net specifically for Toggle mode, where there's no
    /// "release" gesture to end a forgotten recording — it must not also apply to
    /// Hold-to-Talk, where the trigger key itself is already that safety net.
    static func shouldRunSilenceCountdown(triggerMode: AppSettings.TriggerMode, timeout: Double) -> Bool {
        triggerMode != .holdToTalk && timeout > 0
    }

    private func startSilenceCountdownIfNeeded() {
        let timeout = AppSettings.shared.silenceTimeout
        guard Self.shouldRunSilenceCountdown(triggerMode: AppSettings.shared.triggerMode, timeout: timeout) else { return }
        sessionHealth.markSilenceArmed(for: currentSessionId)
        silenceTimeoutTask?.cancel()
        silenceCountdown = timeout
        let tickInterval: Double = 0.25
        silenceTimeoutTask = Task { @MainActor [weak self] in
            var remaining = timeout
            while remaining > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(tickInterval * 1_000_000_000))
                } catch {
                    break
                }
                guard let self, !Task.isCancelled else { break }
                if self.inputLevel > 0.01 {
                    remaining = timeout
                } else {
                    remaining -= tickInterval
                }
                self.silenceCountdown = max(0, remaining)
            }
            guard let self, !Task.isCancelled, self.state == .listening else { return }
            self.silenceCountdown = nil
            self.sessionHealth.markSilenceAutoStopped(for: self.currentSessionId)
            self.stopListening()
        }
    }

    // NOTE: startWhisperRecognition() has been removed.
    // Audio is accumulated during the recording session and submitted to Whisper
    // as a single batch in stopListening() after the trigger is released.
    // Streaming per-chunk calls caused `instanceBusy` errors and empty output
    // because whisper.cpp is a batch model that requires a complete utterance
    // at its required 16 kHz sample rate.

    private func stopListening() {
        guard state == .listening else {
            Safety.log("stopListening() BLOCKED — state=\(state), expected .listening")
            return
        }
        silenceTimeoutTask?.cancel()
        silenceTimeoutTask = nil
        silenceCountdown = nil
        sessionHealth.markStopped(for: currentSessionId)
        statusText = NSLocalizedString("Preparing audio...", comment: "Status: Preparing audio")
        inputLevel = 0
        stopLiveProviderSessionIfNeeded()

        // 1. Stop the audio engine and atomically collect the full utterance buffer.
        // stopAndCollect() runs on audioQueue.sync — safe from @MainActor because
        // audioQueue never dispatches back to main synchronously.
        automaticRetryOriginalText = nil

        if currentMetrics.t_trigger_up == nil {
            // Toggle mode and silence auto-stop have no release event; the stop is the end.
            currentMetrics.t_trigger_up = Date()
        }
        let (rawSamples, sourceSampleRate) = audioService.stopAndCollect()
        audioService.onFirstAudioBuffer = nil
        currentMetrics.t_audio_stop = Date()
        currentMetrics.raw_samples = rawSamples.count
        let heldDurationMs = currentRecordingStartedAt.flatMap { startedAt in
            currentMetrics.t_trigger_up.map { Int($0.timeIntervalSince(startedAt) * 1_000) }
        }
        currentRecordingStartedAt = nil

        Safety.log("stopListening() — collected \(rawSamples.count) samples @ \(sourceSampleRate) Hz")

        if Self.shouldClassifyAsCancelledBeforeAudio(
            triggerMode: AppSettings.shared.triggerMode,
            firstBufferReceived: sessionHealth.firstBufferReceived,
            sampleCount: rawSamples.count,
            heldDurationMs: heldDurationMs
        ) {
            cancelBeforeAudioCapture()
            return
        }

        let rawAssessment = TranscriptionInputValidation.assessment(
            samples: rawSamples,
            sampleRate: sourceSampleRate,
            wasCapped: rawSamples.count >= TranscriptionInputValidation.maximumCaptureSampleCount
        )
        sessionHealth.markCapture(
            sampleCount: rawSamples.count,
            sampleRate: sourceSampleRate,
            rejection: rawAssessment.rejection,
            for: currentSessionId
        )
        if let rawRejection = rawAssessment.rejection {
            rejectCapturedAudio(rawRejection, sampleCount: rawSamples.count, sampleRate: sourceSampleRate)
            return
        }
        sessionHealth.markQuality(rawAssessment.quality, for: currentSessionId)

        guard applyLifecycle(.transcriptionStarted, context: "stopListening") else {
            Safety.log("stopListening() BLOCKED — lifecycle rejected transcription start from \(state)", category: .lifecycle)
            return
        }
        lastCapturedUtterance = (rawSamples, sourceSampleRate)
        activityPhase = .captured
        sessionHealth.markPreparing(for: currentSessionId)

        if AppSettings.shared.playStopSound {
            SoundPlayer.play(AppSettings.shared.selectedStopSound)
        }

        // Capture session token before leaving the main actor so we can detect stale
        // sessions if the user starts a new recording while the worker is still running.
        let sessionId = activeWorkToken
        // Snapshot ExperimentFlags on the main actor (plain unsynchronized statics).
        let trimSettings = CapturedAudioTrimSettings.current()

        // 2. Move silence trimming and resampling off the main actor — these are
        //    CPU-heavy operations (10–50 ms) that don't need the main thread.
        Task.detached(priority: .userInitiated) { [weak self] in
            let (whisperSamples, trimSamples) = Self.trimAndResample(
                rawSamples,
                sourceSampleRate: sourceSampleRate,
                settings: trimSettings
            )
            let tResampleDone = Date()

            // ── Return to main actor ─────────────────────────────────────────────
            await MainActor.run { [weak self] in
                guard let self else { return }
                // Stale session check: if the user started a new session while the
                // worker was running, discard this work.
                guard self.isCurrentWork(sessionId) else {
                    Safety.log("stopListening() detached worker: stale session, discarding resampled audio", category: .transcription)
                    return
                }

                // Write back timing fields captured in the worker.
                self.currentMetrics.trim_samples = trimSamples
                self.currentMetrics.resample_samples = whisperSamples.count
                self.currentMetrics.t_resample_done = tResampleDone

                self.dispatchCommittedTranscription(samples: whisperSamples, sessionId: sessionId)
            }
        }
    }

    /// Off-main-actor half of `stopListening()`: optional (disabled) leading trim,
    /// calibrated trailing trim, then resampling to Whisper's 16 kHz. Pure function of
    /// its inputs. Returns the resampled samples and the post-trim sample count.
    nonisolated static func trimAndResample(
        _ rawSamples: [Float],
        sourceSampleRate: Double,
        settings: CapturedAudioTrimSettings
    ) -> (whisperSamples: [Float], trimSamples: Int) {
        let capturedRawCount = rawSamples.count
        var samplesToProcess = rawSamples
        if settings.enableSilenceTrim {
            samplesToProcess = AudioResampler.trimSilenceFast(samplesToProcess, sampleRate: sourceSampleRate)
            if samplesToProcess.count != capturedRawCount {
                let pct = Int((1.0 - Double(samplesToProcess.count) / Double(capturedRawCount)) * 100)
                Safety.log("Silence trim: \(capturedRawCount) → \(samplesToProcess.count) samples (\(pct)% removed)")
            }
        }
        if settings.enableTrailingTrim {
            samplesToProcess = AudioResampler.trimTrailingSilenceCalibrated(
                samplesToProcess,
                sampleRate: sourceSampleRate,
                minimumSilenceMs: settings.trailingTrimMinimumSilenceMs,
                padMs: settings.trailingTrimPadMs
            )
        }
        let trimSamples = samplesToProcess.count
        return (AudioResampler.resampleToWhisper(samplesToProcess, fromRate: sourceSampleRate), trimSamples)
    }

    /// Duration under which a recording is eligible for Command Mode's Moonshine
    /// pre-check before falling through to the primary dictation engine.
    private static let commandModeMaxDurationSeconds: Double = 2.5

    /// Decides which engine produces the committed transcript for this utterance and kicks
    /// off transcription. Order: Moonshine (Command Mode, short utterances, recognized
    /// commands only) → Parakeet (if its model is downloaded and healthy) → Whisper (always
    /// available, never requires a download). Until a user explicitly downloads the Parakeet
    /// or Moonshine models, both health checks report unavailable and this is byte-identical
    /// to calling Whisper directly, as before this provider architecture existed.
    ///
    /// `sessionId` guards against a late-arriving result being committed/pasted after the
    /// user has already started a new recording (or the system was stopped) while Moonshine/
    /// Parakeet's async inference was still in flight — mirroring the stale-session check the
    /// resample worker above already does before calling this.
    private func dispatchCommittedTranscription(samples: [Float], sessionId: UUID) {
        let finalAssessment = TranscriptionInputValidation.assessment(samples: samples, sampleRate: 16_000)
        if let rejection = finalAssessment.rejection {
            rejectCapturedAudio(rejection, sampleCount: samples.count, sampleRate: 16_000)
            return
        }
        Safety.log("Submitting \(samples.count) samples @ 16000 Hz for transcription")
        currentMetrics.t_whisper_submit = Date()
        activityPhase = .transcribing
        sessionHealth.markTranscribing(for: sessionId)
        liveTranscript = NSLocalizedString("Processing...", comment: "Status: Processing audio")
        let durationSeconds = Double(samples.count) / 16000.0
        let registry = transcriptionProviderRegistry

        guard AppSettings.shared.commandModeEnabled,
              durationSeconds < Self.commandModeMaxDurationSeconds,
              registry.moonshineProvider.healthCheck().isAvailable else {
            runPrimaryEngine(samples: samples, sessionId: sessionId)
            return
        }

        sessionHealth.markCommandState(.checking, for: sessionId)
        Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await registry.moonshineProvider.transcribeBatch(samples: samples)
                guard self.isCurrentWork(sessionId) else {
                    Safety.log("Command Mode — stale session, discarding Moonshine result", category: .transcription)
                    return
                }
                if self.isRecognizedCommand(text) {
                    self.sessionHealth.markCommandState(.recognized, for: sessionId)
                    Safety.log("Command Mode — Moonshine recognized a command; skipping the primary engine", category: .transcription)
                    self.currentMetrics.t_whisper_done = Date()
                    self.handleTranscriptionResult(text)
                    return
                }
                self.sessionHealth.markCommandState(.fellThrough, for: sessionId)
                Safety.log("Command Mode — Moonshine result wasn't a recognized command; continuing to primary engine", category: .transcription)
            } catch {
                guard self.isCurrentWork(sessionId) else {
                    Safety.log("Command Mode — stale session, discarding Moonshine failure", category: .transcription)
                    return
                }
                self.sessionHealth.markCommandState(.failed, for: sessionId)
                Safety.log("Command Mode — Moonshine failed (\(error.localizedDescription)); continuing to primary engine", category: .transcription)
            }
            self.runPrimaryEngine(samples: samples, sessionId: sessionId)
        }
    }

    /// True if `CommandProcessor` would treat `text` as a command (built-in like "scratch
    /// that"/"new line"/"all caps", or a custom "Dex [keyword]" hot word) rather than as
    /// plain dictation content. Side-effect-free — `CommandProcessor.process` is pure text
    /// analysis; the real command action (e.g. removing the last history item) still runs
    /// exactly once, later, inside `prepareTranscriptionResult` via `handleTranscriptionResult`.
    private func isRecognizedCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let (processedText, command) = commandProcessor.process(trimmed, customCommands: customCommandsManager.commands)
        return command != .none || processedText != trimmed
    }

    /// Primary dictation engine: Parakeet when its model is downloaded and healthy, otherwise
    /// Whisper — unless `AppSettings.preferredPrimaryEngineID` pins a specific choice (set by
    /// picking an entry in the unified model list). `sessionId` — see `dispatchCommittedTranscription`.
    private func runPrimaryEngine(samples: [Float], sessionId: UUID) {
        guard isCurrentWork(sessionId) else {
            Safety.log("runPrimaryEngine: stale session, discarding", category: .transcription)
            return
        }
        let registry = transcriptionProviderRegistry
        let pin = TranscriptionProviderID(rawValue: AppSettings.shared.preferredPrimaryEngineID)

        // Pinned explicitly to Whisper: skip Parakeet entirely, even if it's healthy.
        if pin == .whisperKit {
            runWhisperTranscription(samples: samples, sessionId: sessionId)
            return
        }

        // Auto (no pin) or pinned to Parakeet: use Parakeet if healthy, else Whisper.
        guard registry.parakeetProvider.healthCheck().isAvailable, pin == nil || pin == .parakeetTDT06Bv3 else {
            if pin == .parakeetTDT06Bv3 {
                Safety.log("Primary engine pinned to Parakeet but it's unavailable; falling back to Whisper", category: .transcription)
            }
            runWhisperTranscription(samples: samples, sessionId: sessionId)
            return
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await registry.parakeetProvider.transcribeBatch(samples: samples)
                guard self.isCurrentWork(sessionId) else {
                    Safety.log("Parakeet: stale session, discarding result", category: .transcription)
                    return
                }
                self.currentMetrics.t_whisper_done = Date()
                self.handleTranscriptionResult(text)
            } catch {
                Safety.log("Parakeet failed (\(error.localizedDescription)); falling back to Whisper", category: .transcription)
                guard self.isCurrentWork(sessionId) else {
                    Safety.log("Parakeet fallback: stale session, discarding", category: .transcription)
                    return
                }
                self.runWhisperTranscription(samples: samples, sessionId: sessionId)
            }
        }
    }

    /// DexDictate's original engine — always available, never requires a model download.
    ///
    /// `sessionId` closes a pre-existing gap (not introduced this session, but now inconsistent
    /// with the guard the Parakeet/Moonshine paths above have): `stopSystem()` doesn't cancel an
    /// in-flight Whisper transcription, so without this check a transcription that completes
    /// after the user force-stopped mid-utterance (or started a new recording before the old one
    /// resolved) would still commit/paste — the same class of bug fixed for Parakeet/Moonshine.
    private func runWhisperTranscription(samples: [Float], sessionId: UUID) {
        let domainBias = DictationDomainBias.initialPrompt(for: pendingDictationDomain)
        // Opt-in: prime Whisper with the text the user is currently editing (proper nouns,
        // sentence continuation), combined with the domain-bias vocabulary.
        let focusedContext = AppSettings.shared.enableContextInjection
            ? FocusedTextReader().readTail(maxChars: 200)
            : nil
        whisperService.setInitialPrompt(
            DictationContextPrompt.combine(domainBias: domainBias, focusedContext: focusedContext)
        )

        // Request-scoped completion: captured immutably with this work token, delivered
        // exactly once, and never redirected by a later request or a warm-up.
        let requestID = whisperService.submit(audioFrames: samples) { [weak self] outcome in
            self?.handleDictationWhisperOutcome(outcome, workToken: sessionId)
        }

        if requestID == nil {
            Safety.log("stopListening() — Whisper refused transcription; resetting to ready state")
            statusText = NSLocalizedString("Ready", comment: "Status: Ready to dictate")
            liveTranscript = ""
            resultFeedback = .idle
            activityPhase = .ready
            resumeActiveBrowserMediaSession()
            _ = applyLifecycle(.transcriptionCompleted, context: "whisper unavailable")
        }
    }

    private func handleDictationWhisperOutcome(_ outcome: WhisperRequestOutcome, workToken: UUID) {
        guard isCurrentWork(workToken) else {
            Safety.log("Whisper: stale session, discarding \(WhisperService.outcomeSummary(outcome))", category: .transcription)
            return
        }
        switch outcome {
        case .transcribed(let text):
            currentMetrics.t_whisper_done = Date()
            handleTranscriptionResult(text)
        case .cancelled:
            Safety.log("Whisper: request cancelled; the canceller owns the lifecycle", category: .transcription)
        case .busy, .failed, .modelUnavailable:
            handleTranscriptionFailure(outcome, context: "dictation")
        }
    }

    /// Called by WhisperService when the single-batch transcription completes.
    /// Transcribes an audio file from disk, routing the result through the normal
    /// post-processing and output pipeline (commands, vocab, history, paste).
    public func transcribeAudioFile(url: URL) {
        guard state == .ready else {
            Safety.log("transcribeAudioFile() skipped — state is \(state), must be .ready")
            return
        }
        guard applyLifecycle(.transcriptionStarted, context: "transcribeAudioFile") else { return }
        beginDeliveryCycle()
        pendingImportedFileName = url.lastPathComponent
        importedFileResult = nil
        pendingDictationDomain = .general
        automaticRetryOriginalText = nil
        whisperService.setInitialPrompt(DictationDomainBias.initialPrompt(for: .general))
        statusText = NSLocalizedString("Processing file...", comment: "Status: Processing audio file")
        activityPhase = .transcribing

        let workToken = UUID()
        activeWorkToken = workToken

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let (samples, sampleRate) = try AudioFileImporter.loadSamples(from: url)
                let whisperSamples = AudioResampler.resampleToWhisper(samples, fromRate: sampleRate)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    guard self.isCurrentWork(workToken) else {
                        Safety.log("transcribeAudioFile() — stale import discarded after decode", category: .transcription)
                        return
                    }
                    self.lastCapturedUtterance = (samples, sampleRate)
                    self.submitImportedFileTranscription(whisperSamples, workToken: workToken)
                }
            } catch {
                let errorMessage = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self, self.isCurrentWork(workToken) else { return }
                    _ = self.applyLifecycle(.transcriptionCompleted, context: "audio file import error")
                    self.statusText = errorMessage
                    self.resultFeedback = .idle
                    self.activityPhase = .ready
                    self.pendingImportedFileName = nil
                }
            }
        }
    }

    private func submitImportedFileTranscription(_ whisperSamples: [Float], workToken: UUID) {
        let requestID = whisperService.submitImportedFile(audioFrames: whisperSamples) { [weak self] outcome in
            guard let self else { return }
            guard self.isCurrentWork(workToken) else {
                Safety.log("transcribeAudioFile() — stale import result discarded", category: .transcription)
                return
            }
            switch outcome {
            case .transcribed(let text):
                self.handleTranscriptionResult(text)
            case .cancelled:
                Safety.log("transcribeAudioFile() — request cancelled", category: .transcription)
            case .busy, .failed, .modelUnavailable:
                self.handleTranscriptionFailure(outcome, context: "imported file")
            }
        }
        if requestID == nil {
            Safety.log("transcribeAudioFile() — Whisper refused transcription; resetting to ready state")
            _ = applyLifecycle(.transcriptionCompleted, context: "whisper unavailable (file)")
            statusText = NSLocalizedString("Ready", comment: "Status: Ready to dictate")
            resultFeedback = .idle
            activityPhase = .ready
            pendingImportedFileName = nil
        }
    }

    private func handleTranscriptionResult(_ text: String) {
        let importedFileName = pendingImportedFileName
        pendingImportedFileName = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        Safety.log("handleTranscriptionResult — \(trimmed.isEmpty ? "empty" : "\(trimmed.count) chars")")
        if trimmed.isEmpty {
            if Self.shouldRecordDictationSessionHealth(importedFileName: importedFileName) {
                sessionHealth.markNoSpeech(for: currentSessionId)
            }
            resumeActiveBrowserMediaSession()
            _ = applyLifecycle(.transcriptionCompleted, context: "empty whisper result")
            statusText = NSLocalizedString("Ready", comment: "Status: Ready to dictate")
            resultFeedback = .noSpeechDetected
            activityPhase = .ready
            lastDictationCompletionAt = Date()
            pendingOutputTargetApplication = nil
            automaticRetryOriginalText = nil
            whisperService.setInitialPrompt(nil)
            if Self.shouldRecordDictationSessionHealth(importedFileName: importedFileName) {
                recordTerminalSessionHealthIfEnabled()
            }
        } else {
            if importedFileName == nil,
               automaticRetryOriginalText == nil,
               shouldAutomaticallyRetrySuspiciousResult(trimmed) {
                automaticRetryOriginalText = trimmed
                if startAutomaticAccuracyRetry(for: trimmed) {
                    return
                }
                automaticRetryOriginalText = nil
            }

            if let importedFileName {
                finalizeImportedFileTranscription(trimmed, fileName: importedFileName)
            } else {
                finalizeTranscription(trimmed, isAccuracyRetry: false, sourceHistoryItemID: nil)
            }
        }
    }

    /// Resolves the effective text insertion mode by checking per-app overrides first,
    /// then the global `useAccessibilityInsertion` setting.
    private func resolvedInsertionMode(for targetApplication: OutputTargetApplication?) -> InsertionModeOverride {
        let settings = AppSettings.shared
        let bundleID = targetApplication?.bundleIdentifier
            ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if let bundleID,
           let perAppMode = appInsertionOverridesManager.effectiveMode(for: bundleID) {
            return perAppMode
        }
        return settings.useAccessibilityInsertion ? .accessibilityAPI : .clipboardPaste
    }

    private func finalizeTranscription(
        _ text: String,
        isAccuracyRetry: Bool,
        sourceHistoryItemID: UUID?
    ) {
        // Any path through this method completes the transcription cycle.
        // Without this, early returns (e.g. command-only utterances) can leave state
        // stuck at .transcribing and block the next trigger press.
        defer {
            resumeActiveBrowserMediaSession()
            pendingOutputTargetApplication = nil
            pendingFocusSnapshot = nil
            automaticRetryOriginalText = nil
            whisperService.setInitialPrompt(nil)
            _ = applyLifecycle(.transcriptionCompleted, context: "finalizeTranscription")
            emitMetricsCSV()
            activityPhase = .ready
            lastDictationCompletionAt = Date()
            sessionHealth.markCompleted(for: currentSessionId)
            recordTerminalSessionHealthIfEnabled()
        }

        sessionHealth.markFinalizing(for: currentSessionId)
        guard let preparedResult = prepareTranscriptionResult(from: text) else { return }

        let finalText = preparedResult.finalText
        let addedItem = history.add(
            finalText,
            sourceHistoryItemID: sourceHistoryItemID,
            isAccuracyRetry: isAccuracyRetry
        )
        if isAccuracyRetry {
            statusText = NSLocalizedString("Saved retried result", comment: "")
        } else {
            let doneFormat = NSLocalizedString("Done: %@", comment: "Status: Transcription complete")
            statusText = String(format: doneFormat, finalText)
        }
        liveTranscript = ""
        latestHistoryItem = addedItem
        recordCommittedOutput(finalText)
        if let captured = lastCapturedUtterance {
            lastUtteranceSnapshot = LastUtteranceSnapshot(
                rawSamples: captured.samples,
                sourceSampleRate: captured.sampleRate,
                originalTranscript: finalText,
                sourceHistoryItemID: addedItem?.id
            )
        }
        
        // Focus identity check: if the focused element changed meaningfully during
        // transcription, copy to clipboard instead of pasting into the wrong field.
        if AppSettings.shared.autoPaste, let triggerSnapshot = pendingFocusSnapshot {
            let currentSnapshot = FocusedElementSnapshot.captureFromSystem()
            if !FocusedElementIdentityMatcher.isSameContext(
                triggerSnapshot, currentSnapshot,
                targetBundleID: pendingOutputTargetApplication?.bundleIdentifier
            ) {
                Safety.log(
                    "TranscriptionEngine — paste aborted: focused element changed during transcription. Copying to clipboard.",
                    category: .output
                )
                let reason = "Focus changed during transcription."
                let delivery: OutputDelivery = ClipboardManager.copy(finalText)
                    ? .blocked(reason: reason + " Text was copied to the clipboard.")
                    : .failed(reason: reason + " Copying to the clipboard also failed.")
                applyDeliveryDecision(
                    OutputDeliveryDecision(delivery: delivery),
                    modified: preparedResult.wasModified
                )
                return
            }
        }

        let deliveryID = UUID()
        pendingDeliveryID = deliveryID
        pendingDeliveryFocusSnapshot = pendingFocusSnapshot
        let deliveryDecision = outputCoordinator.deliver(
            text: finalText,
            autoPaste: AppSettings.shared.autoPaste,
            protectSensitiveContexts: AppSettings.shared.copyOnlyInSensitiveFields,
            insertionMode: resolvedInsertionMode(for: pendingOutputTargetApplication),
            targetApplication: pendingOutputTargetApplication,
            completion: { [weak self] completedDecision in
                self?.applyDeliveryCompletion(
                    completedDecision,
                    deliveryID: deliveryID,
                    modified: preparedResult.wasModified
                )
            }
        )
        applyDeliveryDecision(
            deliveryDecision,
            modified: preparedResult.wasModified,
            awaitingVerification: true
        )
    }

    private func finalizeImportedFileTranscription(_ text: String, fileName: String) {
        defer {
            pendingOutputTargetApplication = nil
            automaticRetryOriginalText = nil
            whisperService.setInitialPrompt(nil)
            _ = applyLifecycle(.transcriptionCompleted, context: "finalizeImportedFileTranscription")
            emitMetricsCSV()
            activityPhase = .ready
            lastDictationCompletionAt = Date()
        }

        guard let preparedResult = prepareTranscriptionResult(from: text) else { return }

        let addedItem = history.add(preparedResult.finalText)
        statusText = String(format: NSLocalizedString("Imported %@", comment: "Status: Imported file name"), fileName)
        liveTranscript = ""
        latestHistoryItem = addedItem
        recordCommittedOutput(preparedResult.finalText)
        if let captured = lastCapturedUtterance {
            lastUtteranceSnapshot = LastUtteranceSnapshot(
                rawSamples: captured.samples,
                sourceSampleRate: captured.sampleRate,
                originalTranscript: preparedResult.finalText,
                sourceHistoryItemID: addedItem?.id
            )
        }
        importedFileResult = ImportedFileTranscriptionResult(
            fileName: fileName,
            transcript: preparedResult.finalText,
            createdAt: addedItem?.createdAt ?? Date(),
            wasModified: preparedResult.wasModified
        )
        resultFeedback = .savedToHistory(modified: preparedResult.wasModified)
    }

    private func captureOutputTargetApplication() -> OutputTargetApplication? {
        let ownBundleIdentifier = Bundle.main.bundleIdentifier ?? "com.westkitty.dexdictate.macos"
        if let app = NSWorkspace.shared.frontmostApplication,
           let bundleIdentifier = app.bundleIdentifier,
           bundleIdentifier != ownBundleIdentifier {
            return OutputTargetApplication(
                bundleIdentifier: bundleIdentifier,
                processIdentifier: app.processIdentifier
            )
        }

        return ApplicationContextTracker.shared.recentOutputTargetApplication()
    }

    private struct PreparedTranscriptionResult {
        let finalText: String
        let wasModified: Bool
    }

    private func prepareTranscriptionResult(from text: String) -> PreparedTranscriptionResult? {
        let (processedText, command) = commandProcessor.process(
            text,
            customCommands: customCommandsManager.commands
        )

        if command == .deleteLastSentence {
            let input = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if input == "scratch that" {
                if history.removeMostRecent() != nil {
                    statusText = NSLocalizedString("Scratch that", comment: "")
                    resultFeedback = .deletedPreviousHistory
                    onToast?(.commandExecuted(name: "Scratch That"))
                } else {
                    statusText = NSLocalizedString("Nothing to remove", comment: "")
                    resultFeedback = .nothingToDelete
                }
                return nil
            }

            statusText = NSLocalizedString("Scratched", comment: "")
            resultFeedback = .discardedCurrentUtterance
            onToast?(.commandExecuted(name: "Scratch That"))
            return nil
        }

        // Detect "Dex [keyword]" custom command execution.
        // CommandProcessor returns .none for custom commands — infer from the raw text.
        if command == .none, !customCommandsManager.commands.isEmpty {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let keyword = extractCustomCommandKeyword(from: trimmed) {
                onToast?(.customCommandExecuted(keyword: keyword))
            }
        }

        var finalText = processedText
        if finalText.isEmpty {
            statusText = NSLocalizedString("Ready", comment: "Status: Ready to dictate")
            liveTranscript = ""
            resultFeedback = .noSpeechDetected
            return nil
        }

        let preProcessingText = finalText
        finalText = vocabularyManager.applyEffective(
            to: finalText,
            additionalItems: DictationDomainBias.vocabularyItems(for: pendingDictationDomain)
        )
        if AppSettings.shared.profanityFilter {
            finalText = ProfanityFilter.filter(
                finalText,
                additions: AppSettings.shared.customProfanityWords,
                removals: AppSettings.shared.customProfanityRemovals
            )
        }

        return PreparedTranscriptionResult(
            finalText: finalText,
            wasModified: finalText != preProcessingText
        )
    }

    public func dismissImportedFileResult() {
        importedFileResult = nil
    }

    public func undoLastHistoryRemoval() {
        guard history.restoreMostRecentRemoval() else {
            statusText = NSLocalizedString("Nothing to restore", comment: "")
            resultFeedback = .nothingToDelete
            return
        }

        statusText = NSLocalizedString("Restored previous entry", comment: "")
        resultFeedback = .restoredPreviousHistory
    }

    public func retryLastUtteranceInAccuracyMode() {
        guard canRetryLastUtterance,
              let snapshot = lastUtteranceSnapshot,
              let descriptor = WhisperModelCatalog.shared.activeDescriptor() else {
            return
        }

        // Bracket this path with the same lifecycle transition every other transcription
        // path uses. Without this, `state` stayed `.ready` for the whole manual retry —
        // bypassing the pendingStartRequest queue entirely, so a trigger press during a
        // retry started a brand-new recording concurrently, and both attempts raced for
        // the single whisperService.ontranscriptionComplete callback slot.
        guard applyLifecycle(.transcriptionStarted, context: "retryLastUtteranceInAccuracyMode") else {
            return
        }
        beginDeliveryCycle()
        let workToken = UUID()
        activeWorkToken = workToken

        activityPhase = .retryingAccuracy
        sessionHealth.markRetryingAccuracy(for: currentSessionId)
        sessionHealth.markAccuracyRetry(.running, for: currentSessionId)
        statusText = NSLocalizedString("Retrying last utterance...", comment: "Status: retrying last utterance")
        liveTranscript = NSLocalizedString("Retrying in accuracy mode...", comment: "Retry progress")
        resultFeedback = .idle
        automaticRetryOriginalText = nil

        whisperService.ensureModelLoaded(descriptor: descriptor)
        whisperService.setInitialPrompt(DictationDomainBias.initialPrompt(for: .general))
        let whisperSamples = AudioResampler.resampleToWhisper(snapshot.rawSamples, fromRate: snapshot.sourceSampleRate)

        let sourceHistoryItemID = snapshot.sourceHistoryItemID
        activityPhase = .transcribing
        let requestID = whisperService.submit(audioFrames: whisperSamples, decodeProfile: .accuracy) { [weak self] outcome in
            self?.handleManualRetryOutcome(outcome, workToken: workToken, sourceHistoryItemID: sourceHistoryItemID)
        }
        if requestID == nil {
            sessionHealth.markAccuracyRetry(.failed, for: currentSessionId)
            statusText = NSLocalizedString("Retry unavailable", comment: "")
            liveTranscript = ""
            activityPhase = .ready
            _ = applyLifecycle(.transcriptionCompleted, context: "retryLastUtteranceInAccuracyMode failed to start")
        }
    }

    private func handleManualRetryOutcome(
        _ outcome: WhisperRequestOutcome,
        workToken: UUID,
        sourceHistoryItemID: UUID?
    ) {
        guard isCurrentWork(workToken) else {
            Safety.log("Manual accuracy retry — stale result discarded", category: .transcription)
            return
        }
        switch outcome {
        case .transcribed(let text):
            handleAccuracyRetryResult(text: text, sourceHistoryItemID: sourceHistoryItemID)
        case .cancelled:
            Safety.log("Manual accuracy retry — request cancelled", category: .transcription)
        case .busy, .failed, .modelUnavailable:
            sessionHealth.markAccuracyRetry(.failed, for: currentSessionId)
            handleTranscriptionFailure(outcome, context: "manual accuracy retry")
        }
    }

    private func handleAccuracyRetryResult(text: String, sourceHistoryItemID: UUID?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            sessionHealth.markAccuracyRetry(.originalPreserved, for: currentSessionId)
            statusText = NSLocalizedString("Retry returned no speech", comment: "")
            liveTranscript = ""
            resultFeedback = .noSpeechDetected
            activityPhase = .ready
            _ = applyLifecycle(.transcriptionCompleted, context: "handleAccuracyRetryResult empty result")
            return
        }

        sessionHealth.markAccuracyRetry(.succeeded, for: currentSessionId)
        finalizeTranscription(
            trimmed,
            isAccuracyRetry: true,
            sourceHistoryItemID: sourceHistoryItemID
        )
    }

    private func shouldAutomaticallyRetrySuspiciousResult(_ text: String) -> Bool {
        guard AppSettings.shared.enableAccuracyRetry,
              AppSettings.shared.autoRetrySuspiciousResults,
              let snapshot = lastCapturedUtterance else {
            return false
        }

        let audioDurationSeconds = Double(snapshot.samples.count) / snapshot.sampleRate
        guard let reason = SuspiciousTranscriptionHeuristic.reason(
            for: text,
            audioDurationSeconds: audioDurationSeconds
        ) else {
            return false
        }

        Safety.log("Automatic accuracy retry armed — reason=\(reason), duration=\(String(format: "%.2f", audioDurationSeconds))s", category: .transcription)
        return true
    }

    private func startAutomaticAccuracyRetry(for originalText: String) -> Bool {
        guard let snapshot = lastCapturedUtterance,
              let descriptor = WhisperModelCatalog.shared.activeDescriptor() else {
            return false
        }

        activityPhase = .retryingAccuracy
        sessionHealth.markRetryingAccuracy(for: currentSessionId)
        sessionHealth.markAccuracyRetry(.running, for: currentSessionId)
        statusText = NSLocalizedString("Retrying suspicious result...", comment: "Status: automatic retry")
        liveTranscript = NSLocalizedString("Running a focused retry...", comment: "Automatic retry progress")
        resultFeedback = .idle

        whisperService.ensureModelLoaded(descriptor: descriptor)
        whisperService.setInitialPrompt(DictationDomainBias.initialPrompt(for: pendingDictationDomain))
        let whisperSamples = AudioResampler.resampleToWhisper(snapshot.samples, fromRate: snapshot.sampleRate)
        currentMetrics.t_whisper_submit = Date()

        let workToken = activeWorkToken
        activityPhase = .transcribing
        let requestID = whisperService.submit(audioFrames: whisperSamples, decodeProfile: .accuracy) { [weak self] outcome in
            self?.handleAutomaticRetryOutcome(outcome, workToken: workToken, originalText: originalText)
        }
        let started = requestID != nil
        if !started {
            sessionHealth.markAccuracyRetry(.originalPreserved, for: currentSessionId)
        }
        return started
    }

    private func handleAutomaticRetryOutcome(_ outcome: WhisperRequestOutcome, workToken: UUID, originalText: String) {
        guard isCurrentWork(workToken) else {
            Safety.log("Automatic accuracy retry — stale result discarded", category: .transcription)
            return
        }
        switch outcome {
        case .transcribed(let text):
            currentMetrics.t_whisper_done = Date()
            handleAutomaticAccuracyRetryResult(text: text, originalText: originalText)
        case .cancelled:
            Safety.log("Automatic accuracy retry — request cancelled", category: .transcription)
        case .busy, .failed, .modelUnavailable:
            // The original transcription is still valid output; a failed retry must not
            // discard it or be mistaken for silence.
            Safety.log(
                "Automatic accuracy retry failed (\(WhisperService.outcomeSummary(outcome))); keeping original transcription",
                category: .transcription
            )
            currentMetrics.t_whisper_done = Date()
            sessionHealth.markAccuracyRetry(.originalPreserved, for: currentSessionId)
            finalizeTranscription(originalText, isAccuracyRetry: false, sourceHistoryItemID: nil)
        }
    }

    private func handleAutomaticAccuracyRetryResult(text: String, originalText: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            sessionHealth.markAccuracyRetry(.originalPreserved, for: currentSessionId)
            Safety.log("Automatic accuracy retry returned empty output; keeping original transcription", category: .transcription)
            finalizeTranscription(originalText, isAccuracyRetry: false, sourceHistoryItemID: nil)
            return
        }

        sessionHealth.markAccuracyRetry(.succeeded, for: currentSessionId)
        finalizeTranscription(trimmed, isAccuracyRetry: true, sourceHistoryItemID: nil)
    }

    /// Cached regex for `extractCustomCommandKeyword(from:)`. Compiled once at class load time.
    private static let customCommandRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"(?i)^dex\s+(.+)$"#)

    /// Returns the keyword portion of a "Dex [keyword]" utterance if it matches a
    /// registered custom command, otherwise `nil`. Used to emit `.customCommandExecuted`
    /// toast events without changing `CommandProcessor`'s return type.
    private func extractCustomCommandKeyword(from text: String) -> String? {
        guard let regex = TranscriptionEngine.customCommandRegex,
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        let keyword = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard customCommandsManager.commands.contains(where: { $0.keyword.lowercased() == keyword }) else {
            return nil
        }
        return keyword
    }

    private func recordCommittedOutput(_ text: String) {
        recentCommittedOutputs.append(text)
        if recentCommittedOutputs.count > 8 {
            recentCommittedOutputs.removeFirst(recentCommittedOutputs.count - 8)
        }
    }

    /// A one-way metadata bridge from the existing output owner to Session Health. It maps
    /// delivery disposition only; it never reads or retains the delivered text or target.
    static func shouldRecordDictationSessionHealth(importedFileName: String?) -> Bool {
        importedFileName == nil
    }

    static func sessionDeliveryState(
        for delivery: OutputDelivery,
        awaitingVerification: Bool
    ) -> DictationSessionHealth.DeliveryState {
        if awaitingVerification, delivery == .requestedButUnverified {
            return .pendingVerification
        }
        switch delivery {
        case .savedOnly: return .savedOnly
        case .pastedToActiveApp: return .insertedVerified
        case .copiedOnly: return .copiedOnly
        case .blocked: return .blocked
        case .failed: return .failed
        case .requestedButUnverified: return .requestedUnverified
        }
    }

    func recordSessionDelivery(_ delivery: OutputDelivery, awaitingVerification: Bool) {
        let state = Self.sessionDeliveryState(for: delivery, awaitingVerification: awaitingVerification)
        sessionHealth.markDelivery(state, for: currentSessionId)
    }

    func recordTerminalSessionHealthIfEnabled() {
        guard AppSettings.shared.persistSessionHealth,
              sessionHealth.isReadyForPersistence else { return }
        sessionHealthHistory.record(sessionHealth)
    }

    private func recordAudioStart(_ report: AudioRecorderStartReport) {
        routeHealthSnapshot = RouteHealthSnapshot(
            activeInputLabel: labelForActiveInput(from: report),
            recoveryCount: routeHealthSnapshot.recoveryCount,
            lastRecoverySucceeded: routeHealthSnapshot.lastRecoverySucceeded,
            isUsingSystemDefault: report.usedSystemDefault,
            detail: report.recoveryNotice ?? "Input route is stable.",
            updatedAt: Date()
        )
    }

    private func recordRouteRecoverySuccess(_ report: AudioRecorderStartReport) {
        routeHealthSnapshot = RouteHealthSnapshot(
            activeInputLabel: labelForActiveInput(from: report),
            recoveryCount: routeHealthSnapshot.recoveryCount + 1,
            lastRecoverySucceeded: true,
            isUsingSystemDefault: report.usedSystemDefault,
            detail: report.recoveryNotice ?? "Recovered on the preferred input.",
            updatedAt: Date()
        )
        guard state == .listening else { return }
        sessionHealth.markRouteRecovered(usedFallback: report.usedSystemDefault, for: currentSessionId)
    }

    private func recordRouteRecoveryFailure(_ failure: AudioRecorderRecoveryFailure) {
        routeHealthSnapshot = RouteHealthSnapshot(
            activeInputLabel: "Unavailable",
            recoveryCount: routeHealthSnapshot.recoveryCount + 1,
            lastRecoverySucceeded: false,
            isUsingSystemDefault: false,
            detail: failure.recoveryNotice ?? failure.localizedDescription,
            updatedAt: Date()
        )
        guard state == .listening else { return }
        sessionHealth.markRouteFailed(for: currentSessionId)
    }

    private func labelForActiveInput(from report: AudioRecorderStartReport) -> String {
        if report.usedSystemDefault {
            return "System Default"
        }

        let knownDevices = AudioDeviceManager.inputDevices()
        return knownDevices.first(where: { $0.uid == report.activeInputUID })?.name
            ?? knownDevices.first(where: { $0.uid == report.requestedPreferredUID })?.name
            ?? (report.activeInputUID.isEmpty ? "Preferred Input" : report.activeInputUID)
    }

    private func emitMetricsCSV() {
        guard let t_up = currentMetrics.t_trigger_up,
              let t_aud = currentMetrics.t_audio_stop,
              let t_res = currentMetrics.t_resample_done,
              let t_sub = currentMetrics.t_whisper_submit,
              let t_done = currentMetrics.t_whisper_done else { return }
        let ms = { (d1: Date, d2: Date) -> Int in Int(d2.timeIntervalSince(d1) * 1000) }
        let captureStopMs = ms(t_up, t_aud)
        let resampleMs = ms(t_aud, t_res)
        let transcriptionMs = ms(t_sub, t_done)
        let totalMs = ms(t_up, t_done)
        let csv = "\(Date().timeIntervalSince1970),\(currentMetrics.raw_samples),\(currentMetrics.trim_samples),\(currentMetrics.resample_samples),\(captureStopMs),\(resampleMs),\(transcriptionMs),\(totalMs)"
        Safety.log("METRIC_CSV: \(csv)")
        performanceSnapshot = PerformanceSnapshot(
            captureStopMs: captureStopMs,
            resampleMs: resampleMs,
            transcriptionMs: transcriptionMs,
            totalMs: totalMs,
            createdAt: Date()
        )
    }

    // MARK: - Test seams (internal; used only by regression tests)

    /// Puts a stopped engine into `.ready` without installing a global event tap, which needs
    /// Accessibility permission that CI runners do not have.
    func enterReadyStateForTesting() {
        if state == .stopped {
            _ = applyLifecycle(.startSystemRequested, context: "test seam")
        }
        _ = applyLifecycle(.inputMonitorActivated, context: "test seam")
        activityPhase = .ready
    }

    /// Accepts a recording session and hands already-16 kHz `samples` to the committed
    /// transcription dispatch exactly as `stopListening()` does after resampling — without
    /// microphone hardware. Returns the accepted session id, or nil when not `.ready`.
    @discardableResult
    func beginCommittedTranscriptionForTesting(samples: [Float]) -> UUID? {
        guard state == .ready else { return nil }
        let sessionId = UUID()
        currentSessionId = sessionId
        activeWorkToken = sessionId
        sessionHealth.begin(sessionID: sessionId)
        currentMetrics = MetricsSession()
        beginDeliveryCycle()
        guard applyLifecycle(.listeningStarted, context: "test seam"),
              applyLifecycle(.transcriptionStarted, context: "test seam") else { return nil }
        lastCapturedUtterance = (samples, 16_000)
        activityPhase = .captured
        dispatchCommittedTranscription(samples: samples, sessionId: sessionId)
        return sessionId
    }

    @discardableResult
    private func applyLifecycle(_ event: EngineLifecycleEvent, context: String) -> Bool {
        guard let transition = lifecycle.apply(event) else {
            Safety.log("Lifecycle rejected event \(event.rawValue) from state \(state.rawValue) (\(context))", category: .lifecycle)
            return false
        }

        state = transition.to
        Safety.log("Lifecycle transition \(transition.from.rawValue) --\(event.rawValue)--> \(transition.to.rawValue) (\(context))", category: .lifecycle)

        if transition.to == .ready, pendingStartRequest {
            pendingStartRequest = false
            Safety.log("applyLifecycle — replaying trigger press that arrived while engine was busy (\(context))", category: .lifecycle)
            startListening()
        }

        return true
    }
}

/// Metadata-only description of one live-caption session. It intentionally has no field that
/// could hold dictated text, provider hypotheses, application names, or device identifiers.
public struct LivePreviewSessionDiagnostics: Equatable {
    /// Provider the resolver selected for this session (nil = no streaming provider selected).
    public var requestedProviderID: TranscriptionProviderID?
    /// Provider that actually started (nil when selection failed to start).
    public var activeProviderID: TranscriptionProviderID?
    public var liveTranscriptionEnabled: Bool
    public var startFailure: String?
    public var lastErrorSummary: String?
    public var buffersForwarded: Int
    public var partialResultCount: Int
    public var firstPartialLatencyMs: Int?
    public var startedAt: Date?
    public var endedAt: Date?

    public init(
        requestedProviderID: TranscriptionProviderID? = nil,
        liveTranscriptionEnabled: Bool = false,
        startedAt: Date? = nil
    ) {
        self.requestedProviderID = requestedProviderID
        self.activeProviderID = nil
        self.liveTranscriptionEnabled = liveTranscriptionEnabled
        self.startFailure = nil
        self.lastErrorSummary = nil
        self.buffersForwarded = 0
        self.partialResultCount = 0
        self.firstPartialLatencyMs = nil
        self.startedAt = startedAt
        self.endedAt = nil
    }
}

/// Lock-protected counter incremented from the real-time audio thread.
final class LivePreviewBufferCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Main-actor snapshot of the trim flags a detached stop worker needs. `ExperimentFlags`
/// properties are plain `static var`s written from the main actor with no synchronization,
/// so reading them from the detached task would race a settings change mid-transcription.
struct CapturedAudioTrimSettings: Sendable {
    let enableSilenceTrim: Bool
    let enableTrailingTrim: Bool
    let trailingTrimMinimumSilenceMs: Int
    let trailingTrimPadMs: Int

    @MainActor
    static func current() -> CapturedAudioTrimSettings {
        CapturedAudioTrimSettings(
            enableSilenceTrim: ExperimentFlags.enableSilenceTrim,
            enableTrailingTrim: ExperimentFlags.enableTrailingTrim,
            trailingTrimMinimumSilenceMs: ExperimentFlags.trailingTrimMinimumSilenceMs,
            trailingTrimPadMs: ExperimentFlags.trailingTrimPadMs
        )
    }
}
