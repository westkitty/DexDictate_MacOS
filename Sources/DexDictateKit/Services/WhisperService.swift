import Foundation
import SwiftWhisper

enum WhisperTranscriptionMode {
    case liveDictation
    case importedFile
}

@MainActor
public class WhisperService: ObservableObject {
    private var whisper: Whisper?
    @Published public var isModelLoaded: Bool = false
    @Published public var isTranscribing: Bool = false
    @Published public private(set) var loadedModelID: String?
    @Published public private(set) var loadedModelURL: URL?
    @Published public private(set) var loadedDecodeProfileName: String?
    private var loadedDecodeProfile: ExperimentFlags.DecodeProfile = ExperimentFlags.whisperDecodeProfile

    /// Cancelling the wrapping Task does not interrupt SwiftWhisper's C call.
    /// Result delivery is generation-scoped and does not use delegate callbacks.
    private var transcriptionTask: Task<Void, Never>?

    /// Monotonically-increasing generation counter.  Each new transcription increments this
    /// before launching its Task.  The Task captures its own generation value and only clears
    /// `isTranscribing` when its generation still matches — preventing a cancelled task's
    /// deferred cleanup from resetting the flag for a newly-started transcription.
    private var transcriptionGeneration: Int = 0

    // Callback closure to pass text back to the engine on the main actor.
    public var ontranscriptionComplete: (@MainActor @Sendable (String) -> Void)?

    /// Cached initial prompt as C string for whisper.cpp
    private var _initialPromptCString: UnsafeMutablePointer<CChar>?
    private var currentInitialPrompt: String?

    /// True while a silent warm-up inference is in flight. The completion of that inference
    /// must NOT be forwarded to `ontranscriptionComplete` (it would clobber the live transcript
    /// with an empty result). Any real transcription clears this flag, so a warm-up that is
    /// superseded by a real request never suppresses the real result.
    private var isWarmingUp = false

    public init() {}

