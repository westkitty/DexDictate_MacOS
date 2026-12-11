import SwiftUI
import DexDictateKit

/// Compact, read-only session explanation for the default menu-bar popover. This card receives
/// only `DictationSessionHealth` metadata; transcript and target-application content remain in
/// their existing owners.
struct DictationSessionHealthCard: View {
    @ObservedObject var engine: TranscriptionEngine
    @State private var isExpanded = false

    private var health: DictationSessionHealth { engine.sessionHealth }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: symbolName)
                        .foregroundStyle(tint)
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(health.title)
                            .font(.caption.weight(.semibold))
                        if health.durationMilliseconds > 0 {
                            Text("\(health.formattedDuration) captured locally · \(health.qualityLabel)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(health.accessibilitySummary)
            .accessibilityHint(isExpanded ? "Collapses local session health details." : "Expands local session health details.")

            if isExpanded {
                Text(health.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    healthMetric("Quality", value: health.qualityLabel)
                    healthMetric("Silence", value: silenceLabel)
                    healthMetric("Command", value: commandLabel)
                }
                HStack(spacing: 10) {
                    healthMetric("Media", value: mediaLabel)
                    healthMetric("Preview", value: previewLabel)
                    healthMetric("Delivery", value: deliveryLabel)
                }
                healthMetric("Accuracy retry", value: accuracyRetryLabel)

                Text("Local metadata only — no audio or transcript is stored here.")
                    .font(.caption2)
                    .foregroundStyle(.secondary.opacity(0.85))
            }
        }
        .padding(SurfaceTokens.cardPadding)
        .background(tint.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: SurfaceTokens.cornerRadius))
        .padding(.horizontal)
    }

    private var symbolName: String {
        switch health.stage {
        case .idle: return "waveform"
        case .triggerAccepted, .openingInput: return "mic.badge.plus"
        case .listening, .audioReceived: return "waveform.circle.fill"
        case .captured, .preparingAudio: return "waveform.badge.magnifyingglass"
        case .transcribing, .retryingAccuracy, .finalizing: return "waveform.path.ecg"
        case .completed: return "checkmark.circle.fill"
        case .noSpeech, .captureRejected, .inputFailed, .permissionDenied, .routeFailed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        case .routeRecovered, .routeFallback: return "arrow.triangle.2.circlepath.circle"
        }
    }

    private var tint: Color {
        switch health.stage {
        case .completed, .routeRecovered: return .green
        case .noSpeech, .captureRejected, .inputFailed, .permissionDenied, .routeFallback, .routeFailed: return .orange
        case .idle, .cancelled: return .secondary
        default: return .accentColor
        }
    }

    private func healthMetric(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var silenceLabel: String {
        switch health.silenceState {
        case .notApplicable: return "Off"
        case .armed: return "Armed"
        case .autoStopped: return "Auto-stopped"
        }
    }

    private var commandLabel: String {
        switch health.commandState {
        case .notChecked: return "Not checked"
        case .checking: return "Checking"
        case .recognized: return "Command"
        case .fellThrough: return "Dictation"
        case .failed: return "Fallback"
        }
    }

    private var accuracyRetryLabel: String {
        switch health.accuracyRetryState {
        case .notRequested: return "Not requested"
        case .running: return "Running locally"
        case .succeeded: return "Succeeded"
        case .originalPreserved: return "Original preserved"
        case .failed: return "Unavailable"
        }
    }

    private var mediaLabel: String {
        switch health.mediaState {
        case .notRequested: return "Off"
        case .pending: return "Checking"
        case .paused: return "Paused"
        case .noMedia: return "None"
        case .timedOut: return "Timed out · continued"
        case .unavailableOrSkipped: return "Skipped"
        }
    }

    private var previewLabel: String {
        switch health.previewState {
        case .notRequested: return "Off"
        case .active: return "Provisional"
        case .unavailable: return "Unavailable"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        }
    }

    private var deliveryLabel: String {
        switch health.deliveryState {
        case .notAttempted: return "None"
        case .pendingVerification: return "Checking"
        case .savedOnly: return "History"
        case .insertedVerified: return "Verified"
        case .copiedOnly: return "Copied"
        case .blocked: return "Blocked"
        case .failed: return "Failed"
        case .requestedUnverified: return "Unverified"
        }
    }
}
