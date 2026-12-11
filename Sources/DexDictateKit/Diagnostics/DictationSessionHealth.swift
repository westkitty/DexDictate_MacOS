import Foundation

/// Metadata-only explanation of one dictation session. It deliberately excludes transcript,
/// audio, device UID, focused-field, and application-identifying data so it can be rendered in
/// the menu-bar app without becoming another speech or output pipeline.
public struct DictationSessionHealth: Equatable {
    public enum Stage: String, CaseIterable, Codable, Equatable {
        case idle
        case triggerAccepted
        case openingInput
        case listening
        case audioReceived
        case captured
        case preparingAudio
        case transcribing
        case retryingAccuracy
        case finalizing
        case completed
        case noSpeech
        case captureRejected
        case inputFailed
        case permissionDenied
        case cancelled
        case routeRecovered
        case routeFallback
        case routeFailed
    }

    public enum CaptureQuality: String, Codable, Equatable {
        case unknown
        case healthy
        case noAudio
        case tooShort
        case invalidRate
        case nonFinite
        case silent
        case capped
    }

    public enum Recommendation: String, Codable, Equatable {
        case none
        case holdAndSpeakLonger
        case checkMicrophone
        case openMicrophoneSettings
        case checkInputSelection
        case retryDictation
        case inspectRoute
        case reviewDelivery
    }

    public enum MediaState: String, Codable, Equatable {
        case notRequested
        case pending
        case paused
        case noMedia
        case timedOut
        case unavailableOrSkipped
    }

    public enum PreviewState: String, Codable, Equatable {
        case notRequested
        case active
        case unavailable
        case failed
        case stopped
    }

    public enum DeliveryState: String, Codable, Equatable {
        case notAttempted
        case pendingVerification
        case savedOnly
        case insertedVerified
        case copiedOnly
        case blocked
        case failed
        case requestedUnverified
    }

    public enum SilenceState: String, Codable, Equatable {
        case notApplicable
        case armed
        case autoStopped
    }

    public enum CommandState: String, Codable, Equatable {
        case notChecked
        case checking
        case recognized
        case fellThrough
        case failed
    }

    public enum AccuracyRetryState: String, Codable, Equatable {
        case notRequested
        case running
        case succeeded
        case originalPreserved
        case failed
    }

    public internal(set) var stage: Stage
    public internal(set) var quality: CaptureQuality
    public internal(set) var recommendation: Recommendation
    public internal(set) var durationMilliseconds: Int
    public internal(set) var firstBufferReceived: Bool
    public internal(set) var mediaState: MediaState
    public internal(set) var previewState: PreviewState
    public internal(set) var deliveryState: DeliveryState
    public internal(set) var silenceState: SilenceState
    public internal(set) var commandState: CommandState
    public internal(set) var accuracyRetryState: AccuracyRetryState
    public internal(set) var startedAt: Date?
    public internal(set) var firstBufferAt: Date?
    public internal(set) var stoppedAt: Date?
    public internal(set) var terminalAt: Date?
    public internal(set) var updatedAt: Date

    var sessionID: UUID?

    public static let idle = DictationSessionHealth(
        stage: .idle,
        quality: .unknown,
        recommendation: .none,
        durationMilliseconds: 0,
        firstBufferReceived: false,
        mediaState: .notRequested,
        previewState: .notRequested,
        deliveryState: .notAttempted,
        silenceState: .notApplicable,
        commandState: .notChecked,
        accuracyRetryState: .notRequested,
        startedAt: nil,
        firstBufferAt: nil,
        stoppedAt: nil,
        terminalAt: nil,
        updatedAt: .distantPast,
        sessionID: nil
    )

    private init(
        stage: Stage,
        quality: CaptureQuality,
        recommendation: Recommendation,
        durationMilliseconds: Int,
        firstBufferReceived: Bool,
        mediaState: MediaState,
        previewState: PreviewState,
        deliveryState: DeliveryState,
        silenceState: SilenceState,
        commandState: CommandState,
        accuracyRetryState: AccuracyRetryState,
        startedAt: Date?,
        firstBufferAt: Date?,
        stoppedAt: Date?,
        terminalAt: Date?,
        updatedAt: Date,
        sessionID: UUID?
    ) {
        self.stage = stage
        self.quality = quality
        self.recommendation = recommendation
        self.durationMilliseconds = durationMilliseconds
        self.firstBufferReceived = firstBufferReceived
        self.mediaState = mediaState
        self.previewState = previewState
        self.deliveryState = deliveryState
        self.silenceState = silenceState
        self.commandState = commandState
        self.accuracyRetryState = accuracyRetryState
        self.startedAt = startedAt
        self.firstBufferAt = firstBufferAt
        self.stoppedAt = stoppedAt
        self.terminalAt = terminalAt
        self.updatedAt = updatedAt
        self.sessionID = sessionID
    }

}
