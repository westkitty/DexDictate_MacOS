import Foundation
import SwiftWhisper

enum WhisperTranscriptionMode {
    case liveDictation
    case importedFile
}

/// Immutable, request-scoped outcome of one Whisper inference request.
///
/// Busy, failure, cancellation and "model unavailable" are deliberately distinct from a
/// successful transcription that produced empty text — only `.transcribed("")` means silence.
public enum WhisperRequestOutcome: Equatable, Sendable {
    case transcribed(String)
    case busy
    case failed(String)
    case cancelled
    case modelUnavailable

    /// Text for legacy single-closure callers, which historically received `""` for every
    /// non-success outcome.
    var legacyText: String {
        if case .transcribed(let text) = self { return text }
        return ""
    }
}

/// Opaque identity of one submitted Whisper request.
public struct WhisperRequestID: Hashable, Sendable {
    let rawValue: UInt64
}

/// Native inference backend. Exactly one request is in flight at a time — `WhisperService`
/// serializes calls — and `transcribe` must not return until the native work for that call has
/// completely finished (it owns the parameter and prompt memory the native code reads).
@MainActor
protocol WhisperInferenceBackend: AnyObject {
    func transcribe(
        frames: [Float],
        mode: WhisperTranscriptionMode,
        decodeProfile: ExperimentFlags.DecodeProfile,
        initialPrompt: String?
    ) async -> WhisperRequestOutcome
}

/// Production backend over the pinned SwiftWhisper revision (deb1cb6).
///
/// Pinned-API facts this relies on (verified against the pinned source):
/// - `Whisper.transcribe(audioFrames:)` runs `whisper_full` on a global queue and resumes only
///   after it returns; there is no way to interrupt it. Swift Task cancellation does not stop it.
/// - The native call reads `params` (including `initial_prompt` and the `language` C string
///   that `WhisperParams.deinit` frees) after the call starts, so params and prompt memory must
///   stay alive and unmodified until the call resumes. This backend therefore owns a fresh
///   params object and a strdup'd prompt for the whole call and never mutates them mid-flight.
/// - `inProgress` is cleared on the background queue *after* the main-queue completion is
///   dispatched, so a request issued immediately after a completion can spuriously receive
///   `instanceBusy`. That transient case is retried briefly; persistent busy is reported as busy.
@MainActor
final class SwiftWhisperInferenceBackend: WhisperInferenceBackend {
    private let whisper: Whisper
    private static let busyRetryLimit = 100
    private static let busyRetryDelayNanoseconds: UInt64 = 10_000_000

    init(whisper: Whisper) {
        self.whisper = whisper
    }

    static func outcome(for error: Error) -> WhisperRequestOutcome {
        if case WhisperError.instanceBusy = error {
            return .busy
        }
        if case WhisperError.cancelled = error {
            return .cancelled
        }
        return .failed(String(describing: error))
    }

    func transcribe(
        frames: [Float],
        mode: WhisperTranscriptionMode,
        decodeProfile: ExperimentFlags.DecodeProfile,
        initialPrompt: String?
    ) async -> WhisperRequestOutcome {
        let params = WhisperService.makeParams(for: decodeProfile, mode: mode)
        let promptPointer: UnsafeMutablePointer<CChar>? = initialPrompt.flatMap { strdup($0) }
        params.initial_prompt = promptPointer.map { UnsafePointer($0) }
        whisper.params = params
        defer {
            // Native work has finished by the time any path below returns; only now is it safe
            // to drop the prompt memory the call was reading.
            if whisper.params === params {
                whisper.params.initial_prompt = nil
            }
            if let promptPointer {
                free(promptPointer)
            }
        }

        var busyRetries = 0
        while true {
            do {
                let segments = try await whisper.transcribe(audioFrames: frames)
                return .transcribed(segments.map { $0.text }.joined(separator: " "))
            } catch WhisperError.instanceBusy where busyRetries < Self.busyRetryLimit {
                busyRetries += 1
                try? await Task.sleep(nanoseconds: Self.busyRetryDelayNanoseconds)
            } catch {
                return Self.outcome(for: error)
            }
        }
    }
}

