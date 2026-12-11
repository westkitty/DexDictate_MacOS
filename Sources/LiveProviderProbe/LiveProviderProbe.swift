import AVFoundation
import DexDictateKit
import FluidAudio
import Foundation

// Runs, as a plain executable, the same checks as the live-provider XCTest cases that CI
// always skips (NemotronDirectManagerDiagnosticTests, NemotronRealAudioPartialPipelineTests,
// TranscriptionProviderRegistryAutoLoadTests, LiveStreamingStatusVocabularyTests), so they
// can run on a Mac that has Command Line Tools but no XCTest. Uses the installed models,
// performs no downloads (a check skips when its model is absent) and requests no
// permissions. Recognized text is never printed: only lengths and keyword-match flags.
// Run from the repository root: `swift run LiveProviderProbe`.

private struct ProbeSkip: Error { let reason: String }
private struct ProbeFailure: Error { let reason: String }

private func require(_ condition: Bool, _ reason: String) throws {
    if !condition { throw ProbeFailure(reason: reason) }
}

private func skipUnless(_ condition: Bool, _ reason: String) throws {
    if !condition { throw ProbeSkip(reason: reason) }
}

private final class Collector: @unchecked Sendable {
    var partials: [String] = []
    var errors: [String] = []
}

@MainActor
private final class Report {
    private(set) var passed = 0
    private(set) var failed = 0
    private(set) var skipped = 0

    func run(_ name: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            passed += 1
            print("PASS  \(name)")
        } catch let skip as ProbeSkip {
            skipped += 1
            print("SKIP  \(name): \(skip.reason)")
        } catch let failure as ProbeFailure {
            failed += 1
            print("FAIL  \(name): \(failure.reason)")
        } catch {
            failed += 1
            print("FAIL  \(name): threw \(error)")
        }
    }
}

enum Fixtures {
    static let sampleURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("sample_corpus/sample.wav")

    static func nemotronCacheDir() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models/nemotron-streaming/2240ms", isDirectory: true)
    }

    static func requireSample() throws {
        try skipUnless(FileManager.default.fileExists(atPath: sampleURL.path), "sample_corpus/sample.wav not found (run from the repository root)")
    }

    /// The sample at its native rate, mono Float32, cut into tap-sized buffers.
    static func sampleBuffers(bufferSize: AVAudioFrameCount = 4096) throws -> [AVAudioPCMBuffer] {
        try requireSample()
        let file = try AVAudioFile(forReading: sampleURL)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: file.fileFormat.sampleRate, channels: 1, interleaved: false),
              let full = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw ProbeSkip(reason: "could not allocate a buffer for sample.wav")
        }
        try file.read(into: full)
        guard let src = full.floatChannelData?[0] else { throw ProbeSkip(reason: "no float channel data") }
        var chunks: [AVAudioPCMBuffer] = []
        var offset: AVAudioFrameCount = 0
        while offset < full.frameLength {
            let length = min(bufferSize, full.frameLength - offset)
            guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length) else { break }
            chunk.frameLength = length
            chunk.floatChannelData?[0].update(from: src.advanced(by: Int(offset)), count: Int(length))
            chunks.append(chunk)
            offset += length
        }
        return chunks
    }

    static func describe(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = trimmed.localizedCaseInsensitiveContains("longer") || trimmed.localizedCaseInsensitiveContains("relaxed")
        return "\(trimmed.count) chars, expected-keyword match: \(matches)"
    }

    static func waitUntil(seconds: TimeInterval, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

// MARK: - FluidAudio manager directly (NemotronDirectManagerDiagnosticTests)

@MainActor
private enum DirectManagerChecks {
    static func loadedManager() async throws -> StreamingNemotronAsrManager {
        let dir = Fixtures.nemotronCacheDir()
        try skipUnless(FileManager.default.fileExists(atPath: dir.appendingPathComponent("encoder").path), "no Nemotron model cached")
        try Fixtures.requireSample()
        let manager = StreamingNemotronAsrManager()
        try await manager.loadModels(from: dir)
        return manager
    }

    static func oneShot() async throws {
        let manager = try await loadedManager()
        let file = try AVAudioFile(forReading: Fixtures.sampleURL)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw ProbeSkip(reason: "could not allocate buffer")
        }
        try file.read(into: buffer)
        _ = try await manager.process(audioBuffer: buffer)
        let transcript = try await manager.finish()
        print("      one-shot transcript: \(Fixtures.describe(transcript))")
        try require(!transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "empty transcript from FluidAudio's reference call pattern")
    }

    static func chunked() async throws {
        let manager = try await loadedManager()
        await manager.reset()
        let buffers = try Fixtures.sampleBuffers()
        for buffer in buffers {
            try await manager.appendAudio(buffer)
            try await manager.processBufferedAudio()
        }
        let partial = await manager.getPartialTranscript()
        let final = try await manager.finish()
        print("      chunked (\(buffers.count) buffers) partial: \(Fixtures.describe(partial)); final: \(Fixtures.describe(final))")
        try require(!(partial + final).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "chunked append produced no text")
    }
}

