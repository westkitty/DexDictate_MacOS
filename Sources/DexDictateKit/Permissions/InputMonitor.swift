import Cocoa

/// Installs a system-wide Quartz event tap to intercept the user's configured trigger shortcut.
///
/// `InputMonitor` listens for keyboard and mouse events matching `Settings.shared.userShortcut`
/// and dispatches `handleTrigger(down:)` or `toggleListening()` on the engine accordingly.
///
/// The tap runs on the current run loop and must be created on the main thread.  When the
/// event tap fails (e.g. accessibility is not yet authorised), the monitor schedules a 5-second
/// automatic retry rather than entering an error state permanently.
///
/// - Important: Requires the `com.apple.security.device.input-monitoring` entitlement and
///   user approval under **System Settings › Privacy & Security › Accessibility**.
final class InputMonitor {
    /// HID key code for "Z" — see the "Undo Last Dictation" shortcut check in `start()`.
    static let undoDictationKeyCode: Int64 = 0x06
    static let undoDictationModifierMask: UInt64 =
        CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskCommand.rawValue

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    /// Pending retry work item — cancelled in stop() so a discarded InputMonitor
    /// cannot create a second event tap after a new one has already been installed.
    private var retryWorkItem: DispatchWorkItem?

    /// Weak reference to the engine; held weakly to prevent a retain cycle since the engine
    /// owns the monitor.
    private weak var engine: TranscriptionEngine?
    private let undoEligibilitySnapshot: DictationUndoEligibilitySnapshot
    /// Keeps a held or hammered ⌃⌥⌘Z from queueing one "nothing to undo" notice per event.
    private let undoUnavailableRateLimiter = UndoUnavailableNoticeRateLimiter()
    private var translationShortcuts = TranslationShortcutTracker()

    /// True after a successful `CGEvent.tapCreate`. Readable from the main actor
    /// immediately after `start()` returns to determine whether to set engine state
    /// to `.ready` or leave it as `.error` (which the async Task in start() will set).
    var isEventTapActive: Bool { eventTap != nil }

    @MainActor
    init(engine: TranscriptionEngine) {
        self.engine = engine
        self.undoEligibilitySnapshot = engine.dictationUndoManager.eligibilitySnapshot
    }