@MainActor
public class WhisperService: ObservableObject {
    @Published public var isModelLoaded: Bool = false
    /// True while any request (including warm-up) is queued or its native work is still running.
    @Published public var isTranscribing: Bool = false
    @Published public private(set) var loadedModelID: String?
    @Published public private(set) var loadedModelURL: URL?
    @Published public private(set) var loadedDecodeProfileName: String?
    private var loadedDecodeProfile: ExperimentFlags.DecodeProfile = ExperimentFlags.whisperDecodeProfile

    /// The loaded model's inference backend. Replacing it (model reload) never frees a model
    /// that native work is still using: the in-flight request's Task holds its own reference.
    private var backend: WhisperInferenceBackend?

    /// Legacy single-slot callback. Retained for verification/benchmark callers; it is captured
    /// immutably at submission time, so reassigning it later cannot redirect an earlier request.
    /// `TranscriptionEngine` uses `submit(...)` with a request-scoped completion instead.
    public var ontranscriptionComplete: (@MainActor @Sendable (String) -> Void)?

    private var currentInitialPrompt: String?

    private final class PendingRequest {
        let id: WhisperRequestID
        let frames: [Float]
        let mode: WhisperTranscriptionMode
        let decodeProfile: ExperimentFlags.DecodeProfile
        let initialPrompt: String?
        let isWarmup: Bool
        /// Cleared on delivery, which makes completion exactly-once by construction.
        var completion: (@MainActor (WhisperRequestOutcome) -> Void)?
        var isCancelled = false

        init(
            id: WhisperRequestID,
            frames: [Float],
            mode: WhisperTranscriptionMode,
            decodeProfile: ExperimentFlags.DecodeProfile,
            initialPrompt: String?,
            isWarmup: Bool,
            completion: @escaping @MainActor (WhisperRequestOutcome) -> Void
        ) {
            self.id = id
            self.frames = frames
            self.mode = mode
            self.decodeProfile = decodeProfile
            self.initialPrompt = initialPrompt
            self.isWarmup = isWarmup
            self.completion = completion
        }
    }

    private var queuedRequests: [PendingRequest] = []
    /// The request whose native work is currently running. It stays set after cancellation
    /// until the native call has actually drained.
    private var activeRequest: PendingRequest?
    private var nextRequestNumber: UInt64 = 0

    public init() {}

    init(testingBackend: WhisperInferenceBackend, modelID: String = "test-backend") {
        backend = testingBackend
        isModelLoaded = true
        loadedModelID = modelID
    }

