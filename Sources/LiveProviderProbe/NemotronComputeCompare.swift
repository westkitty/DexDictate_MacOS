import AVFoundation
import CoreML
import FluidAudio
import Foundation

/// `LiveProviderProbe --nemotron-compute-compare`
///
/// Diagnostic only (PERF-001). For each compute-unit setting, loads the whole Nemotron manager,
/// streams `sample_corpus/sample.wav` through it in tap-sized buffers exactly like the chunked
/// probe check, and prints load time, total and worst-case per-call processing time, real-time
/// factor, and how far the final transcript differs from the Neural Engine baseline (word edit
/// distance). Transcript text is never printed. The Neural Engine pass runs last because its
/// load alone takes minutes on an 8 GB M1.
enum NemotronComputeCompare {
    private struct Result {
        let label: String
        let words: [String]
    }

    @MainActor
    static func run() async -> Int32 {
        let dir = Fixtures.nemotronCacheDir()
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("encoder").path) else {
            print("SKIP nemotron-compute-compare: models not installed at \(dir.path)")
            return 0
        }
        guard FileManager.default.fileExists(atPath: Fixtures.sampleURL.path) else {
            print("SKIP nemotron-compute-compare: sample_corpus/sample.wav not found (run from the repository root)")
            return 0
        }
        let passes: [(String, MLComputeUnits)] = [
            ("cpuOnly", .cpuOnly),
            ("cpuAndGPU", .cpuAndGPU),
            ("cpuAndNeuralEngine", .cpuAndNeuralEngine)
        ]
        var results: [Result] = []
        var failures: Int32 = 0
        for (label, units) in passes {
            do {
                results.append(try await measure(label: label, units: units, dir: dir))
            } catch {
                failures += 1
                print("FAIL \(label): \(error.localizedDescription)")
            }
        }
        if let baseline = results.first(where: { $0.label == "cpuAndNeuralEngine" }) {
            for result in results where result.label != baseline.label {
                let distance = editDistance(result.words, baseline.words)
                print("DIFF \(result.label) vs cpuAndNeuralEngine: \(distance) word edits over \(baseline.words.count) words")
            }
        }
        return failures == 0 ? 0 : 1
    }

    @MainActor
    private static func measure(label: String, units: MLComputeUnits, dir: URL) async throws -> Result {
        let config = MLModelConfigurationUtils.defaultConfiguration(computeUnits: units)
        let manager = StreamingNemotronAsrManager(configuration: config)

        let loadStart = Date()
        try await manager.loadModels(from: dir)
        let loadMs = Date().timeIntervalSince(loadStart) * 1000

        let buffers = try Fixtures.sampleBuffers()
        let audioSeconds = buffers.reduce(0.0) { $0 + Double($1.frameLength) / $1.format.sampleRate }
        print("COMPARE \(label) load=\(Int(loadMs))ms audio=\(String(format: "%.1f", audioSeconds))s")

        // Pass 1 includes Core ML's first-prediction cost; pass 2 is the warmed, steady state a
        // dictation after the first would see.
        var words: [String] = []
        for pass in 1...2 {
            await manager.reset()
            var callMs: [Double] = []
            for buffer in buffers {
                let start = Date()
                try await manager.appendAudio(buffer)
                try await manager.processBufferedAudio()
                callMs.append(Date().timeIntervalSince(start) * 1000)
            }
            let finishStart = Date()
            let final = try await manager.finish()
            let finishMs = Date().timeIntervalSince(finishStart) * 1000
            let processMs = callMs.reduce(0, +)
            let chunkCalls = callMs.filter { $0 >= 20 }
            let rtf = (processMs + finishMs) / 1000 / max(audioSeconds, 0.001)
            print(
                "COMPARE \(label) pass\(pass) process=\(Int(processMs))ms worstCall=\(Int(callMs.max() ?? 0))ms "
                    + "chunkCalls=\(chunkCalls.map { String(Int($0)) }.joined(separator: "/"))ms "
                    + "finish=\(Int(finishMs))ms rtf=\(String(format: "%.3f", rtf)) final=\(Fixtures.describe(final))"
            )
            words = final.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        }
        return Result(label: label, words: words)
    }

    private static func editDistance(_ lhs: [String], _ rhs: [String]) -> Int {
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }
        var previous = Array(0...rhs.count)
        for (i, left) in lhs.enumerated() {
            var current = [i + 1] + Array(repeating: 0, count: rhs.count)
            for (j, right) in rhs.enumerated() {
                current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + (left == right ? 0 : 1))
            }
            previous = current
        }
        return previous[rhs.count]
    }
}
