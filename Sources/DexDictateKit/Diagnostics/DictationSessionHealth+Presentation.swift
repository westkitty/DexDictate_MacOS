import Foundation

public extension DictationSessionHealth {
    var title: String {
        switch stage {
        case .idle: return "Session health"
        case .triggerAccepted: return "Trigger accepted"
        case .openingInput: return "Opening microphone"
        case .listening: return "Listening"
        case .audioReceived: return "Audio received"
        case .captured: return "Audio captured"
        case .preparingAudio: return "Preparing audio locally"
        case .transcribing: return "Final transcription"
        case .retryingAccuracy: return "Retrying locally"
        case .finalizing: return "Finalizing dictation"
        case .completed: return "Dictation complete"
        case .noSpeech: return "No speech detected"
        case .captureRejected: return "Capture needs attention"
        case .inputFailed: return "Microphone unavailable"
        case .permissionDenied: return "Microphone permission required"
        case .cancelled: return "Dictation cancelled"
        case .routeRecovered: return "Input recovered"
        case .routeFallback: return "Using fallback input"
        case .routeFailed: return "Input recovery failed"
        }
    }

    var detail: String {
        if stage == .routeFallback {
            return "DexDictate used its own fallback input. Your macOS defaults were not changed."
        }
        switch recommendation {
        case .none:
            switch stage {
            case .idle: return "Local session details appear here after dictation starts."
            case .triggerAccepted: return "Waiting for the microphone to open."
            case .openingInput: return "DexDictate is opening the selected input."
            case .listening: return "Speak normally; final text remains local and authoritative."
            case .audioReceived: return "Audio is reaching DexDictate."
            case .captured: return "Capture was accepted for local preparation."
            case .preparingAudio: return "Resampling and validation are happening locally."
            case .transcribing: return "Your final local transcription is in progress."
            case .retryingAccuracy: return "Running one local accuracy retry; it cannot paste twice."
            case .finalizing: return "Preparing the final result for the existing output path."
            case .completed: return "The existing history and output paths handled the final result."
            case .noSpeech: return "The recorder completed, but no usable speech was found."
            case .cancelled: return "The trigger ended before a usable recording began."
            case .routeRecovered: return "The selected input recovered without changing macOS defaults."
            case .routeFallback: return "DexDictate used its own fallback input; macOS defaults were not changed."
            case .routeFailed: return "The active input could not recover."
            case .captureRejected, .inputFailed, .permissionDenied: return "A local recovery step is available below."
            }
        case .holdAndSpeakLonger:
            return "Hold the trigger and speak a little longer before releasing it."
        case .checkMicrophone:
            return "Check that the microphone is available and permitted, then try again."
        case .openMicrophoneSettings:
            return "Enable microphone access for DexDictate in System Settings, then try again."
        case .checkInputSelection:
            return "Check the selected input in Settings, then try again. DexDictate does not change macOS defaults."
        case .retryDictation:
            return "Try the dictation again; no text was sent to an output target."
        case .inspectRoute:
            return "Check the active input route, then start a new dictation."
        case .reviewDelivery:
            return "The final text remains in History. Copy it from there or retry delivery in the intended field."
        }
    }

    var accessibilitySummary: String {
        let duration = durationMilliseconds > 0 ? ", capture duration \(durationMilliseconds) milliseconds" : ""
        let audio = firstBufferReceived ? ", audio received" : ""
        return "\(title). \(detail)\(duration)\(audio). \(qualityAccessibilitySummary). \(silenceAccessibilitySummary). \(commandAccessibilitySummary). \(accuracyRetryAccessibilitySummary). \(mediaAccessibilitySummary). \(previewAccessibilitySummary). \(deliveryAccessibilitySummary)"
    }

    var qualityLabel: String {
        switch quality {
        case .unknown: return "Not assessed"
        case .healthy: return "Healthy"
        case .noAudio: return "No audio"
        case .tooShort: return "Too short"
        case .invalidRate: return "Invalid rate"
        case .nonFinite: return "Invalid samples"
        case .silent: return "Near silent"
        case .capped: return "Capture capped"
        }
    }

    var formattedDuration: String {
        guard durationMilliseconds > 0 else { return "—" }
        if durationMilliseconds < 1_000 { return "\(durationMilliseconds) ms" }
        let seconds = Double(durationMilliseconds) / 1_000.0
        return String(format: seconds < 10 ? "%.1f s" : "%.0f s", seconds)
    }

    var isReadyForPersistence: Bool {
        deliveryState != .pendingVerification
    }

