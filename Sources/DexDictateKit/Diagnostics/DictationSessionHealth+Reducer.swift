import Foundation

extension DictationSessionHealth {
    public mutating func begin(sessionID: UUID, at date: Date = Date()) {
        self.sessionID = sessionID
        stage = .triggerAccepted
        quality = .unknown
        recommendation = .none
        durationMilliseconds = 0
        firstBufferReceived = false
        mediaState = .notRequested
        previewState = .notRequested
        deliveryState = .notAttempted
        silenceState = .notApplicable
        commandState = .notChecked
        accuracyRetryState = .notRequested
        startedAt = date
        firstBufferAt = nil
        stoppedAt = nil
        terminalAt = nil
        updatedAt = date
    }

    public mutating func markOpeningInput(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .openingInput
        updatedAt = date
    }

    public mutating func markListening(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .listening
        updatedAt = date
    }

    public mutating func markFirstBuffer(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID), !firstBufferReceived else { return }
        firstBufferReceived = true
        firstBufferAt = date
        stage = .audioReceived
        updatedAt = date
    }

    mutating func markMediaPending(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        mediaState = .pending
        updatedAt = date
    }

    mutating func markMediaResult(
        pausedCount: Int?,
        didTimeout: Bool = false,
        for sessionID: UUID,
        at date: Date = Date()
    ) {
        guard owns(sessionID) else { return }
        if didTimeout {
            mediaState = .timedOut
            updatedAt = date
            return
        }
        guard let pausedCount else {
            mediaState = .unavailableOrSkipped
            updatedAt = date
            return
        }
        mediaState = pausedCount > 0 ? .paused : .noMedia
        updatedAt = date
    }

    mutating func markPreview(_ state: PreviewState, for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        previewState = state
        updatedAt = date
    }

    mutating func markDelivery(_ state: DeliveryState, for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        deliveryState = state
        updatedAt = date
        switch state {
        case .blocked, .failed, .requestedUnverified:
            recommendation = .reviewDelivery
        case .notAttempted, .pendingVerification, .savedOnly, .insertedVerified, .copiedOnly:
            break
        }
    }

    mutating func markCapture(
        sampleCount: Int,
        sampleRate: Double,
        rejection: TranscriptionInputValidation?,
        for sessionID: UUID,
        at date: Date = Date()
    ) {
        guard owns(sessionID) else { return }
        durationMilliseconds = Self.durationMilliseconds(sampleCount: sampleCount, sampleRate: sampleRate)
        updatedAt = date
        guard let rejection else {
            quality = .healthy
            stage = .captured
            recommendation = .none
            return
        }
        stage = .captureRejected
        switch rejection {
        case .noAudio:
            quality = sampleRate.isFinite && sampleRate > 0 ? .noAudio : .invalidRate
            recommendation = .checkMicrophone
        case .tooShort:
            quality = .tooShort
            recommendation = .holdAndSpeakLonger
        case .nonFiniteSamples:
            quality = .nonFinite
            recommendation = .retryDictation
        }
        if stage == .captureRejected {
            terminalAt = date
        }
    }

    mutating func markQuality(_ quality: CaptureQuality, for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        self.quality = quality
        updatedAt = date
    }

    public mutating func markStopped(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        if stoppedAt == nil { stoppedAt = date }
        updatedAt = date
    }

    public mutating func markSilenceArmed(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        silenceState = .armed
        updatedAt = date
    }

    public mutating func markSilenceAutoStopped(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        silenceState = .autoStopped
        stoppedAt = date
        updatedAt = date
    }

    public mutating func markCommandState(_ state: CommandState, for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        commandState = state
        updatedAt = date
    }

    public mutating func markAccuracyRetry(
        _ state: AccuracyRetryState,
        for sessionID: UUID,
        at date: Date = Date()
    ) {
        guard owns(sessionID) else { return }
        accuracyRetryState = state
        updatedAt = date
    }

    public mutating func markPermissionDenied(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .permissionDenied
        recommendation = .openMicrophoneSettings
        terminalAt = date
        updatedAt = date
    }

    public mutating func markPreparing(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .preparingAudio
        updatedAt = date
    }

    public mutating func markTranscribing(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .transcribing
        updatedAt = date
    }

    public mutating func markRetryingAccuracy(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .retryingAccuracy
        updatedAt = date
    }

    public mutating func markFinalizing(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .finalizing
        updatedAt = date
    }

    public mutating func markCompleted(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .completed
        switch deliveryState {
        case .blocked, .failed, .requestedUnverified:
            recommendation = .reviewDelivery
        default:
            recommendation = .none
        }
        terminalAt = date
        updatedAt = date
    }

    public mutating func markNoSpeech(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .noSpeech
        recommendation = .retryDictation
        terminalAt = date
        updatedAt = date
    }

    public mutating func markInputFailed(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .inputFailed
        recommendation = .checkMicrophone
        terminalAt = date
        updatedAt = date
    }

    public mutating func markCancelled(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .cancelled
        recommendation = .retryDictation
        terminalAt = date
        updatedAt = date
    }

    public mutating func markRouteRecovered(
        usedFallback: Bool,
        for sessionID: UUID,
        at date: Date = Date()
    ) {
        guard owns(sessionID) else { return }
        stage = usedFallback ? .routeFallback : .routeRecovered
        recommendation = usedFallback ? .checkInputSelection : .none
        updatedAt = date
    }

    public mutating func markRouteFailed(for sessionID: UUID, at date: Date = Date()) {
        guard owns(sessionID) else { return }
        stage = .routeFailed
        recommendation = .inspectRoute
        terminalAt = date
        updatedAt = date
    }

    static func durationMilliseconds(sampleCount: Int, sampleRate: Double) -> Int {
        guard sampleCount > 0, sampleRate.isFinite, sampleRate > 0 else { return 0 }
        return Int((Double(sampleCount) / sampleRate * 1_000).rounded(.down))
    }

    private func owns(_ candidate: UUID) -> Bool {
        sessionID == candidate
    }

}
