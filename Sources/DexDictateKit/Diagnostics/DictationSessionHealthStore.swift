import Combine
import Foundation

/// A serializable, content-free terminal session record. This is intentionally a projection of
/// health metadata rather than a general diagnostic event so persistence cannot accidentally
/// become a transcript or audio archive.
public struct DictationSessionHealthSummary: Codable, Equatable, Identifiable {
    public let id: UUID
    public let stage: DictationSessionHealth.Stage
    public let quality: DictationSessionHealth.CaptureQuality
    public let recommendation: DictationSessionHealth.Recommendation
    public let durationMilliseconds: Int
    public let firstBufferReceived: Bool
    public let mediaState: DictationSessionHealth.MediaState
    public let previewState: DictationSessionHealth.PreviewState
    public let deliveryState: DictationSessionHealth.DeliveryState
    public let silenceState: DictationSessionHealth.SilenceState
    public let commandState: DictationSessionHealth.CommandState
    public let accuracyRetryState: DictationSessionHealth.AccuracyRetryState
    public let startedAt: Date?
    public let firstBufferAt: Date?
    public let stoppedAt: Date?
    public let terminalAt: Date?
    public let diagnosticCode: String
    public let createdAt: Date

    public init(health: DictationSessionHealth, id: UUID = UUID(), createdAt: Date = Date()) {
        self.id = id
        stage = health.stage
        quality = health.quality
        recommendation = health.recommendation
        durationMilliseconds = health.durationMilliseconds
        firstBufferReceived = health.firstBufferReceived
        mediaState = health.mediaState
        previewState = health.previewState
        deliveryState = health.deliveryState
        silenceState = health.silenceState
        commandState = health.commandState
        accuracyRetryState = health.accuracyRetryState
        startedAt = health.startedAt
        firstBufferAt = health.firstBufferAt
        stoppedAt = health.stoppedAt
        terminalAt = health.terminalAt
        diagnosticCode = health.diagnosticCode
        self.createdAt = createdAt
    }

    public var exportText: String {
        [
            "DexDictate Session Health",
            "code=\(diagnosticCode)",
            "stage=\(stage.rawValue)",
            "quality=\(quality.rawValue)",
            "durationMs=\(durationMilliseconds)",
            "firstBuffer=\(firstBufferReceived)",
            "silence=\(silenceState.rawValue)",
            "command=\(commandState.rawValue)",
            "accuracyRetry=\(accuracyRetryState.rawValue)",
            "media=\(mediaState.rawValue)",
            "preview=\(previewState.rawValue)",
            "delivery=\(deliveryState.rawValue)",
            "createdAt=\(ISO8601DateFormatter().string(from: createdAt))"
        ].joined(separator: "\n")
    }
}

struct DictationSessionHealthStore {
    let fileURL: URL
    let maximumEntries: Int

    init(fileURL: URL, maximumEntries: Int = 20) {
        self.fileURL = fileURL
        self.maximumEntries = max(1, maximumEntries)
    }

    func load() -> [DictationSessionHealthSummary] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        guard let data = try? Data(contentsOf: fileURL),
              let entries = try? JSONDecoder().decode([DictationSessionHealthSummary].self, from: data) else {
            quarantineCorruptStore()
            return []
        }
        return Array(entries.prefix(maximumEntries))
    }

    private func quarantineCorruptStore() {
        let formatter = ISO8601DateFormatter()
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let quarantineURL = fileURL.deletingPathExtension()
            .appendingPathExtension("corrupt-\(stamp).json")
        do {
            try FileManager.default.moveItem(at: fileURL, to: quarantineURL)
            Safety.log("Session health history was unreadable and quarantined locally.", category: .general)
        } catch {
            Safety.log("Session health history was unreadable; quarantine failed: \(error.localizedDescription)", category: .general)
        }
    }

    func save(_ entries: [DictationSessionHealthSummary]) {
        let bounded = Array(entries.prefix(maximumEntries))
        guard let data = try? JSONEncoder().encode(bounded) else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Safety.log("Session health history could not be saved: \(error.localizedDescription)", category: .general)
        }
    }

    func clear() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            Safety.log("Session health history could not be cleared: \(error.localizedDescription)", category: .general)
        }
    }
}

@MainActor
public final class DictationSessionHealthHistory: ObservableObject {
    @Published public private(set) var entries: [DictationSessionHealthSummary]

    private let store: DictationSessionHealthStore

    public init() {
        let resolvedStore = Self.defaultStore()
        self.store = resolvedStore
        entries = resolvedStore.load()
    }

    init(store: DictationSessionHealthStore) {
        self.store = store
        entries = store.load()
    }

    public func record(_ health: DictationSessionHealth) {
        let summary = DictationSessionHealthSummary(health: health)
        entries.insert(summary, at: 0)
        if entries.count > store.maximumEntries {
            entries.removeLast(entries.count - store.maximumEntries)
        }
        store.save(entries)
    }

    public func clear() {
        entries = []
        store.clear()
    }

    private static func defaultStore() -> DictationSessionHealthStore {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return DictationSessionHealthStore(
            fileURL: directory
                .appendingPathComponent("DexDictate", isDirectory: true)
                .appendingPathComponent("session-health-v1.json")
        )
    }
}