    var diagnosticCode: String {
        if stage == .permissionDenied { return "INPUT-PERMISSION" }
        if stage == .inputFailed { return "INPUT-OPEN" }
        if stage == .routeFailed { return "ROUTE-FAILED" }
        if stage == .routeFallback { return "ROUTE-FALLBACK" }
        if stage == .noSpeech { return "NO-SPEECH" }
        if stage == .cancelled { return "CAPTURE-CANCELLED" }
        if stage == .captureRejected {
            switch quality {
            case .noAudio: return "CAPTURE-NO-AUDIO"
            case .tooShort: return "CAPTURE-TOO-SHORT"
            case .invalidRate: return "CAPTURE-RATE"
            case .nonFinite: return "CAPTURE-NONFINITE"
            default: return "CAPTURE-REJECTED"
            }
        }
        switch deliveryState {
        case .blocked: return "DELIVERY-BLOCKED"
        case .failed: return "DELIVERY-FAILED"
        case .requestedUnverified: return "DELIVERY-UNVERIFIED"
        default: return stage == .completed ? "OK" : "IN-PROGRESS"
        }
    }

    var diagnosticSummary: String {
        var fields = [
            "DexDictate Session Health",
            "code=\(diagnosticCode)",
            "stage=\(stage.rawValue)",
            "quality=\(quality.rawValue)",
            "duration=\(formattedDuration)",
            "firstBuffer=\(firstBufferReceived)",
            "silence=\(silenceState.rawValue)",
            "command=\(commandState.rawValue)",
            "accuracyRetry=\(accuracyRetryState.rawValue)",
            "media=\(mediaState.rawValue)",
            "preview=\(previewState.rawValue)",
            "delivery=\(deliveryState.rawValue)"
        ]
        if let startedAt { fields.append("startedAt=\(Self.iso8601.string(from: startedAt))") }
        if let terminalAt { fields.append("terminalAt=\(Self.iso8601.string(from: terminalAt))") }
        return fields.joined(separator: "\n")
    }

    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private var qualityAccessibilitySummary: String {
        "Capture quality: \(qualityLabel)"
    }

    private var silenceAccessibilitySummary: String {
        switch silenceState {
        case .notApplicable: return "Silence auto-stop is not active"
        case .armed: return "Silence auto-stop is armed"
        case .autoStopped: return "Dictation stopped after the configured silence interval"
        }
    }

    private var commandAccessibilitySummary: String {
        switch commandState {
        case .notChecked: return "No command precheck ran"
        case .checking: return "Local command precheck is running"
        case .recognized: return "A local command was recognized"
        case .fellThrough: return "Command precheck fell through to final dictation"
        case .failed: return "Command precheck failed; final dictation continued"
        }
    }

    private var accuracyRetryAccessibilitySummary: String {
        switch accuracyRetryState {
        case .notRequested: return "No accuracy retry was requested"
        case .running: return "A local accuracy retry is running"
        case .succeeded: return "The local accuracy retry produced the final result"
        case .originalPreserved: return "Accuracy retry produced no usable replacement; the original result was preserved"
        case .failed: return "Accuracy retry could not run; the existing result was left intact"
        }
    }

    private var mediaAccessibilitySummary: String {
        switch mediaState {
        case .notRequested: return "Browser media was not requested to pause"
        case .pending: return "Browser media pause is pending"
        case .paused: return "Browser media was paused by DexDictate"
        case .noMedia: return "No browser media needed pausing"
        case .timedOut: return "Browser media automation timed out; dictation continued normally"
        case .unavailableOrSkipped: return "Browser media pause was unavailable or skipped"
        }
    }

    private var previewAccessibilitySummary: String {
        switch previewState {
        case .notRequested: return "No provisional preview was requested"
        case .active: return "Provisional preview is active; it cannot commit output"
        case .unavailable: return "No provisional preview provider is available"
        case .failed: return "Provisional preview failed; final dictation remains available"
        case .stopped: return "Provisional preview has stopped"
        }
    }

    private var deliveryAccessibilitySummary: String {
        switch deliveryState {
        case .notAttempted: return "No output delivery was attempted"
        case .pendingVerification: return "Output delivery is awaiting verification"
        case .savedOnly: return "Result was saved to history only"
        case .insertedVerified: return "Output insertion was verified"
        case .copiedOnly: return "Result was copied only"
        case .blocked: return "Output delivery was blocked"
        case .failed: return "Output delivery failed"
        case .requestedUnverified: return "Output was requested but could not be verified"
        }
    }}

public extension DictationSessionHealth.Stage {
    var diagnosticsLabel: String {
        switch self {
        case .idle: return "Idle"
        case .triggerAccepted: return "Trigger accepted"
        case .openingInput: return "Opening input"
        case .listening: return "Listening"
        case .audioReceived: return "Audio received"
        case .captured: return "Audio captured"
        case .preparingAudio: return "Preparing audio"
        case .transcribing: return "Final transcription"
        case .retryingAccuracy: return "Accuracy retry"
        case .finalizing: return "Finalizing"
        case .completed: return "Completed"
        case .noSpeech: return "No speech"
        case .captureRejected: return "Capture rejected"
        case .inputFailed: return "Input failed"
        case .permissionDenied: return "Microphone permission"
        case .cancelled: return "Cancelled"
        case .routeRecovered: return "Route recovered"
        case .routeFallback: return "Route fallback"
        case .routeFailed: return "Route failed"
        }
    }
}