// MARK: - NemotronTranscriptionProvider (NemotronRealAudioPartialPipelineTests)

@MainActor
private enum ProviderChecks {
    static func loadedProvider() async throws -> NemotronTranscriptionProvider {
        let provider = NemotronTranscriptionProvider()
        try skipUnless(provider.modelInstallStatus == .installed, "no Nemotron model cached")
        await provider.downloadModelsIfNeeded()
        try skipUnless(provider.healthCheck().isAvailable, "Nemotron model did not become available")
        return provider
    }

    /// Production ordering: start, then assign callbacks, then feed audio with no delay.
    static func runSession(_ provider: NemotronTranscriptionProvider, _ buffers: [AVAudioPCMBuffer]) async throws -> Collector {
        let box = Collector()
        try provider.startTranscription()
        provider.onPartialResult = { text in box.partials.append(text) }
        provider.onError = { error in box.errors.append(String(describing: type(of: error))) }
        try require(provider.isSessionActive, "isSessionActive was false immediately after startTranscription()")
        for buffer in buffers { provider.appendAudioBuffer(buffer) }
        await Fixtures.waitUntil(seconds: 30) { !box.partials.isEmpty || !box.errors.isEmpty }
        provider.stopTranscription()
        return box
    }

    static func emitsRecognizablePartial() async throws {
        let provider = try await loadedProvider()
        let buffers = try Fixtures.sampleBuffers()
        let box = try await runSession(provider, buffers)
        try require(box.errors.isEmpty, "provider reported errors: \(box.errors)")
        try require(!box.partials.isEmpty, "zero partial callbacks within 30s")
        let first = box.partials[0]
        print("      first partial: \(Fixtures.describe(first))")
        try require(first.localizedCaseInsensitiveContains("longer") || first.localizedCaseInsensitiveContains("relaxed"),
                    "first partial lacks the sample's expected words")
    }

    static func secondSessionAfterStop() async throws {
        let provider = try await loadedProvider()
        let buffers = try Fixtures.sampleBuffers()
        let first = try await runSession(provider, buffers)
        try require(!first.partials.isEmpty, "first session produced no partials")
        let second = try await runSession(provider, buffers)
        try require(!second.partials.isEmpty, "second session after stop produced no partials")
    }

    static func startThrowsWhenNotLoaded() throws {
        let provider = NemotronTranscriptionProvider()
        var threw = false
        do { try provider.startTranscription() } catch { threw = true }
        try require(threw, "startTranscription() did not throw for an unloaded model")
        try require(!provider.isSessionActive, "session reported active after a failed start")
    }

    static func zeroFrameBuffer() async throws {
        let provider = try await loadedProvider()
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false),
              let empty = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 0) else {
            throw ProbeSkip(reason: "could not build a zero-frame buffer")
        }
        let box = Collector()
        try provider.startTranscription()
        provider.onPartialResult = { text in box.partials.append(text) }
        provider.appendAudioBuffer(empty)
        try await Task.sleep(nanoseconds: 200_000_000)
        provider.stopTranscription()
        try require(box.partials.isEmpty, "a zero-frame buffer triggered a partial")
    }
}

// MARK: - Registry and status vocabulary (AutoLoad + LiveStreamingStatusVocabulary tests)

@MainActor
private enum RegistryChecks {
    static func withLiveTranscription<T>(_ enabled: Bool, _ body: (AppSettings) async throws -> T) async rethrows -> T {
        let settings = AppSettings.shared
        let previous = settings.liveTranscriptionEnabled
        settings.liveTranscriptionEnabled = enabled
        defer { settings.liveTranscriptionEnabled = previous }
        return try await body(settings)
    }

    static func freshRegistry() -> TranscriptionProviderRegistry {
        TranscriptionProviderRegistry(whisperService: WhisperService())
    }

