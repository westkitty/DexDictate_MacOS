import AppKit
import DexDictateKit
import SwiftUI

/// Read-only/session-local diagnostics surface. It owns only presentation and clipboard export;
/// dictation, provider selection, output delivery, and persistence policy remain in DexDictateKit.
struct SessionHealthDiagnosticsSection: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var engine = TranscriptionEngine.shared
    @ObservedObject private var history = TranscriptionEngine.shared.sessionHealthHistory
    @State private var copyStatus: String?

    var body: some View {
        Group {
            Text("Session Health")
                .font(.headline)

            Toggle("Keep local session-health summaries", isOn: $settings.persistSessionHealth)

            Text("Optional summaries contain only timing and outcome categories. They never contain audio, transcript text, device IDs, focused-field content, or application identity.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                diagnosticRow(label: "Current code", value: engine.sessionHealth.diagnosticCode)
                diagnosticRow(label: "Capture quality", value: engine.sessionHealth.qualityLabel)
                diagnosticRow(label: "Duration", value: engine.sessionHealth.formattedDuration)
                HStack {
                    Button("Copy Current Diagnostic") { copyCurrentDiagnostic() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Spacer()
                    if let copyStatus {
                        Text(copyStatus)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if settings.persistSessionHealth {
                savedSummaries
            }
        }
    }

    @ViewBuilder
    private var savedSummaries: some View {
        if history.entries.isEmpty {
            Text("No local session summaries yet.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else {
            ForEach(history.entries.prefix(5)) { entry in
                HStack(spacing: 6) {
                    Text(entry.stage.diagnosticsLabel)
                        .font(.caption2.weight(.medium))
                    Spacer()
                    if entry.durationMilliseconds > 0 {
                        Text("\(entry.durationMilliseconds) ms")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(entry.terminalAt ?? entry.createdAt, style: .time)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Copy Latest Saved Summary") { copyLatestSavedDiagnostic() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Spacer()
                Button("Clear Session Summaries") { history.clear() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func diagnosticRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
        }
    }

    private func copyCurrentDiagnostic() {
        copy(engine.sessionHealth.diagnosticSummary, success: "Copied metadata only")
    }

    private func copyLatestSavedDiagnostic() {
        guard let text = history.entries.first?.exportText else {
            copyStatus = "No saved summary"
            return
        }
        copy(text, success: "Copied saved metadata")
    }

    private func copy(_ text: String, success: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copyStatus = pasteboard.setString(text, forType: .string) ? success : "Copy failed"
    }

}