    public func loadModel(
        url: URL,
        modelID: String? = nil,
        decodeProfile: ExperimentFlags.DecodeProfile? = nil
    ) {
        do {
#if DEBUG
            Safety.log("DEBUG build detected — transcription may be slow without optimized SwiftWhisper binaries")
#endif
            // Verify model file exists
            guard FileManager.default.fileExists(atPath: url.path) else {
                Safety.log("ERROR: Model file not found at \(url.path)")
                isModelLoaded = false
                return
            }

            // Check available disk space to prevent silent failures
            let resourceValues = try url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            let availableSpace = resourceValues.volumeAvailableCapacity ?? 0

            // Get model file size
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let modelSize = attrs[.size] as? UInt64 ?? 0

            // Ensure we have enough space (model size + 100MB safety margin)
            let requiredSpace = Int64(modelSize) + (100 * 1024 * 1024)
            guard availableSpace > requiredSpace else {
                Safety.log("ERROR: Insufficient disk space: need \(requiredSpace) bytes, have \(availableSpace) bytes")
                isModelLoaded = false
                return
            }

            // Build speed-optimised params before loading the model.
            let resolvedProfile = decodeProfile ?? ExperimentFlags.whisperDecodeProfile
            let params = Self.makeParams(for: resolvedProfile, mode: .liveDictation)

            // whisper.cpp will auto-load "<model>-encoder.mlmodelc" when present.
            // If absent, it falls back to CPU/Accelerate (still fully offline).
            let coreMLEncoderPath = url.deletingPathExtension().path + "-encoder.mlmodelc"
            if FileManager.default.fileExists(atPath: coreMLEncoderPath) {
                Safety.log("Core ML encoder detected at \(coreMLEncoderPath)")
            } else {
                Safety.log("Core ML encoder not found; using CPU/Accelerate path")
            }

            // Now load the model
            Safety.log("Loading Whisper model from \(url.path) (\(modelSize / 1024 / 1024) MB)...")
            // No delegate is installed: results are taken only from each request's own
            // completion, so delegate callbacks can never be routed to the wrong request.
            let loadedWhisper: Whisper? = Whisper(fromFileURL: url, withParams: params)
            if let loadedWhisper {
                backend = SwiftWhisperInferenceBackend(whisper: loadedWhisper)
                isModelLoaded = true
                loadedModelID = modelID ?? url.deletingPathExtension().lastPathComponent
                loadedModelURL = url
                loadedDecodeProfileName = resolvedProfile.cliName
                loadedDecodeProfile = resolvedProfile
                Safety.log("Whisper model loaded successfully")
                // Prime whisper.cpp / Metal buffers with a silent inference so the first real
                // transcription does not pay the cold-start cost.
                warmup()
            } else {
                Safety.log("ERROR: Whisper(fromFileURL:) returned nil — model load failed")
                backend = nil
                isModelLoaded = false
                loadedModelID = nil
                loadedModelURL = nil
                loadedDecodeProfileName = nil
                loadedDecodeProfile = ExperimentFlags.whisperDecodeProfile
            }
        } catch {
            Safety.log("ERROR: Exception during model load: \(error)")
            isModelLoaded = false
            loadedModelID = nil
            loadedModelURL = nil
            loadedDecodeProfileName = nil
            loadedDecodeProfile = ExperimentFlags.whisperDecodeProfile
        }
    }