    static func nemotronAutoLoads() async throws {
        try await withLiveTranscription(true) { settings in
            let registry = freshRegistry()
            try skipUnless(registry.nemotronProvider.modelInstallStatus == .installed, "no Nemotron model cached")
            try require(!registry.nemotronProvider.healthCheck().isAvailable, "fresh provider already reported available")
            await registry.loadAlreadyDownloadedModelsIfNeeded(settings: settings)
            try require(registry.nemotronProvider.healthCheck().isAvailable, "installed Nemotron did not become available")
            try require(registry.lastResolution?.selectedProviderID == .nemotron35ASRStreaming06B, "lastResolution did not select Nemotron")
            let status = ModelSelectionActions.liveStreamingStatus(settings: settings, registry: registry)
            try require(status == .readyNemotron && status.headline == "Ready — Nemotron", "status was '\(status.headline)', expected 'Ready — Nemotron'")
        }
    }

    static func nemotronNotLoadedWhenLiveOff() async throws {
        try await withLiveTranscription(false) { settings in
            let registry = freshRegistry()
            try skipUnless(registry.nemotronProvider.modelInstallStatus == .installed, "no Nemotron model cached")
            await registry.loadAlreadyDownloadedModelsIfNeeded(settings: settings)
            try require(!registry.nemotronProvider.healthCheck().isAvailable, "Nemotron loaded although Live Transcription is off")
            let status = ModelSelectionActions.liveStreamingStatus(settings: settings, registry: registry)
            try require(status == .liveTranscriptionOff, "status was '\(status.headline)', expected 'Live Transcription is off'")
        }
    }

    static func parakeetAutoLoads() async throws {
        try await withLiveTranscription(false) { settings in
            let registry = freshRegistry()
            try skipUnless(registry.parakeetProvider.modelInstallStatus == .installed, "no Parakeet model cached")
            await registry.loadAlreadyDownloadedModelsIfNeeded(settings: settings)
            try require(registry.parakeetProvider.healthCheck().isAvailable, "installed Parakeet did not become available")
        }
    }

    static func installedButNotLoadedFallback() async throws {
        try await withLiveTranscription(true) { settings in
            let registry = freshRegistry()
            try skipUnless(registry.nemotronProvider.modelInstallStatus == .installed, "no Nemotron model cached")
            registry.refreshHealthReport()
            try skipUnless(registry.healthReport[.appleSpeech]?.isAvailable != true, "Apple Speech is available to this process")
            let status = ModelSelectionActions.liveStreamingStatus(settings: settings, registry: registry)
            try require(status == .finalOnlyFallback(reason: .speechPermissionRequired),
                        "status was '\(status.headline)' / '\(status.detail ?? "-")'")
        }
    }
}

@main
enum LiveProviderProbe {
    @MainActor
    static func main() async {
        if CommandLine.arguments.contains("--nemotron-load-timing") {
            exit(await NemotronLoadTiming.run())
        }
        if CommandLine.arguments.contains("--nemotron-compute-compare") {
            exit(await NemotronComputeCompare.run())
        }
        let report = Report()
        await report.run("NemotronDirectManager.oneShotProcessOnRealAudio") { try await DirectManagerChecks.oneShot() }
        await report.run("NemotronDirectManager.chunkedAppendAtTapBufferSize") { try await DirectManagerChecks.chunked() }
        await report.run("NemotronProvider.emitsRecognizablePartialForRealAudio") { try await ProviderChecks.emitsRecognizablePartial() }
        await report.run("NemotronProvider.secondSessionAfterStopAlsoProducesPartials") { try await ProviderChecks.secondSessionAfterStop() }
        await report.run("NemotronProvider.startThrowsWhenModelNotLoaded") { try ProviderChecks.startThrowsWhenNotLoaded() }
        await report.run("NemotronProvider.zeroFrameBufferIsSafe") { try await ProviderChecks.zeroFrameBuffer() }
        await report.run("Registry.installedNemotronAutoLoads+statusReadyNemotron") { try await RegistryChecks.nemotronAutoLoads() }
        await report.run("Registry.nemotronNotLoadedWhenLiveTranscriptionOff") { try await RegistryChecks.nemotronNotLoadedWhenLiveOff() }
        await report.run("Registry.installedParakeetAutoLoads") { try await RegistryChecks.parakeetAutoLoads() }
        await report.run("Status.installedButNotLoadedFallsBackToSpeechPermissionRequired") { try await RegistryChecks.installedButNotLoadedFallback() }
        print("== LiveProviderProbe: \(report.passed) passed, \(report.failed) failed, \(report.skipped) skipped")
        exit(report.failed == 0 ? 0 : 1)
    }
}
