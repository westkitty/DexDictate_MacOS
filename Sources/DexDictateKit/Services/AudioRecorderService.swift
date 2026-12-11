import AppKit
import AVFoundation
import CoreAudio
import DexDictateObjCSupport
import os.lock

// MARK: - Core Audio default-device callback (file-scope C-style function)

/// Fires on an arbitrary Core Audio thread whenever the system default input device changes.
/// MUST return immediately — no heavyweight work allowed here.
private let defaultInputDeviceListenerProc: AudioObjectPropertyListenerProc = { _, _, _, context in
    guard let context else { return noErr }
    let service = Unmanaged<AudioRecorderService>.fromOpaque(context).takeUnretainedValue()
    Safety.log("CoreAudio: kAudioHardwarePropertyDefaultInputDevice changed — scheduling recovery", category: .audio)
    service.audioQueue.async { [weak service] in
        service?.handleEngineConfigurationChange()
    }
    return noErr
}

/// Service responsible for managing the audio engine and microphone input.
///
/// Threading model (community-established; Apple does not formally document this):
///   - ALL AVAudioEngine operations run on `audioQueue`, a dedicated serial DispatchQueue.
///     This includes: inputNode access, outputFormat queries, installTap, prepare, and start.
///     There is no documented main-thread requirement for any of these. The only callback
///     that is guaranteed off-main is the tap block itself (fires on the AVAudioEngine
///     internal audio thread).
///   - `audioQueue` is serial — operations are never concurrent, which is the key safety
///     property. Route-change recovery must also go through this queue.
///   - `bufferQueue` protects `_accumulatedSamples` between the tap callback thread and
///     the main thread (collectRecording).
///   - UI-visible state (@Published) is always updated on the main actor via `MainActorDispatch`.
public final class AudioRecorderService: ObservableObject {
    // nonisolated(unsafe): engine is accessed exclusively on audioQueue.
    // The compiler can't verify this statically, so we assert it manually.
    nonisolated(unsafe) private let engine = AVAudioEngine()

    @MainActor @Published public var inputLevel: Double = 0

    /// All engine lifecycle operations run on this serial queue.
    /// `fileprivate` (not `private`) so the file-scope Core Audio callback can dispatch onto it.
    fileprivate let audioQueue = DispatchQueue(label: "com.dexdictate.audioEngine", qos: .userInitiated)

    /// Called on the main actor when AVAudioEngine stops itself due to a hardware
    /// configuration change and recovery ultimately fails.
    @MainActor public var onEngineInterrupted: (() -> Void)?

    /// Called on the main actor when a hardware-route recovery attempt succeeds or fails.
    @MainActor public var onRouteRecoveryResult: ((Result<AudioRecorderStartReport, AudioRecorderRecoveryFailure>) -> Void)?

    /// Optional passthrough of the raw tap buffer for opt-in features that need live audio
    /// alongside Whisper's own accumulation — currently only the Apple Speech live-preview
    /// provider. `nil` by default (zero cost, zero behavior change). Invoked synchronously on
    /// AVAudioEngine's real-time audio thread, same as the rest of `processAudioBuffer`.
    /// Written from the main actor (`TranscriptionEngine`) while the tap can be firing
    /// concurrently on the audio thread — unlike this file's other cross-thread state, there
    /// is no single-writer/single-reader invariant here (the closure itself is reassigned,
    /// not just read), so it's guarded by `os_unfair_lock` the same way `PreTriggerAudioBuffer`
    /// guards its state. The getter releases the lock before invoking the closure, so
    /// consumers still must not block, allocate unboundedly, or throw, but a slow consumer
    /// can no longer hold this lock.
    nonisolated(unsafe) private var _onRawAudioBuffer: ((AVAudioPCMBuffer) -> Void)?
    nonisolated(unsafe) private var onRawAudioBufferLock = os_unfair_lock()
    public var onRawAudioBuffer: ((AVAudioPCMBuffer) -> Void)? {
        get {
            os_unfair_lock_lock(&onRawAudioBufferLock)
            defer { os_unfair_lock_unlock(&onRawAudioBufferLock) }
            return _onRawAudioBuffer
        }
        set {
            os_unfair_lock_lock(&onRawAudioBufferLock)
            defer { os_unfair_lock_unlock(&onRawAudioBufferLock) }
            _onRawAudioBuffer = newValue
        }
    }
    private let firstAudioBufferCallback = OSAllocatedUnfairLock<((Int, Double) -> Void)?>(initialState: nil)
    public var onFirstAudioBuffer: ((Int, Double) -> Void)? {
        get { firstAudioBufferCallback.withLock { $0 } }
        set { firstAudioBufferCallback.withLock { $0 = newValue } }
    }
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var configChangeObserver: NSObjectProtocol?