    /// Returns a WhisperParams tuned for minimum latency on the tiny.en model.
    ///
    /// Key changes from defaults:
    /// - `greedy.best_of = 1`  — run the decoder exactly once (default: 2 passes). Single pass
    ///   halves CPU time for greedy decoding with no perceptible quality difference on short
    ///   dictation utterances.
    /// - `speed_up = true`     — enables the Phase Vocoder trick: audio context is halved by
    ///   merging pairs of frequency bins, so the transformer processes half as many frames.
    ///   Works well on tiny/base models; small accuracy trade-off.
    /// - `n_threads = min(4, activeProcessorCount)` — follows whisper.cpp's default thread cap;
    ///   this usually improves short-utterance latency vs over-threading tiny models.
    /// - `no_context = true`   — already default; confirmed off here to avoid ghost tokens.
    /// - `single_segment = true` — forces output into one segment, avoiding extra segmentation
    ///   overhead for short utterances.
    /// - `print_timestamps = false` and `token_timestamps = false` — skip timestamp work for
    ///   plain dictation text.
    /// - `temperature_inc = 0` — disables multi-pass fallback decoding (big win on hard/noisy
    ///   clips where retries can explode latency).
    /// - `max_tokens = 128` — caps runaway decoding on noise while keeping normal dictation
    ///   lengths intact.
    /// - `suppress_non_speech_tokens = true` — reduces non-speech hallucinations and wasted decode.
    nonisolated static func makeParams(
        for decodeProfile: ExperimentFlags.DecodeProfile,
        mode: WhisperTranscriptionMode
    ) -> WhisperParams {
        let params = WhisperParams(strategy: .greedy)
        
        switch decodeProfile {
        case .accuracy:
            params.greedy.best_of = 2
            params.speed_up = false
            params.temperature_inc = 0.2
        case .balanced:
            params.greedy.best_of = 1
            params.speed_up = false
            params.temperature_inc = 0.0
        case .speed:
            params.greedy.best_of = 1
            params.speed_up = true
            params.temperature_inc = 0.0
        }

        // For tiny/base models, whisper.cpp's default cap of 4 threads is often lower latency.
        params.n_threads = Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)))
        // Dictation does not need timestamps; keep timestamp features disabled.
        params.print_timestamps = false
        params.token_timestamps = false
        // Progress callback/UI is unused; disable extra progress work.
        params.print_progress = false
        // Language already locked to English (model is tiny.en); set explicitly.
        params.language = .english

        switch mode {
        case .liveDictation:
            // Disable carry-over prompt/context between calls for independent short utterances.
            params.no_context = true
            // Prevent pathological long decodes on noisy input.
            params.max_tokens = 128
            // Helps suppress non-speech artifacts in dictation-style input.
            params.suppress_non_speech_tokens = true
            // One segment for short utterances — avoids multi-segment tokenisation overhead.
            params.single_segment = true
        case .importedFile:
            // Full-file transcription needs segment breaks and decoder context across them.
            params.no_context = false
            params.max_tokens = 0
            params.single_segment = false
            // Imported files are not latency-sensitive; avoid the 2x phase-vocoder shortcut.
            params.speed_up = false
            params.suppress_non_speech_tokens = true
        }

        Safety.log(
            "WhisperParams[\(mode == .liveDictation ? "live" : "file")]: best_of=\(params.greedy.best_of) " +
            "speed_up=\(params.speed_up) no_context=\(params.no_context) max_tokens=\(params.max_tokens) " +
            "single_segment=\(params.single_segment)"
        )
        return params
    }

    public func loadEmbeddedModel() {
        Safety.log("Looking for tiny.en.bin in resourceBundle: \(Safety.resourceBundle.bundlePath)")
        if let url = Safety.resourceBundle.url(forResource: "tiny.en", withExtension: "bin") {
            Safety.log("Found model at \(url.path)")
            loadModel(url: url, modelID: "tiny.en")
        } else {
            Safety.log("ERROR: tiny.en.bin not found in bundle at \(Safety.resourceBundle.bundlePath)")
        }
    }

    public func ensureModelLoaded(
        descriptor: WhisperModelDescriptor,
        decodeProfile: ExperimentFlags.DecodeProfile? = nil
    ) {
        let targetProfile = decodeProfile?.cliName ?? ExperimentFlags.whisperDecodeProfile.cliName
        if isModelLoaded,
           loadedModelID == descriptor.id,
           loadedModelURL == descriptor.url,
           loadedDecodeProfileName == targetProfile {
            return
        }

        loadModel(url: descriptor.url, modelID: descriptor.id, decodeProfile: decodeProfile)
    }

    /// Stores the prompt used by requests submitted *after* this call. A request snapshots
    /// the prompt at submission, so changing or clearing it later never affects (or frees
    /// memory used by) a request that is already queued or running.
    public func setInitialPrompt(_ prompt: String?) {
        let trimmed = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        currentInitialPrompt = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// Runs a silent inference to prime whisper.cpp's internal buffers (and the Core ML / Metal
    /// pipeline when present). Warm-up is an ordinary serialized request whose completion is
    /// private to this class: it can never reach a caller's completion, and a real request
    /// submitted while it runs waits for it to drain instead of being rejected as busy.
    /// No-ops when anything is already queued or running.
    public func warmup() {
        guard isModelLoaded, backend != nil, activeRequest == nil, queuedRequests.isEmpty else { return }
        Safety.log("Whisper warm-up starting (silent inference)", category: .transcription)
        // 0.5 s of silence at Whisper's required 16 kHz rate.
        let silenceFrames = [Float](repeating: 0, count: 8000)
        enqueue(
            RequestSpec(
                frames: silenceFrames,
                mode: .liveDictation,
                decodeProfile: loadedDecodeProfile,
                initialPrompt: nil,
                isWarmup: true
            ),
            completion: { outcome in
                Safety.log("Whisper warm-up complete (\(WhisperService.outcomeSummary(outcome)))", category: .transcription)
            }
        )
    }

    /// Waits until no request is queued and no native inference is running.
    public func waitUntilIdle(timeout: TimeInterval = 5.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isTranscribing && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return !isTranscribing
    }

    /// Submits one inference request with an immutable, request-scoped completion.
    ///
    /// - Returns: the request id, or `nil` when no model is loaded. A `nil` return means the
    ///   request was refused synchronously and `completion` will never be called.
    /// - The completion runs exactly once on the main actor with `.transcribed(text)`,
    ///   `.busy`, `.failed`, `.modelUnavailable`, or `.cancelled` (immediately on `cancel`).
    /// - Requests are serialized: a request submitted while another (or a warm-up) is still
    ///   running starts only after that native call has drained.
    @discardableResult
    public func submit(
        audioFrames: [Float],
        decodeProfile: ExperimentFlags.DecodeProfile? = nil,
        completion: @escaping @MainActor (WhisperRequestOutcome) -> Void
    ) -> WhisperRequestID? {
        submit(audioFrames: audioFrames, mode: .liveDictation, decodeProfile: decodeProfile, completion: completion)
    }

    @discardableResult
    func submit(
        audioFrames: [Float],
        mode: WhisperTranscriptionMode,
        decodeProfile: ExperimentFlags.DecodeProfile? = nil,
        completion: @escaping @MainActor (WhisperRequestOutcome) -> Void
    ) -> WhisperRequestID? {
        guard isModelLoaded, backend != nil else {
            Safety.log("transcribe() refused — model not loaded (isModelLoaded=\(isModelLoaded))", category: .transcription)
            return nil
        }
        return enqueue(
            RequestSpec(
                frames: audioFrames,
                mode: mode,
                decodeProfile: decodeProfile ?? loadedDecodeProfile,
                initialPrompt: currentInitialPrompt,
                isWarmup: false
            ),
            completion: completion
        )
    }

    /// Submits an imported-file request (segment-preserving parameters).
    @discardableResult
    public func submitImportedFile(
        audioFrames: [Float],
        decodeProfile: ExperimentFlags.DecodeProfile? = nil,
        completion: @escaping @MainActor (WhisperRequestOutcome) -> Void
    ) -> WhisperRequestID? {
        submit(audioFrames: audioFrames, mode: .importedFile, decodeProfile: decodeProfile, completion: completion)
    }

    /// Legacy API: delivers `.transcribed` text (or `""` for every other outcome) to the
    /// `ontranscriptionComplete` closure that is installed *at the time of this call*.
    public func transcribe(
        audioFrames: [Float],
        decodeProfile: ExperimentFlags.DecodeProfile? = nil
    ) -> Bool {
        let handler = ontranscriptionComplete
        return submit(audioFrames: audioFrames, mode: .liveDictation, decodeProfile: decodeProfile) { outcome in
            handler?(outcome.legacyText)
        } != nil
    }

    /// Legacy API counterpart of `submitImportedFile`.
    public func transcribeImportedFile(
        audioFrames: [Float],
        decodeProfile: ExperimentFlags.DecodeProfile? = nil
    ) -> Bool {
        let handler = ontranscriptionComplete
        return submit(audioFrames: audioFrames, mode: .importedFile, decodeProfile: decodeProfile) { outcome in
            handler?(outcome.legacyText)
        } != nil
    }

    /// Cancels one request. Its completion receives `.cancelled` immediately; if its native
    /// call is already running, that call is left to finish (it cannot be interrupted) and its
    /// result is discarded. Later requests still wait for that native drain.
    public func cancel(_ requestID: WhisperRequestID) {
        if let active = activeRequest, active.id == requestID {
            cancelRequest(active)
            return
        }
        guard let index = queuedRequests.firstIndex(where: { $0.id == requestID }) else { return }
        let request = queuedRequests.remove(at: index)
        cancelRequest(request)
        refreshTranscribingFlag()
    }

    /// Cancels every queued and running caller request (warm-up included). Native work that is
    /// already running drains safely in the background.
    public func cancelAllRequests() {
        let queued = queuedRequests
        queuedRequests.removeAll()
        queued.forEach(cancelRequest)
        if let activeRequest {
            cancelRequest(activeRequest)
        }
        refreshTranscribingFlag()
    }

    /// Legacy name used by `WhisperKitTranscriptionProvider.stopTranscription()`.
    public func cancelTranscription() {
        cancelAllRequests()
    }

    // MARK: - Request queue

    @discardableResult
    /// Immutable inputs of one request, snapshotted at submit time.
    private struct RequestSpec {
        let frames: [Float]
        let mode: WhisperTranscriptionMode
        let decodeProfile: ExperimentFlags.DecodeProfile
        let initialPrompt: String?
        let isWarmup: Bool
    }

    @discardableResult
    private func enqueue(
        _ spec: RequestSpec,
        completion: @escaping @MainActor (WhisperRequestOutcome) -> Void
    ) -> WhisperRequestID {
        nextRequestNumber &+= 1
        let request = PendingRequest(
            id: WhisperRequestID(rawValue: nextRequestNumber),
            frames: spec.frames,
            mode: spec.mode,
            decodeProfile: spec.decodeProfile,
            initialPrompt: spec.initialPrompt,
            isWarmup: spec.isWarmup,
            completion: completion
        )
        queuedRequests.append(request)
        if activeRequest != nil {
            Safety.log(
                "Whisper request \(request.id.rawValue) queued behind in-flight request \(activeRequest?.id.rawValue ?? 0)",
                category: .transcription
            )
        }
        startNextRequestIfIdle()
        return request.id
    }

    private func startNextRequestIfIdle() {
        defer { refreshTranscribingFlag() }
        guard activeRequest == nil else { return }
        while !queuedRequests.isEmpty {
            let request = queuedRequests.removeFirst()
            guard !request.isCancelled else { continue }
            guard let backend else {
                deliver(request, outcome: .modelUnavailable)
                continue
            }
            run(request, on: backend)
            return
        }
    }

    private func run(_ request: PendingRequest, on backend: WhisperInferenceBackend) {
        activeRequest = request
        let startedAt = Date()
        Task { @MainActor [weak self] in
            let outcome = await backend.transcribe(
                frames: request.frames,
                mode: request.mode,
                decodeProfile: request.decodeProfile,
                initialPrompt: request.initialPrompt
            )
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            guard let self else { return }
            if self.activeRequest === request {
                self.activeRequest = nil
            }
            Safety.log(
                "Whisper request \(request.id.rawValue) native work finished in \(elapsedMs)ms — \(WhisperService.outcomeSummary(outcome))\(request.isCancelled ? " (discarded: cancelled)" : "")",
                category: .transcription
            )
            if !request.isCancelled {
                self.deliver(request, outcome: outcome)
            }
            self.startNextRequestIfIdle()
        }
    }

    private func cancelRequest(_ request: PendingRequest) {
        guard !request.isCancelled else { return }
        request.isCancelled = true
        deliver(request, outcome: .cancelled)
    }

    private func deliver(_ request: PendingRequest, outcome: WhisperRequestOutcome) {
        guard let completion = request.completion else { return }
        request.completion = nil
        completion(outcome)
    }

    private func refreshTranscribingFlag() {
        let busy = activeRequest != nil || !queuedRequests.isEmpty
        if isTranscribing != busy {
            isTranscribing = busy
        }
    }

    /// Metadata-only description; never includes transcript text.
    static func outcomeSummary(_ outcome: WhisperRequestOutcome) -> String {
        switch outcome {
        case .transcribed(let text): return "transcribed[\(text.count) chars]"
        case .busy: return "busy"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        case .modelUnavailable: return "modelUnavailable"
        }
    }
}
