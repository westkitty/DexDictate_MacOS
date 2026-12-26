import AppKit

/// One key or mouse-button event, reduced to what shortcut matching needs.
struct ShortcutPress: Equatable {
    enum Input: Equatable {
        case key(Int64)
        case mouseButton(Int64)
    }

    enum Phase {
        case down, autorepeat, released
    }

    let input: Input
    let phase: Phase
    let modifiers: UInt64

    init(input: Input, phase: Phase, modifiers: UInt64) {
        self.input = input
        self.phase = phase
        self.modifiers = modifiers
    }

    init?(type: CGEventType, event: CGEvent) {
        let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        switch type {
        case .keyDown, .keyUp:
            input = .key(event.getIntegerValueField(.keyboardEventKeycode))
            phase = type == .keyUp ? .released : (isAutorepeat ? .autorepeat : .down)
        case .otherMouseDown, .otherMouseUp:
            input = .mouseButton(event.getIntegerValueField(.mouseEventButtonNumber))
            phase = type == .otherMouseUp ? .released : .down
        default:
            return nil
        }
        modifiers = event.flags.rawValue
    }
}

public enum TranslationShortcutAction: Equatable, Sendable {
    case speak, selection, screen

    /// How the feature is named in Settings.
    var featureName: String {
        switch self {
        case .speak: return "Speak → Translate"
        case .selection: return "Highlight → English"
        case .screen: return "Window → English"
        }
    }
}

/// The user's choices, read once per event.
struct TranslationShortcuts {
    let trigger: AppSettings.UserShortcut
    /// `nil` when the feature is off or still uses ⇧ + the dictation trigger.
    let speak: AppSettings.UserShortcut?
    /// `nil` when the feature is off.
    let selection: AppSettings.UserShortcut?
    /// `nil` when the feature is off.
    var screen: AppSettings.UserShortcut?

    static func current(trigger: AppSettings.UserShortcut) -> TranslationShortcuts {
        TranslationShortcuts(
            trigger: trigger,
            speak: TranslationPreferences.isSpeakEnabled ? TranslationPreferences.speakShortcut : nil,
            selection: TranslationPreferences.isSelectionEnabled ? TranslationPreferences.selectionShortcut : nil,
            screen: TranslationPreferences.isScreenEnabled ? TranslationPreferences.screenShortcut : nil
        )
    }

    /// Translation shortcuts need exactly their own modifiers. The dictation trigger accepts
    /// extra ones, so ⌥ + Middle Mouse can translate while plain Middle Mouse still dictates.
    func action(for press: ShortcutPress) -> TranslationShortcutAction? {
        // If the user later picks the same dictation trigger, dictation keeps working.
        guard !press.matchesExactly(trigger) else { return nil }
        if let speak, press.matchesExactly(speak) { return .speak }
        if let selection, press.matchesExactly(selection) { return .selection }
        if let screen, press.matchesExactly(screen) { return .screen }
        return nil
    }
}

private extension ShortcutPress {
    func matchesExactly(_ shortcut: AppSettings.UserShortcut) -> Bool {
        guard TranslationShortcutPolicy.standardModifiers(modifiers)
                == TranslationShortcutPolicy.standardModifiers(shortcut.modifiers) else { return false }
        switch input {
        case .key(let code): return shortcut.keyCode.map(Int64.init) == code
        case .mouseButton(let button): return shortcut.mouseButton.map(Int64.init) == button
        }
    }
}

/// Follows a translation shortcut from press to release. The release is recognised even if the
/// modifier keys were let go first, so Hold to Talk always stops.
struct TranslationShortcutTracker {
    enum Outcome: Equatable {
        case notMatched, consumed
        case began(TranslationShortcutAction)
        case ended(TranslationShortcutAction)
    }

    private var active: (input: ShortcutPress.Input, action: TranslationShortcutAction)?

    mutating func handle(_ press: ShortcutPress, shortcuts: @autoclosure () -> TranslationShortcuts) -> Outcome {
        if let active, active.input == press.input, press.phase != .down {
            guard press.phase == .released else { return .consumed }
            self.active = nil
            return .ended(active.action)
        }
        guard press.phase == .down, let action = shortcuts().action(for: press) else { return .notMatched }
        active = (press.input, action)
        return .began(action)
    }
}