    /// Installs the Quartz event tap and registers it with the current run loop.
    ///
    /// Calling `start()` while the tap is already active is a no-op.
    func start() {
        guard eventTap == nil else { return }

        // Check accessibility — do NOT prompt here. Prompting is done once in
        // PermissionManager.requestPermissions() from .onAppear. Calling
        // AXIsProcessTrustedWithOptions(prompt:true) here causes the system dialog
        // to pop every time the menu bar is opened, which is wrong.
        let isTrusted = AXIsProcessTrusted()
        Safety.log("InputMonitor.start() — AXIsProcessTrusted=\(isTrusted)", category: .input)

        if !isTrusted {
            Safety.log("WARNING: Accessibility not granted — event tap will likely fail. Grant in System Settings > Privacy > Accessibility.", category: .permissions)
            MainActorDispatch.async { [weak self] in
                self?.engine?.statusText = "Waiting for Accessibility Permission..."
            }
        }

        // Monitor for both Mouse (Other) and Keyboard events to support custom shortcuts
        let mask = (1 << CGEventType.otherMouseDown.rawValue) |
                   (1 << CGEventType.otherMouseUp.rawValue) |
                   (1 << CGEventType.keyDown.rawValue) |
                   (1 << CGEventType.keyUp.rawValue) |
                   (1 << CGEventType.flagsChanged.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { proxy, type, event, refcon in
                // Unsafe pointer dance to get self back
                guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<InputMonitor>.fromOpaque(refcon).takeUnretainedValue()

                // Handle Tap Disabled events to re-enable
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    Safety.log("Event Tap disabled by system (\(type == .tapDisabledByTimeout ? "Timeout" : "User Input")) — re-enabling", category: .input)
                    if let tap = monitor.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }

                // The user is recording a new shortcut: let the recorder see everything.
                if ShortcutCaptureGate.isRecordingShortcut {
                    return Unmanaged.passUnretained(event)
                }

                let undoDisposition = UndoShortcutEventPolicy.handle(
                    input: UndoShortcutEventInput(
                        type: type,
                        keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                        modifiers: event.flags.rawValue,
                        isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                    ),
                    claimEligibility: monitor.undoEligibilitySnapshot.claimIfEligible,
                    requestUndo: {
                        MainActorDispatch.async { [weak monitor] in
                            monitor?.engine?.undoLastDictation(invocation: .globalShortcut)
                        }
                    },
                    notifyUnavailable: monitor.scheduleUndoUnavailableNotice
                )
                switch undoDisposition {
                case .consume:
                    return nil
                case .passThrough:
                    return Unmanaged.passUnretained(event)
                case .notMatched:
                    break
                }

                let shortcut = AppSettings.shared.userShortcut
                if monitor.handledTranslationShortcut(type: type, event: event, trigger: shortcut) { return nil }
                var match = false
                var isDown = false

                // 1. Mouse Trigger
                if let requiredButton = shortcut.mouseButton {
                    if type == .otherMouseDown || type == .otherMouseUp {
                        let btnNum = event.getIntegerValueField(.mouseEventButtonNumber)
                        if btnNum == requiredButton {
                            let flags = event.flags
                            if !TriggerShortcutConflictChecker.modifiersMatch(
                                required: shortcut.modifiers,
                                held: flags.rawValue
                            ) {
                                return Unmanaged.passUnretained(event)
                            }
                            match = true
                            isDown = (type == .otherMouseDown)
                        }
                    }
                }

                // 2. Keyboard Trigger
                else if let requiredKey = shortcut.keyCode {
                    if type == .keyDown || type == .keyUp {
                        let key = event.getIntegerValueField(.keyboardEventKeycode)
                        if key == Int64(requiredKey) {
                            let flags = event.flags
                            if TriggerShortcutConflictChecker.modifiersMatch(
                                required: shortcut.modifiers,
                                held: flags.rawValue
                            ) {
                                match = true
                                isDown = (type == .keyDown)
                            }
                        }
                    }
                }

                if match {
                    let mode = AppSettings.shared.triggerMode
                    let triggerIsDown = isDown
                    let outputMode = TranslationShortcutPolicy.outputMode(
                        trigger: shortcut,
                        heldModifiers: event.flags.rawValue,
                        isEnabled: TranslationPreferences.isSpeakEnabled && TranslationPreferences.speakShortcut == nil
                    )
                    Safety.log("Trigger matched — mode=\(mode) isDown=\(isDown)", category: .input)

                    if mode == .holdToTalk {
                        MainActorDispatch.async {
                            monitor.engine?.handleTrigger(down: triggerIsDown, mode: outputMode)
                        }
                        return nil // Consume event
                    } else if mode == .toggle {
                        if triggerIsDown {
                            MainActorDispatch.async {
                                monitor.engine?.toggleListening(mode: outputMode)
                            }
                        }
                        return nil // Consume event
                    }
                }

                return Unmanaged.passUnretained(event)
            },
            userInfo: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        ) else {
            Safety.log("CRITICAL: CGEvent.tapCreate failed — accessibility permission required", category: .permissions)
            MainActorDispatch.async { [weak self] in
                self?.engine?.handleInputMonitorFailure()
            }

            // Automatic retry after 5 seconds if permission granted.
            // Stored as a cancellable work item so stop() can cancel it — otherwise
            // a replaced InputMonitor would fire its retry and create a duplicate tap.
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                if AXIsProcessTrusted() && self.eventTap == nil {
                    Safety.log("Retrying event tap creation...", category: .input)
                    self.start()
                }
            }
            retryWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
            return
        }

        Safety.log("Event tap created successfully", category: .input)
        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// Called from the Quartz tap callback when ⌃⌥⌘Z arrives with nothing reversible armed.
    /// The rate-limit check is a lock-protected timestamp compare, so the callback itself
    /// stays synchronous and non-blocking; only the feedback hops to the main actor.
    private func scheduleUndoUnavailableNotice() {
        guard undoUnavailableRateLimiter.shouldNotify() else { return }
        MainActorDispatch.async { [weak self] in
            self?.engine?.reportUndoUnavailableForShortcut()
        }
    }

    /// Handles the user's own translation shortcuts. Returns `true` when the event was used.
    private func handledTranslationShortcut(
        type: CGEventType,
        event: CGEvent,
        trigger: AppSettings.UserShortcut
    ) -> Bool {
        guard let press = ShortcutPress(type: type, event: event) else { return false }
        let outcome = translationShortcuts.handle(press, shortcuts: .current(trigger: trigger))
        let isHoldToTalk = AppSettings.shared.triggerMode == .holdToTalk

        switch outcome {
        case .notMatched:
            return false
        case .began(.selection):
            Task { @MainActor in await SelectionTranslationController.shared.translateSelection() }
        case .began(.screen):
            MainActorAction.run { TranslationService.shared.toggleScreen?() }
        case .began(.speak):
            MainActorDispatch.async { [weak self] in
                if isHoldToTalk {
                    self?.engine?.handleTrigger(down: true, mode: .translate(TranslationPreferences.speakPair))
                } else {
                    self?.engine?.toggleListening(mode: .translate(TranslationPreferences.speakPair))
                }
            }
        case .ended(.speak) where isHoldToTalk:
            MainActorDispatch.async { [weak self] in self?.engine?.handleTrigger(down: false) }
        case .consumed, .ended:
            break
        }
        return true
    }

    /// Disables the event tap and removes its run loop source.
    ///
    /// Also cancels any pending retry work item so a replaced InputMonitor cannot
    /// create a duplicate event tap after `setupInputMonitor()` has already built a new one.
    ///
    /// Calling `stop()` when the tap is not active is a no-op.
    func stop() {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        guard let runLoopSource = runLoopSource, let eventTap = eventTap else { return }
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: false)
        // Without this, the Mach port itself is never released — just disabled and dropped
        // from our side. `setupInputMonitor()`/`retryInputMonitor()` (TranscriptionEngine)
        // tear down and recreate InputMonitor on every accessibility-permission-recovery
        // cycle, so this was a real, repeatable leak, not a one-time cost. Matches the same
        // call `OnboardingValidation`'s throwaway probe tap already makes.
        CFMachPortInvalidate(eventTap)
        self.runLoopSource = nil
        self.eventTap = nil
    }

}