    /// Tracks whether the Core Audio default-input-device listener is currently registered.
    /// Guarded by the Swift runtime (set once in init, read/cleared in deinit).
    /// Exposed internally so tests can verify single-registration invariant.
    #if DEBUG
    internal private(set) var isDefaultDeviceListenerRegistered = false
    #else
    private var isDefaultDeviceListenerRegistered = false
    #endif

    // Accessed only on audioQueue.
    nonisolated(unsafe) private var isCaptureSessionActive = false
    nonisolated(unsafe) private var activePreferredInputUID = ""
    nonisolated(unsafe) private var activeInputUID = ""
    /// True while `handleEngineConfigurationChange()` is executing on audioQueue.
    /// Prevents a second concurrent route-change event from re-entering recovery
    /// while the first is still in progress (the two events that always fire together —
    /// the HAL listener and AVAudioEngineConfigurationChange — would otherwise both
    /// attempt to install a tap, causing an NSException from AVAudioEngine).
    nonisolated(unsafe) private var isHandlingConfigChange = false
    /// True between a successful `installTap` call and the matching `removeTap`.
    /// Guards against calling `installTap` while a tap is already installed, which
    /// throws an uncatchable NSException.
    nonisolated(unsafe) private var isTapInstalled = false
    /// True while a start or route-recovery attempt is executing inside
    /// `startRecordingInternal`. Prevents a second start/recovery from overlapping
    /// (and re-entering tap installation) before the first has finished. The serial
    /// `audioQueue` already serializes top-level calls; this flag additionally rejects
    /// genuine reentrancy (a recovery synchronously triggered mid-start).
    nonisolated(unsafe) private var isStartInProgress = false
    nonisolated(unsafe) private var captureWasActiveBeforeSleep = false
    nonisolated(unsafe) private var preferredInputUIDBeforeSleep = ""
    nonisolated(unsafe) private var preferredInputCooldownUntil: [String: Date] = [:]

    private let preferredInputRetryDelays: [TimeInterval] = [0, 0.2, 0.5, 1.0]
    private let preferredInputFailureCooldown: TimeInterval = 60

    public init() {
        setupSleepWakeNotifications()
        setupEngineConfigChangeObserver()
        setupDefaultDeviceListener()
    }

    deinit {
        if let obs = sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        if let obs = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        if let obs = configChangeObserver { NotificationCenter.default.removeObserver(obs) }
        teardownDefaultDeviceListener()
    }

    private func setupSleepWakeNotifications() {
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.audioQueue.async { [weak self] in
                guard let self else { return }
                self.captureWasActiveBeforeSleep = self.isCaptureSessionActive
                self.preferredInputUIDBeforeSleep = self.activePreferredInputUID
                Safety.log(
                    "AudioRecorderService — macOS will sleep; tearing down engine, wasActive=\(self.captureWasActiveBeforeSleep), preferredUID='\(self.preferredInputUIDBeforeSleep)'",
                    category: .audio
                )
                self.teardownEngineUnsafe()
                self.isCaptureSessionActive = false
                self.activePreferredInputUID = ""
                self.activeInputUID = ""
                MainActorDispatch.async { [weak self] in
                    self?.inputLevel = 0
                }
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.audioQueue.async { [weak self] in
                guard let self else { return }
                let shouldRebuild = self.captureWasActiveBeforeSleep
                let preferredUID = self.preferredInputUIDBeforeSleep
                self.captureWasActiveBeforeSleep = false
                self.preferredInputUIDBeforeSleep = ""

                guard shouldRebuild else {
                    Safety.log("AudioRecorderService — macOS woke; no active capture session to rebuild", category: .audio)
                    return
                }

                Safety.log("AudioRecorderService — macOS woke; rebuilding capture engine for preferredUID='\(preferredUID)'", category: .audio)
                self.rebuildAfterExternalAudioReset(preferredUID: preferredUID, reason: .routeRecovery)
            }
        }
    }