    deinit {
        if let ptr = _initialPromptCString {
            free(ptr)
        }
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
            whisper = Whisper(fromFileURL: url, withParams: params)
            if whisper != nil {
                whisper?.delegate = self
                applyCurrentInitialPrompt()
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

    private func configureParams(
        for mode: WhisperTranscriptionMode,
        decodeProfile overrideProfile: ExperimentFlags.DecodeProfile? = nil
    ) {
        let resolvedProfile = overrideProfile ?? loadedDecodeProfile
        whisper?.params = Self.makeParams(for: resolvedProfile, mode: mode)
        applyCurrentInitialPrompt()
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

    public func setInitialPrompt(_ prompt: String?) {
        let trimmed = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        currentInitialPrompt = (trimmed?.isEmpty == false) ? trimmed : nil
        applyCurrentInitialPrompt()
    }
    
    /// Runs a silent inference to prime whisper.cpp's internal buffers (and the Core ML / Metal
    /// pipeline when present), eliminating first-transcription latency. The result is suppressed
    /// so it never reaches the UI. Safe to call after every model load; no-ops if a transcription
    /// is already running.
    public func warmup() {
        guard isModelLoaded, whisper != nil, !isTranscribing, !isWarmingUp else { return }
        isWarmingUp = true
        Safety.log("Whisper warm-up starting (silent inference)", category: .transcription)
        configureParams(for: .liveDictation)
        // 0.5 s of silence at Whisper's required 16 kHz rate.
        let silenceFrames = [Float](repeating: 0, count: 8000)
        _ = transcribeWithCurrentParams(audioFrames: silenceFrames)
    }

    /// Waits until any in-flight warm-up/transcription task has left the underlying whisper.cpp
    /// instance idle. This is primarily for benchmark/verification callers that need a clean
    /// measurement immediately after model load; production dictation still uses `transcribe`.
    public func waitUntilIdle(timeout: TimeInterval = 5.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isTranscribing && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return !isTranscribing
    }

    public func transcribe(
        audioFrames: [Float],
        decodeProfile: ExperimentFlags.DecodeProfile? = nil
    ) -> Bool {
        isWarmingUp = false
        configureParams(for: .liveDictation, decodeProfile: decodeProfile)
        return transcribeWithCurrentParams(audioFrames: audioFrames)
    }

    public func transcribeImportedFile(
        audioFrames: [Float],
        decodeProfile: ExperimentFlags.DecodeProfile? = nil
    ) -> Bool {
        isWarmingUp = false
        configureParams(for: .importedFile, decodeProfile: decodeProfile)
        return transcribeWithCurrentParams(audioFrames: audioFrames)
    }

    private func transcribeWithCurrentParams(audioFrames: [Float]) -> Bool {
        guard let whisper = whisper, isModelLoaded else {
            Safety.log("transcribe() skipped — whisper=\(self.whisper == nil ? "nil" : "ok") isModelLoaded=\(isModelLoaded)")
            return false
        }
        // Cancel any in-flight transcription before starting a new one.
        // whisper.cpp is not thread-safe; concurrent calls cause undefined behaviour.
        transcriptionTask?.cancel()
        isTranscribing = true

        // Bump the generation counter so the cancelled task's cleanup block can detect
        // that a newer transcription has taken over and must NOT clear isTranscribing.
        transcriptionGeneration &+= 1
        let myGeneration = transcriptionGeneration
        let startedAt = Date()

        let warmup = isWarmingUp
        let completion = ontranscriptionComplete
        transcriptionTask = Task {
            let result: String
            do {
                let segments = try await whisper.transcribeWhenFree(audioFrames: audioFrames)
                result = segments.map { $0.text }.joined(separator: " ")
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                Safety.log("Whisper transcribe completed in \(elapsedMs)ms", category: .transcription)
            } catch {
                if case WhisperError.instanceBusy = error {
                    Safety.log("Whisper rejected transcribe(): previous call still in flight", category: .transcription)
                } else if !(error is CancellationError) {
                    Safety.log("ERROR: Whisper transcription failed: \(error)", category: .transcription)
                }
                result = ""
            }

            guard self.transcriptionGeneration == myGeneration, !Task.isCancelled else { return }
            self.isTranscribing = false
            if warmup {
                self.isWarmingUp = false
                return
            }
            completion?(result)
        }
        return true
    }

    /// Cancels the wrapping Swift Task for any in-flight transcription and resets
    /// `isTranscribing`/generation bookkeeping. Does NOT interrupt `whisper_full()` itself if
    /// it's already running — see the note on `transcriptionTask` — so a call already in
    /// flight still runs to completion in the background; this just stops its result from
    /// being delivered. Call before stopping recording.
    public func cancelTranscription() {
        transcriptionTask?.cancel()
        transcriptionTask = nil
        // Bump generation so the cancelled task's cleanup block won't clear isTranscribing
        // after we set it to false here — avoiding a spurious double-write.
        transcriptionGeneration &+= 1
        isTranscribing = false
    }

    private func applyCurrentInitialPrompt() {
        if let ptr = _initialPromptCString {
            free(ptr)
            _initialPromptCString = nil
        }

        guard let prompt = currentInitialPrompt, !prompt.isEmpty else {
            whisper?.params.initial_prompt = nil
            return
        }

        let duplicated = strdup(prompt)
        _initialPromptCString = duplicated
        if let duplicated {
            whisper?.params.initial_prompt = UnsafePointer(duplicated)
        } else {
            whisper?.params.initial_prompt = nil
        }
    }
}

private extension Whisper {
    /// Waits for the previous call to finish, then transcribes. SwiftWhisper rejects overlapping calls, and it
    /// delivers a result slightly before clearing `inProgress`, so even a request made after the
    /// previous one "completed" could be rejected and its audio lost as an empty transcript.
    /// Bounded: after `timeout` the call goes ahead and is rejected as busy, as before.
    @MainActor
    func transcribeWhenFree(audioFrames: [Float], timeout: TimeInterval = 5.0) async throws -> [Segment] {
        let deadline = Date().addingTimeInterval(timeout)
        while inProgress && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        return try await transcribe(audioFrames: audioFrames)
    }
}

extension WhisperService: WhisperDelegate {
    nonisolated public func whisper(_ whisper: Whisper, didUpdateProgress progress: Double) {
        // Optional: Update progress UI
    }
    
    nonisolated public func whisper(_ whisper: Whisper, didProcessNewSegments segments: [Segment], atIndex index: Int) {
        // Handle partial results if needed
    }
    
    // The async call already supplies success/error to its own generation.
    nonisolated public func whisper(_ whisper: Whisper, didCompleteWithSegments segments: [Segment]) {}

    nonisolated public func whisper(_ whisper: Whisper, didErrorWith error: Error) {}
}
