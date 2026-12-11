import CoreML
import FluidAudio
import Foundation

/// `LiveProviderProbe --nemotron-load-timing`
///
/// Diagnostic only (PERF-001). Loads each compiled Nemotron model on its own and prints how long
/// `MLModel.load` takes, so a slow load can be pinned to one model and one compute-unit setting.
/// Uses the same `MLModelConfiguration` FluidAudio builds for Nemotron. Prints file names, sizes
/// and timings only; no audio is processed.
///
/// Order: each model twice with `.cpuAndNeuralEngine` (FluidAudio's Nemotron default; the second
/// load shows whether the system reuses its compiled Neural Engine program within one process),
/// then once with `.cpuOnly` and once with `.cpuAndGPU` for comparison.
enum NemotronLoadTiming {
    static func run() async -> Int32 {
        let dir = Fixtures.nemotronCacheDir()
        guard FileManager.default.fileExists(atPath: dir.path) else {
            print("SKIP nemotron-load-timing: models not installed at \(dir.path)")
            return 0
        }
        let models = compiledModels(in: dir)
        guard !models.isEmpty else {
            print("FAIL nemotron-load-timing: no .mlmodelc found under \(dir.path)")
            return 1
        }

        let mem = ProcessInfo.processInfo.physicalMemory / 1_048_576
        print("== Nemotron load timing: \(models.count) models, physical memory \(mem) MiB")
        for url in models {
            print("   model \(relative(url, to: dir)) \(sizeMiB(url)) MiB")
        }

        let passes: [(String, MLComputeUnits)] = [
            ("cpuAndNeuralEngine#1", .cpuAndNeuralEngine),
            ("cpuAndNeuralEngine#2", .cpuAndNeuralEngine),
            ("cpuOnly", .cpuOnly),
            ("cpuAndGPU", .cpuAndGPU),
        ]
        var failures: Int32 = 0
        for (label, units) in passes {
            var total = 0.0
            for url in models {
                let config = MLModelConfigurationUtils.defaultConfiguration(computeUnits: units)
                let start = Date()
                do {
                    let model = try await MLModel.load(contentsOf: url, configuration: config)
                    let ms = Date().timeIntervalSince(start) * 1000
                    total += ms
                    print("TIME \(label) \(relative(url, to: dir)) \(Int(ms)) ms")
                    _ = model
                } catch {
                    failures += 1
                    print("FAIL \(label) \(relative(url, to: dir)): \(error.localizedDescription)")
                }
            }
            print("TOTAL \(label) \(Int(total)) ms")
        }
        return failures == 0 ? 0 : 1
    }

    private static func compiledModels(in dir: URL) -> [URL] {
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        var found: [URL] = []
        for case let url as URL in walker where url.pathExtension == "mlmodelc" {
            found.append(url)
            walker.skipDescendants()
        }
        return found.sorted { $0.path < $1.path }
    }

    private static func relative(_ url: URL, to base: URL) -> String {
        let path = url.standardizedFileURL.path
        let prefix = base.standardizedFileURL.path + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : url.lastPathComponent
    }

    private static func sizeMiB(_ url: URL) -> Int {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var bytes = 0
        for case let file as URL in walker {
            bytes += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return bytes / 1_048_576
    }
}