    /// Observes AVAudioEngineConfigurationChange, which fires when the hardware route
    /// changes (headphones plugged/unplugged, USB mic added/removed, etc.).
    /// AVAudioEngine stops itself and removes all taps automatically when this fires.
    /// We still call teardownEngineUnsafe() for belt-and-suspenders cleanup, then try a
    /// bounded recovery on audioQueue before notifying the UI layer.
    private func setupEngineConfigChangeObserver() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Safety.log("AVAudioEngineConfigurationChange — hardware route changed, scheduling recovery", category: .audio)
            self.audioQueue.async { [weak self] in
                guard let self else { return }
                self.handleEngineConfigurationChange()
            }
        }
    }

    /// Registers a Core Audio listener for `kAudioHardwarePropertyDefaultInputDevice`.
    ///
    /// This supplements `AVAudioEngineConfigurationChange` by catching system-level input
    /// device switches that AVAudioEngine may not surface immediately (e.g. when the engine
    /// is idle). Safe to call multiple times — the listener is only registered once.
    private func setupDefaultDeviceListener() {
        guard !isDefaultDeviceListenerRegistered else {
            Safety.log("setupDefaultDeviceListener() — already registered, skipping", category: .audio)
            return
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        // Pass `self` as an unretained raw pointer — the listener is removed in deinit
        // before `self` can be released, so this pointer remains valid for the listener's
        // entire lifetime.
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            defaultInputDeviceListenerProc,
            context
        )

        if status == noErr {
            isDefaultDeviceListenerRegistered = true
            Safety.log("setupDefaultDeviceListener() — registered kAudioHardwarePropertyDefaultInputDevice listener", category: .audio)
        } else {
            Safety.log("setupDefaultDeviceListener() — AudioObjectAddPropertyListener failed (status=\(status)); relying on AVAudioEngineConfigurationChange only", category: .audio)
        }
    }

    // AudioObjectRemovePropertyListener is synchronous on macOS: it blocks until any
    // in-flight invocation of the proc returns before returning. This makes the
    // unretained `self` pointer safe for the listener's full lifetime — no callback
    // can fire after this call returns.
    private func teardownDefaultDeviceListener() {
        guard isDefaultDeviceListenerRegistered else { return }
        isDefaultDeviceListenerRegistered = false

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioObjectRemovePropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            defaultInputDeviceListenerProc,
            context
        )

        if status != noErr {
            Safety.log("teardownDefaultDeviceListener() — AudioObjectRemovePropertyListener returned status=\(status)", category: .audio)
        }
    }

    // MARK: - Recording

    /// Starts the full audio pipeline asynchronously on `audioQueue`.
    ///
    /// All AVAudioEngine operations (inputNode, outputFormat, installTap, prepare, start)
    /// run serially on audioQueue, keeping the main actor free throughout.
    /// `completion` is called back on the main actor.
    public func startRecordingAsync(
        inputDeviceUID: String,
        completion: @escaping @MainActor (Result<AudioRecorderStartReport, Error>) -> Void
    ) {
        Safety.log("startRecordingAsync() — dispatching audio setup to audioQueue", category: .audio)
        audioQueue.async { [weak self] in
            guard let self else { return }
            do {
                let report = try self.startRecordingInternal(
                    inputDeviceUID: inputDeviceUID,
                    reason: .initialStart,
                    preserveBufferedAudio: false
                )
                MainActorDispatch.async {
                    completion(.success(report))
                }
            } catch {
                Safety.log("startRecordingInternal() FAILED: \(error)", category: .audio)
                MainActorDispatch.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private func startRecordingInternal(
        inputDeviceUID: String,
        reason: AudioRecorderStartReason,
        preserveBufferedAudio: Bool
    ) throws -> AudioRecorderStartReport {
        Safety.log(
            "startRecordingInternal() — reason=\(reason.rawValue), micAuthorizationStatus=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue), preferredUID='\(inputDeviceUID)', engine.isRunning=\(engine.isRunning), preserveBufferedAudio=\(preserveBufferedAudio)",
            category: .audio
        )

        // Reject overlapping start/recovery attempts. On the serial audioQueue this only
        // fires for genuine reentrancy, but it guarantees the planner can never re-enter
        // tap installation while another attempt is mid-flight.
        guard beginStartAttempt() else {
            Safety.log(
                "startRecordingInternal() — rejected reentrant start/recovery (one already in progress); reason=\(reason.rawValue)",
                category: .audio
            )
            throw DictationError.audioEngineSetupFailed("A microphone start attempt is already in progress.")
        }
        defer { endStartAttempt() }

        let effectiveInputDeviceUID: String
        let cooldownRecoveryNotice: String?
        if let cooldownNotice = preferredCooldownNotice(for: inputDeviceUID) {
            effectiveInputDeviceUID = ""
            cooldownRecoveryNotice = cooldownNotice
            Safety.log(
                "startRecordingInternal() — preferredUID='\(inputDeviceUID)' is cooling down; using System Default Input",
                category: .audio
            )
        } else {
            effectiveInputDeviceUID = inputDeviceUID
            cooldownRecoveryNotice = nil
        }

        if !inputDeviceUID.isEmpty {
            let preferredName = AudioDeviceManager.inputDevices().first(where: { $0.uid == inputDeviceUID })?.name ?? "(unresolved)"
            Safety.log(
                "startRecordingInternal() — preferred microphone open attempt: uid='\(inputDeviceUID)', name='\(preferredName)'",
                category: .audio
            )
        }

        let planner = AudioRecorderRecoveryPlanner(
            retryDelays: preferredInputRetryDelays,
            sleep: { Thread.sleep(forTimeInterval: $0) },
            log: { Safety.log($0, category: .audio) },
            resolvePreferredInput: { AudioDeviceManager.resolveInputDevice(forUID: $0) },
            startAttempt: { [weak self] selection, startReason, attemptIndex in
                guard let self else {
                    throw DictationError.audioEngineSetupFailed("Audio recorder service was released before startup completed.")
                }
                return try self.performStartAttempt(
                    selection: selection,
                    reason: startReason,
                    attemptIndex: attemptIndex,
                    preserveBufferedAudio: preserveBufferedAudio
                )
            },
            markPreferredDeviceStalled: { [weak self] uid in
                self?.markPreferredDeviceOnCooldown(uid)
            }
        )

        let plannedReport = try planner.execute(preferredUID: effectiveInputDeviceUID, reason: reason)
        let report = adjustedReportForCooldown(
            plannedReport,
            requestedPreferredUID: inputDeviceUID,
            recoveryNotice: cooldownRecoveryNotice
        )
        isCaptureSessionActive = true
        activePreferredInputUID = report.usedSystemDefault ? "" : inputDeviceUID
        activeInputUID = report.activeInputUID

        Safety.log(
            "startRecordingInternal() — reason=\(reason.rawValue), finalDecision=\(report.finalDecisionDescription), preferredUID='\(report.requestedPreferredUID)', activeInputUID='\(report.activeInputUID)', activeDeviceID=\(String(describing: report.activeInputDeviceID)), preferredDeviceID=\(String(describing: report.preferredInputDeviceID)), retries=\(report.retryCount), usedSystemDefault=\(report.usedSystemDefault)",
            category: .audio
        )
        if let recoveryNotice = report.recoveryNotice {
            Safety.log("startRecordingInternal() — recoveryNotice=\(recoveryNotice)", category: .audio)
        }
        return report
    }

    /// Stops the engine and returns all accumulated samples atomically.
    /// Blocks the calling thread until the audioQueue drains — safe to call from @MainActor
    /// because audioQueue never calls back to main synchronously (no deadlock risk).
    public func stopAndCollect() -> (samples: [Float], sampleRate: Double) {
        audioQueue.sync { [weak self] in
            guard let self else { return ([], 44100) }
            teardownEngineUnsafe()
            isCaptureSessionActive = false
            activePreferredInputUID = ""
            activeInputUID = ""
            MainActorDispatch.async { [weak self] in
                self?.inputLevel = 0
            }
            return self.bufferQueue.sync {
                let samples = self._accumulatedSamples
                self._accumulatedSamples = []
                return (samples, self.capturedSampleRate)
            }
        }
    }

    /// Stops the engine without collecting samples (e.g. on system stop/sleep).
    public func stopRecording() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.teardownEngineUnsafe()
            self.isCaptureSessionActive = false
            self.activePreferredInputUID = ""
            self.activeInputUID = ""
            MainActorDispatch.async { [weak self] in
                self?.inputLevel = 0
            }
        }
    }

    public func rebuildAfterCoreAudioReset(
        preferredInputUID: String,
        completion: @escaping @MainActor (Result<AudioRecorderStartReport?, Error>) -> Void
    ) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            Safety.log(
                "AudioRecorderService — Core Audio reset postflight requested, isCaptureSessionActive=\(self.isCaptureSessionActive), preferredUID='\(preferredInputUID)'",
                category: .audio
            )
            self.teardownEngineUnsafe()
            MainActorDispatch.async { [weak self] in
                self?.inputLevel = 0
            }

            guard self.isCaptureSessionActive else {
                self.activePreferredInputUID = ""
                self.activeInputUID = ""
                Safety.log("AudioRecorderService — Core Audio reset postflight: no active capture engine to restart", category: .audio)
                MainActorDispatch.async {
                    completion(.success(nil))
                }
                return
            }

            do {
                let report = try self.startRecordingInternal(
                    inputDeviceUID: preferredInputUID,
                    reason: .routeRecovery,
                    preserveBufferedAudio: false
                )
                Safety.log(
                    "AudioRecorderService — Core Audio reset postflight restart succeeded; finalDecision=\(report.finalDecisionDescription)",
                    category: .audio
                )
                MainActorDispatch.async {
                    completion(.success(report))
                }
            } catch {
                Safety.log("AudioRecorderService — Core Audio reset postflight restart failed: \(error)", category: .audio)
                self.isCaptureSessionActive = false
                self.activePreferredInputUID = ""
                self.activeInputUID = ""
                MainActorDispatch.async {
                    completion(.failure(error))
                }
            }
        }
    }

    /// Removes the tap and stops the engine. Safe to call from any state.
    /// Must be called on audioQueue.
    private func teardownEngineUnsafe() {
        if isTapInstalled {
            // Route removeTap through the ObjC bridge: removeTapOnBus can also raise an
            // NSException (e.g. if the node/bus state drifted), which Swift cannot catch.
            do {
                try DDAudioTapInstaller.removeTap(on: engine.inputNode, bus: 0)
            } catch {
                Safety.log(
                    "teardownEngineUnsafe() — removeTap raised \((error as NSError).localizedDescription); clearing tap state anyway",
                    category: .audio
                )
            }
            isTapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
    }

    /// Attempts to acquire the single start/recovery slot. Returns false if another
    /// attempt is already in progress. Must be called on audioQueue.
    private func beginStartAttempt() -> Bool {
        if isStartInProgress { return false }
        isStartInProgress = true
        return true
    }

    /// Releases the start/recovery slot. Must be called on audioQueue.
    private func endStartAttempt() {
        isStartInProgress = false
    }

    // fileprivate (not private) so the file-scope Core Audio callback can dispatch to this.
    fileprivate func handleEngineConfigurationChange() {
        guard !isHandlingConfigChange else {
            Safety.log("handleEngineConfigurationChange() — skipping duplicate event (already in progress)", category: .audio)
            return
        }
        isHandlingConfigChange = true
        defer { isHandlingConfigChange = false }

        let wasCaptureSessionActive = isCaptureSessionActive
        let preferredUID = activePreferredInputUID
        let activeUID = activeInputUID

        teardownEngineUnsafe()
        MainActorDispatch.async { [weak self] in
            self?.inputLevel = 0
        }

        guard wasCaptureSessionActive else {
            Safety.log("handleEngineConfigurationChange() — no active capture session; cleanup only", category: .audio)
            return
        }

        Safety.log(
            "handleEngineConfigurationChange() — attempting recovery for preferredUID='\(preferredUID)', previouslyActiveInputUID='\(activeUID)'",
            category: .audio
        )

        do {
            let report = try startRecordingInternal(
                inputDeviceUID: preferredUID,
                reason: .routeRecovery,
                preserveBufferedAudio: true
            )
            MainActorDispatch.async { [weak self] in
                guard let self else { return }
                self.onRouteRecoveryResult?(.success(report))
            }
        } catch {
            let failure = makeRecoveryFailure(error, reason: .routeRecovery, preferredUID: preferredUID)
            Safety.log(
                "handleEngineConfigurationChange() — recovery FAILED for preferredUID='\(preferredUID)', retries=\(failure.retryCount), fallbackNotice=\(failure.recoveryNotice ?? "nil"), error=\(failure.underlyingError)",
                category: .audio
            )
            isCaptureSessionActive = false
            activePreferredInputUID = ""
            activeInputUID = ""
            MainActorDispatch.async { [weak self] in
                guard let self else { return }
                self.inputLevel = 0
                self.onRouteRecoveryResult?(.failure(failure))
                self.onEngineInterrupted?()
            }
        }
    }

    private func performStartAttempt(
        selection: AudioRecorderSelectedInput,
        reason: AudioRecorderStartReason,
        attemptIndex: Int,
        preserveBufferedAudio: Bool
    ) throws -> AudioRecorderStartedInput {
        teardownEngineUnsafe()
        engine.reset()

        let selectionDescription = describeSelection(selection)
        Safety.log(
            "performStartAttempt() — reason=\(reason.rawValue), attempt=\(attemptIndex + 1), selection=\(selectionDescription), preserveBufferedAudio=\(preserveBufferedAudio)",
            category: .audio
        )

        if !preserveBufferedAudio {
            // Capture any pre-trigger audio before resetting accumulated samples.
            let preTriggerSnapshot = preTriggerBuffer?.snapshot() ?? []
            preTriggerBuffer?.clear()
            bufferQueue.sync {
                if preTriggerSnapshot.isEmpty {
                    _accumulatedSamples = []
                } else {
                    Safety.log(
                        "performStartAttempt() — prepending \(preTriggerSnapshot.count) pre-trigger samples",
                        category: .audio
                    )
                    _accumulatedSamples = preTriggerSnapshot
                }
            }
        } else {
            let bufferedSampleCount = bufferQueue.sync { _accumulatedSamples.count }
            Safety.log("performStartAttempt() — preserving \(bufferedSampleCount) buffered samples across recovery", category: .audio)
        }

        switch selection {
        case .systemDefault:
            break
        case .preferred(let match):
            try applyInputDevice(match: match)
        }

        let inputNode = engine.inputNode
        let prePrepareFormat = inputNode.outputFormat(forBus: 0)
        Safety.log(
            "performStartAttempt() — pre-prepare format: \(prePrepareFormat.sampleRate) Hz, \(prePrepareFormat.channelCount) ch",
            category: .audio
        )

        if isTapInstalled {
            // Idempotent: always clear any existing tap (via the exception-safe bridge)
            // before installing a new one, so we never double-install on bus 0.
            do {
                try DDAudioTapInstaller.removeTap(on: inputNode, bus: 0)
            } catch {
                Safety.log(
                    "performStartAttempt() — pre-install removeTap raised \((error as NSError).localizedDescription); clearing tap state anyway",
                    category: .audio
                )
            }
            isTapInstalled = false
        }
        engine.prepare()

        let finalFormat = inputNode.outputFormat(forBus: 0)
        Safety.log(
            "performStartAttempt() — post-prepare format: \(finalFormat.sampleRate) Hz, \(finalFormat.channelCount) ch",
            category: .audio
        )

        guard finalFormat.sampleRate > 0, finalFormat.channelCount > 0 else {
            throw DictationError.audioEngineSetupFailed(
                "Audio input returned an invalid format after prepare() (sampleRate=\(finalFormat.sampleRate), channels=\(finalFormat.channelCount))."
            )
        }

        let previousSampleRate = capturedSampleRate
        capturedSampleRate = finalFormat.sampleRate
        if capturedSampleRate != previousSampleRate {
            preTriggerBuffer?.reset(sampleRate: capturedSampleRate)
        }

        // capturedSampleRate is set above; capture it as a local constant so the tap
        // closure never reads the property from the audio thread (data-race fix).
        let sampleRateForTap = capturedSampleRate   // captured once; never read from audio thread
        try installInputTapSafely(
            on: inputNode,
            sampleRate: sampleRateForTap,
            finalFormat: finalFormat,
            selection: selection,
            reason: reason,
            attemptIndex: attemptIndex,
            preserveBufferedAudio: preserveBufferedAudio
        )

        do {
            Safety.log("performStartAttempt() — calling engine.start()", category: .audio)
            try engine.start()
        } catch {
            // installInputTapSafely just succeeded above, so isTapInstalled is true — but the
            // engine never actually started. Without tearing down here, the tap stays
            // registered on a stopped engine until some *later* start attempt happens to call
            // teardownEngineUnsafe() as its first step; if this was the terminal attempt (e.g.
            // the final system-default fallback), the tap dangles until/unless a fresh start.
            teardownEngineUnsafe()
            engine.reset()
            throw wrapAudioStartError(error, selection: selection, reason: reason, attemptIndex: attemptIndex)
        }

        let startedInput: AudioRecorderStartedInput
        switch selection {
        case .systemDefault:
            startedInput = AudioRecorderStartedInput(uid: "", deviceID: nil)
        case .preferred(let match):
            startedInput = AudioRecorderStartedInput(uid: match.uid, deviceID: match.deviceID)
        }

        Safety.log(
            "performStartAttempt() — engine.start() succeeded for selection=\(selectionDescription), capturedSampleRate=\(capturedSampleRate)",
            category: .audio
        )
        return startedInput
    }

    /// Installs the input tap through the Objective-C `@try/@catch` bridge so that an
    /// `NSException` from AVFoundation (invalid format read at install time, tap already
    /// present, etc.) is caught as a Swift error instead of calling `abort()`.
    ///
    /// On failure this logs a structured `audioEngine` diagnostic, tears the engine down
    /// safely, and throws — letting the existing recovery/completion path handle it.
    private func installInputTapSafely(
        on inputNode: AVAudioInputNode,
        sampleRate: Double,
        finalFormat: AVAudioFormat,
        selection: AudioRecorderSelectedInput,
        reason: AudioRecorderStartReason,
        attemptIndex: Int,
        preserveBufferedAudio: Bool
    ) throws {
        let tapWasBelievedInstalled = isTapInstalled
        do {
            // Pass format: nil so AVAudioEngine uses the input node's hardware format —
            // the only format guaranteed to match the tap. The bridge guarantees that if
            // that format is invalid at install time, we get a thrown error, not a crash.
            try DDAudioTapInstaller.installTap(
                on: inputNode,
                bus: 0,
                bufferSize: 4096,
                format: nil
            ) { [weak self] buffer, _ in
                self?.processAudioBuffer(buffer, sampleRate: sampleRate)
            }
            isTapInstalled = true
        } catch {
            isTapInstalled = false

            let nsError = error as NSError
            let selectedUID: String
            let actualDeviceID: String
            switch selection {
            case .systemDefault:
                selectedUID = "(system default)"
                actualDeviceID = "nil"
            case .preferred(let match):
                selectedUID = match.uid
                actualDeviceID = String(match.deviceID)
            }

            Safety.log(
                "installTap FAILED (NSException bridged to error) — exception=\(nsError.localizedDescription), reason=\(reason.rawValue), attempt=\(attemptIndex + 1), preserveBufferedAudio=\(preserveBufferedAudio), selectedUID='\(selectedUID)', activeInputUID='\(activeInputUID)', deviceID=\(actualDeviceID), inputFormat=\(finalFormat.sampleRate)Hz/\(finalFormat.channelCount)ch, capturedSampleRate=\(sampleRate), engine.isRunning=\(engine.isRunning), tapWasBelievedInstalled=\(tapWasBelievedInstalled)",
                category: .audio
            )

            // Leave the engine in a clean, stopped state before propagating the failure
            // so the next attempt (or recovery) starts from a known-good baseline.
            teardownEngineUnsafe()
            engine.reset()

            throw DictationError.audioEngineSetupFailed(
                "Could not start microphone capture (tap installation failed: \(nsError.localizedDescription))."
            )
        }
    }

    private func applyInputDevice(match: AudioInputDeviceMatch) throws {
        Safety.log(
            "applyInputDevice() — preferredUID='\(match.uid)', deviceID=\(match.deviceID), hasInputChannels=\(match.hasInputChannels)",
            category: .audio
        )
        guard let audioUnit = engine.inputNode.audioUnit else {
            throw DictationError.audioEngineSetupFailed("Audio input node could not provide an audio unit for device selection.")
        }

        var id = match.deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            throw DictationError.audioEngineSetupFailed(
                "AudioUnitSetProperty failed for preferred input device '\(match.uid)' (deviceID=\(match.deviceID), status=\(status))."
            )
        }
    }

    private func wrapAudioStartError(
        _ error: Error,
        selection: AudioRecorderSelectedInput,
        reason: AudioRecorderStartReason,
        attemptIndex: Int
    ) -> Error {
        let stage: String
        switch selection {
        case .systemDefault:
            stage = reason == .routeRecovery ? "route-recovery fallback start" : "system-default fallback start"
        case .preferred:
            stage = reason == .routeRecovery ? "route-recovery preferred start" : "initial preferred start"
        }

        let errorDescription = error.localizedDescription
        let nsError = error as NSError
        Safety.log(
            "wrapAudioStartError() — stage=\(stage), attempt=\(attemptIndex + 1), domain=\(nsError.domain), code=\(nsError.code), description=\(errorDescription)",
            category: .audio
        )

        if let recoveryFailure = error as? AudioRecorderRecoveryFailure {
            return recoveryFailure
        }
        if let dictationError = error as? DictationError {
            return dictationError
        }
        return DictationError.audioEngineSetupFailed("\(stage): \(errorDescription)")
    }

    private func makeRecoveryFailure(
        _ error: Error,
        reason: AudioRecorderStartReason,
        preferredUID: String
    ) -> AudioRecorderRecoveryFailure {
        if let failure = error as? AudioRecorderRecoveryFailure {
            return failure
        }
        return AudioRecorderRecoveryFailure(
            reason: reason,
            requestedPreferredUID: preferredUID,
            preferredInputDeviceID: nil,
            retryCount: 0,
            recoveryNotice: nil,
            shouldClearStoredPreferredUID: false,
            underlyingError: error
        )
    }

    private func markPreferredDeviceOnCooldown(_ uid: String) {
        guard !uid.isEmpty else { return }
        preferredInputCooldownUntil[uid] = Date().addingTimeInterval(preferredInputFailureCooldown)
        Safety.log(
            "AudioRecorderService — preferred input uid='\(uid)' placed on \(Int(preferredInputFailureCooldown))s cooldown after Core Audio error -10868",
            category: .audio
        )
    }

    private func preferredCooldownNotice(for uid: String) -> String? {
        guard !uid.isEmpty else { return nil }
        guard let until = preferredInputCooldownUntil[uid] else { return nil }
        if until <= Date() {
            preferredInputCooldownUntil.removeValue(forKey: uid)
            Safety.log("AudioRecorderService — preferred input uid='\(uid)' cooldown expired", category: .audio)
            return nil
        }
        return "Preferred microphone could not be opened. DexDictate switched to System Default Input."
    }

    private func adjustedReportForCooldown(
        _ report: AudioRecorderStartReport,
        requestedPreferredUID: String,
        recoveryNotice: String?
    ) -> AudioRecorderStartReport {
        guard let recoveryNotice, !requestedPreferredUID.isEmpty else { return report }
        return AudioRecorderStartReport(
            reason: report.reason,
            requestedPreferredUID: requestedPreferredUID,
            activeInputUID: report.activeInputUID,
            activeInputDeviceID: report.activeInputDeviceID,
            preferredInputDeviceID: report.preferredInputDeviceID,
            usedSystemDefault: true,
            retryCount: report.retryCount,
            recoveryNotice: recoveryNotice,
            shouldClearStoredPreferredUID: false
        )
    }

    private func rebuildAfterExternalAudioReset(preferredUID: String, reason: AudioRecorderStartReason) {
        do {
            let report = try startRecordingInternal(
                inputDeviceUID: preferredUID,
                reason: reason,
                preserveBufferedAudio: true
            )
            Safety.log(
                "AudioRecorderService — external audio rebuild succeeded; finalDecision=\(report.finalDecisionDescription)",
                category: .audio
            )
            MainActorDispatch.async { [weak self] in
                self?.onRouteRecoveryResult?(.success(report))
            }
        } catch {
            let failure = makeRecoveryFailure(error, reason: reason, preferredUID: preferredUID)
            Safety.log("AudioRecorderService — external audio rebuild failed: \(failure.localizedDescription)", category: .audio)
            isCaptureSessionActive = false
            activePreferredInputUID = ""
            activeInputUID = ""
            MainActorDispatch.async { [weak self] in
                guard let self else { return }
                self.inputLevel = 0
                self.onRouteRecoveryResult?(.failure(failure))
                self.onEngineInterrupted?()
            }
        }
    }

    private func describeSelection(_ selection: AudioRecorderSelectedInput) -> String {
        switch selection {
        case .systemDefault:
            return "systemDefault"
        case .preferred(let match):
            return "preferred(uid=\(match.uid), deviceID=\(match.deviceID), hasInputChannels=\(match.hasInputChannels))"
        }
    }

    // MARK: - Audio Accumulation

    private let bufferQueue = DispatchQueue(label: "com.dexdictate.audioBuffer")
    private let maxSampleCount = 48000 * 600  // 10 minutes at 48 kHz
    nonisolated(unsafe) private var _accumulatedSamples: [Float] = []
    private(set) var capturedSampleRate: Double = 44100

    // MARK: - Pre-trigger Buffer

    /// Circular audio buffer that retains the last 750ms of audio so that the onset of
    /// speech is not lost when dictation begins. Allocated lazily; nil when the flag is off.
    // nonisolated(unsafe): pointer is immutable after init; internal state is guarded by PreTriggerAudioBuffer's os_unfair_lock.
    // Evaluated once at init; runtime flag changes require a new service instance.
    nonisolated(unsafe) private var preTriggerBuffer: PreTriggerAudioBuffer? = {
        ExperimentFlags.enablePreTriggerBuffer ? PreTriggerAudioBuffer(durationSeconds: 0.75) : nil
    }()

    #if DEBUG
    /// Internal seam that calls `setupDefaultDeviceListener()` for testing the idempotency guard.
    /// Allows tests to invoke the private method a second time and verify no double-registration occurs.
    internal func setupDefaultDeviceListenerForTesting() {
        setupDefaultDeviceListener()
    }

    /// Internal seam to inject mock float samples directly into the buffer queue during testing.
    internal func injectMockSamples(_ samples: [Float]) {
        bufferQueue.sync {
            _accumulatedSamples.append(contentsOf: samples)
        }
    }

    internal func setCapturedSampleRateForTesting(_ rate: Double) {
        capturedSampleRate = rate
    }

    /// Whether the service believes a tap is currently installed on bus 0.
    internal var isTapInstalledForTesting: Bool { isTapInstalled }

    /// Forces the believed tap-installed state, for exercising teardown transitions.
    internal func setTapBelievedInstalledForTesting(_ installed: Bool) {
        isTapInstalled = installed
    }

    /// Runs the real engine teardown path so tests can assert tap state is cleared.
    internal func teardownEngineForTesting() {
        teardownEngineUnsafe()
    }

    /// Exposes the real start/recovery overlap guard primitives so tests exercise the
    /// exact code path used by `startRecordingInternal`.
    internal func beginStartAttemptForTesting() -> Bool { beginStartAttempt() }
    internal func endStartAttemptForTesting() { endStartAttempt() }
    internal var isStartInProgressForTesting: Bool { isStartInProgress }
    #endif

    func collectRecording() -> [Float] {
        bufferQueue.sync {
            let samples = _accumulatedSamples
            _accumulatedSamples = []
            return samples
        }
    }

    // Called on AVAudioEngine's internal audio thread — never main thread.
    private func processAudioBuffer(_ buffer: AVAudioPCMBuffer, sampleRate: Double) {
        onRawAudioBuffer?(buffer)

        // Copy buffer to local array first — tap buffer is only valid during this callback.
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channelData = buffer.floatChannelData?[0] else { return }

        var chunk = [Float](repeating: 0, count: frameLength)
        chunk.withUnsafeMutableBufferPointer { dst in
            let src = UnsafeBufferPointer(start: channelData, count: frameLength)
            dst.baseAddress?.initialize(from: src.baseAddress!, count: frameLength)
        }

        // Compute RMS from local copy — no lock needed.
        var sumSquares: Float = 0
        for s in chunk { sumSquares += s * s }

        // Pre-trigger buffer: write the chunk with a minimal os_unfair_lock — no await,
        // no @MainActor crossing, no allocation. Safe on the real-time audio thread.
        // `sampleRate` is the local constant captured at installTap time — no property read from audio thread.
        preTriggerBuffer?.append(chunk, sampleRate: sampleRate)

        // Async enqueue to bufferQueue — does not block the audio thread.
        bufferQueue.async { [weak self] in
            guard let self else { return }
            let cap = self.maxSampleCount
            let currentCount = self._accumulatedSamples.count
            if currentCount + frameLength > cap {
                // Drop oldest samples to make room.
                let overflow = currentCount + frameLength - cap
                self._accumulatedSamples.removeFirst(overflow)
            }
            self._accumulatedSamples.append(contentsOf: chunk)
            if currentCount == 0 {
                self.onFirstAudioBuffer?(frameLength, sampleRate)
                Safety.log("AudioRecorderService: first audio buffer received — frames=\(frameLength), sampleRate=\(sampleRate)", category: .audio)
            }
        }

        let rms = sqrt(sumSquares / Float(frameLength))
        let normalized = AudioLevelNormalizer.normalize(Double(rms))
        MainActorDispatch.async { [weak self] in
            self?.inputLevel = normalized
        }
    }
}