/// Lets a shortcut recorder see keys that DexDictate's own triggers would otherwise swallow.
/// It expires by itself and only applies while DexDictate is in front, so a recorder left open
/// can never leave dictation switched off.
@MainActor
public enum ShortcutCaptureGate {
    public static let timeLimit: TimeInterval = 15
    private static var expiresAt: Date?

    public static func open() { expiresAt = Date().addingTimeInterval(timeLimit) }
    public static func close() { expiresAt = nil }

    /// For the event tap, whose callback runs on the main run loop but isn't marked as such.
    nonisolated static var isRecordingShortcut: Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated { isOpen(isAppActive: NSApplication.shared.isActive) }
    }

    static func isOpen(now: Date = Date(), isAppActive: Bool) -> Bool {
        guard isAppActive, let expiresAt else { return false }
        return now < expiresAt
    }
}

/// Pure shortcut rules, kept out of the event tap so they can be tested.
public enum TranslationShortcutPolicy {
    private enum Key {
        static let copy: UInt16 = 0x08
        static let paste: UInt16 = 0x09
        /// F1–F20 don't type anything, so they are safe without a modifier.
        static let functionKeys: Set<UInt16> = [
            0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D,
            0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A
        ]
    }

    private static let command = CGEventFlags.maskCommand.rawValue
    private static let shift = CGEventFlags.maskShift.rawValue

    /// Keeps ⌘⌃⌥⇧ and drops left/right-key and function-key details.
    static func standardModifiers(_ modifiers: UInt64) -> UInt64 {
        modifiers & (command | shift | CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue)
    }

    /// ⇧ can only mean "translate" when it isn't already part of the dictation trigger.
    public static func triggerAlreadyUsesShift(_ trigger: AppSettings.UserShortcut) -> Bool {
        trigger.modifiers & shift != 0
    }

    /// The standard Speak → Translate shortcut: ⇧ + whatever the dictation trigger is.
    public static func shiftedTrigger(_ trigger: AppSettings.UserShortcut) -> AppSettings.UserShortcut {
        var shortcut = trigger
        shortcut.modifiers |= shift
        if !triggerAlreadyUsesShift(trigger) { shortcut.displayString = "Shift+" + trigger.displayString }
        return shortcut
    }

    /// What the dictation trigger should produce. `isEnabled` must be false once the user has
    /// chosen a separate Speak → Translate shortcut.
    static func outputMode(
        trigger: AppSettings.UserShortcut,
        heldModifiers: UInt64,
        isEnabled: Bool,
        pair: TranslationPair = TranslationPreferences.speakPair
    ) -> DictationOutputMode {
        guard isEnabled, !triggerAlreadyUsesShift(trigger), heldModifiers & shift != 0 else { return .dictate }
        return .translate(pair)
    }

    /// Why `shortcut` can't be used for `action`, in words for the user; `nil` if it can.
    public static func problem(
        with shortcut: AppSettings.UserShortcut,
        for action: TranslationShortcutAction,
        trigger: AppSettings.UserShortcut,
        taken: [TranslationShortcutAction: AppSettings.UserShortcut]
    ) -> String? {
        var candidate = shortcut
        candidate.modifiers = standardModifiers(shortcut.modifiers)

        if let button = candidate.mouseButton, button < 2 {
            return "Left and right click can't be hotkeys. Use a key, the middle button or a side button."
        }
        if isSame(candidate, trigger) {
            return "That's your dictation trigger. Choose something different."
        }
        if let other = taken.first(where: { $0.key != action && isSame(candidate, $0.value) }) {
            return "\(other.key.featureName) already uses that. Choose something different."
        }
        guard let key = candidate.keyCode else { return nil }
        if candidate.modifiers == command, key == Key.copy || key == Key.paste {
            return "DexDictate needs Copy and Paste itself. Choose something different."
        }
        if let conflict = TriggerShortcutConflictChecker.conflict(for: candidate), conflict.severity != .firesWhileTyping {
            return "\(candidate.displayString) is already used by macOS or by Undo Last Dictation. Choose something different."
        }
        if candidate.modifiers & ~shift == 0, !Key.functionKeys.contains(key) {
            return "That would go off while you type. Add Command, Control or Option, or use a function key."
        }
        return nil
    }

    private static func isSame(_ first: AppSettings.UserShortcut, _ second: AppSettings.UserShortcut) -> Bool {
        first.keyCode == second.keyCode && first.mouseButton == second.mouseButton
            && standardModifiers(first.modifiers) == standardModifiers(second.modifiers)
    }
}
