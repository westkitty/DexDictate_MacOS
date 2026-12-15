import AppKit
import ApplicationServices
import Foundation

public struct OutputTargetApplication: Equatable {
    public let bundleIdentifier: String
    public let processIdentifier: pid_t

    public init(bundleIdentifier: String, processIdentifier: pid_t) {
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
    }
}

public enum OutputTargetContext: Equatable {
    case standard
    case sensitive(reason: String)
}

public enum OutputDelivery: Equatable {
    case savedOnly
    /// Accessibility readback confirmed the target field mutation and resulting selection.
    case pastedToActiveApp
    case copiedOnly(reason: String)
    case blocked(reason: String)
    case failed(reason: String)
    /// Synthetic paste events were scheduled or posted, but macOS offers no delivery receipt.
    case requestedButUnverified
}

public extension OutputDelivery {
    /// Why this delivery left nothing exact to reverse. Shown on the disabled undo control,
    /// so "no button appeared" becomes a stated fact rather than a silent absence.
    var undoIneligibilityDetail: String {
        switch self {
        case .pastedToActiveApp:
            return "the insertion was confirmed."
        case .savedOnly:
            return "auto-paste is off, so it was only saved to history."
        case .copiedOnly(let reason):
            return "it was copied to the clipboard instead of inserted (\(reason))."
        case .requestedButUnverified:
            // Covers both a synthetic clipboard paste and an Accessibility write whose readback
            // the host contradicted. Saying "clipboard paste" outright was wrong for the second
            // case, which is the common one in web composers.
            return "the delivery could not be confirmed, so there is no exact insertion to reverse."
        case .blocked(let reason):
            return "delivery was blocked (\(reason))."
        case .failed(let reason):
            return "delivery failed (\(reason))."
        }
    }
}

public struct OutputDeliveryDecision: Equatable {
    public let delivery: OutputDelivery
    /// Populated only when `delivery == .pastedToActiveApp`; carries what's needed to
    /// reverse this specific insertion later via `DictationUndoManager`. `nil` when nothing
    /// was confirmed or when the exact target and pre-insertion state were unavailable.
    public let undoContext: DictationUndoContext?

    public init(delivery: OutputDelivery, undoContext: DictationUndoContext? = nil) {
        self.delivery = delivery
        self.undoContext = undoContext
    }
}

/// Retains the exact Accessibility element used for a confirmed insertion. `CFEqual`
/// compares the underlying AX object rather than broad app or role metadata.
final class AccessibilityElementReference: Equatable {
    let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }

    static func == (lhs: AccessibilityElementReference, rhs: AccessibilityElementReference) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

/// Everything needed to reverse a single successful insertion later. Captured at delivery
/// time because the target field's pre-insertion value and cursor position can't be
/// reconstructed after the fact — once anything else happens in that field, they're gone.
/// Wraps the raw Accessibility API calls used during text insertion so they can be
/// replaced with a mock in unit tests without requiring real on-screen UI elements.
public protocol AccessibilityElementOperating {
    func focusedElement() -> AXUIElement?
    func isSettable(_ attribute: CFString, element: AXUIElement) -> Bool
    func getString(_ attribute: CFString, element: AXUIElement) -> String?
    func getSelectedRange(element: AXUIElement) -> NSRange?
    func set(_ value: CFTypeRef, for attribute: CFString, element: AXUIElement) -> AXError
    @discardableResult
    func setCursor(location: Int, element: AXUIElement) -> AXError
    /// Distinguishes a destroyed/replaced element from a transient read failure, so undo can
    /// retain a still-valid record instead of discarding it on the first hiccup.
    func isElementAlive(_ element: AXUIElement) -> Bool
    /// `AXNumberOfCharacters` — the count of *committed* characters, which is what lets a
    /// placeholder echoed through `kAXValueAttribute` be told apart from real content.
    /// `nil` when the target doesn't support the attribute.
    func getNumberOfCharacters(element: AXUIElement) -> Int?
    /// Asks an application to switch its Accessibility tree on before we read from it.
    ///
    /// Chromium-based apps (and Electron) keep their web-content AX tree off until an
    /// assistive client asks for it, so `focusedElement()` returns `nil` for a browser
    /// composer that is plainly focused on screen. Measured: every recent Brave delivery
    /// logged "no focused AX element" while TextEdit resolved normally. With no element there
    /// is nothing to snapshot, verify, or restore — which is why browser undo could not exist.
    ///
    /// This is a standard AX attribute any application may implement, addressed by pid; it
    /// carries no knowledge of which browser or app is on the other side.
    func activateApplicationAccessibility(processIdentifier: pid_t)
}

public extension AccessibilityElementOperating {
    /// Conservative default: assume the element is alive. Retaining a record is safe because
    /// every mutation is still gated on exact identity, content, range, and readback checks;
    /// discarding one on weak evidence is what silently loses the feature.
    func isElementAlive(_ element: AXUIElement) -> Bool { true }

    /// Defaults to "attribute unavailable" so the snapshot falls back to its other evidence
    /// rather than any conformer being forced to implement it.
    func getNumberOfCharacters(element: AXUIElement) -> Int? { nil }

    /// Default no-op: a fake operator already decides for itself what it exposes.
    func activateApplicationAccessibility(processIdentifier: pid_t) {}

    /// The single semantic reading of an editable target. Every caller that is about to
    /// splice text into a field goes through this rather than reading `kAXValueAttribute`
    /// directly, so no code path can mistake a placeholder for committed content.
    func editableTextSnapshot(element: AXUIElement) -> AccessibilityEditableTextSnapshot {
        AccessibilityEditableTextSnapshot(
            rawValue: getString(kAXValueAttribute as CFString, element: element),
            placeholderValue: getString(
                AccessibilityEditableTextSnapshot.placeholderAttribute as CFString, element: element
            ),
            reportedCharacterCount: getNumberOfCharacters(element: element),
            selectedRange: getSelectedRange(element: element),
            role: getString(kAXRoleAttribute as CFString, element: element),
            subrole: getString(kAXSubroleAttribute as CFString, element: element)
        )
    }
}

/// Production implementation that calls the real macOS Accessibility APIs.
public struct SystemAccessibilityElementOperator: AccessibilityElementOperating {
    public init() {}

    public func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedUIElementAttribute as CFString, &focusedValue
        ) == .success,
        let focusedValue,
        CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(focusedValue, to: AXUIElement.self)
    }

    public func isSettable(_ attribute: CFString, element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(element, attribute, &settable)
        return settable.boolValue
    }

    public func getString(_ attribute: CFString, element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? String
    }

    public func getSelectedRange(element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, &value
        ) == .success,
        let value,
        CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeBitCast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    public func set(_ value: CFTypeRef, for attribute: CFString, element: AXUIElement) -> AXError {
        AXUIElementSetAttributeValue(element, attribute, value)
    }

    /// Both attributes are the documented opt-in switches for apps that keep their AX tree off
    /// by default. Neither is guaranteed to exist, so failures are ignored — this is a request,
    /// not a precondition, and the caller re-reads `focusedElement()` afterwards either way.
    public func activateApplicationAccessibility(processIdentifier: pid_t) {
        let application = AXUIElementCreateApplication(processIdentifier)
        for attribute in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            _ = AXUIElementSetAttributeValue(application, attribute as CFString, kCFBooleanTrue)
        }
    }

    public func getNumberOfCharacters(element: AXUIElement) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXNumberOfCharactersAttribute as CFString, &value
        ) == .success else { return nil }
        return (value as? NSNumber)?.intValue
    }

    /// `kAXErrorInvalidUIElement` is the system's definitive "this element is gone" answer.
    /// Any other failure (timeout, not-implemented, permission) is treated as transient.
    public func isElementAlive(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        return result != .invalidUIElement
    }

    @discardableResult
    public func setCursor(location: Int, element: AXUIElement) -> AXError {
        var cursor = CFRange(location: location, length: 0)
        guard let cursorValue = AXValueCreate(.cfRange, &cursor) else { return .failure }
        return AXUIElementSetAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, cursorValue
        )
    }
}

public protocol OutputWriting {
    @discardableResult
    func copy(_ text: String) -> Bool
    @discardableResult
    func copyAndPaste(
        _ text: String,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDelivery) -> Void
    ) -> Bool
    /// Selects all text in the focused field (Cmd+A) then pastes (Cmd+V).
    @discardableResult
    func selectAllAndPaste(
        _ text: String,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDelivery) -> Void
    ) -> Bool
}

public protocol FocusedContextInspecting {
    func inspectFocusedContext() -> OutputTargetContext
}

public protocol OutputCoordinating {
    // Completion is additive so existing five-argument call sites keep their shape.
    // swiftlint:disable:next function_parameter_count
    func deliver(
        text: String,
        autoPaste: Bool,
        protectSensitiveContexts: Bool,
        insertionMode: InsertionModeOverride,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDeliveryDecision) -> Void
    ) -> OutputDeliveryDecision

    /// Withdraws any delivery that has been scheduled but not yet dispatched to the target
    /// application (e.g. a synthetic paste still waiting for activation). Already-dispatched
    /// insertions cannot be recalled. Called by `TranscriptionEngine.stopSystem()`.
    func cancelPendingDeliveries()
}

public extension OutputCoordinating {
    /// Default for coordinators with no deferred dispatch (and for test doubles).
    func cancelPendingDeliveries() {}

    func deliver(
        text: String,
        autoPaste: Bool,
        protectSensitiveContexts: Bool,
        insertionMode: InsertionModeOverride = .clipboardPaste,
        targetApplication: OutputTargetApplication? = nil
    ) -> OutputDeliveryDecision {
        deliver(
            text: text,
            autoPaste: autoPaste,
            protectSensitiveContexts: protectSensitiveContexts,
            insertionMode: insertionMode,
            targetApplication: targetApplication,
            completion: { _ in }
        )
    }
}

public struct ClipboardOutputWriter: OutputWriting {
    public init() {}

    @discardableResult
    public func copy(_ text: String) -> Bool {
        ClipboardManager.copy(text)
    }

    @discardableResult
    public func copyAndPaste(
        _ text: String,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDelivery) -> Void
    ) -> Bool {
        ClipboardManager.copyAndPaste(
            text,
            targetApplication: targetApplication,
            completion: completion
        )
    }

    @discardableResult
    public func selectAllAndPaste(
        _ text: String,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDelivery) -> Void
    ) -> Bool {
        ClipboardManager.copySelectAllAndPaste(
            text,
            targetApplication: targetApplication,
            completion: completion
        )
    }
}

protocol OutputApplicationActivating {
    var frontmostProcessIdentifier: pid_t? { get }
    func activate(_ targetApplication: OutputTargetApplication)
}

struct AppKitOutputApplicationActivator: OutputApplicationActivating {
    var frontmostProcessIdentifier: pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    func activate(_ targetApplication: OutputTargetApplication) {
        guard let app = NSRunningApplication(processIdentifier: targetApplication.processIdentifier) else {
            return
        }
        _ = app.activate(options: [])
    }
}

/// Accessibility text ranges are UTF-16/NSString ranges. Invalid input is rejected rather
/// than clamped into a different mutation target.
func isValidAccessibilityRange(_ range: NSRange, in value: String) -> Bool {
    let utf16Length = (value as NSString).length
    guard range.location >= 0, range.length >= 0, range.location <= utf16Length else {
        return false
    }
    return range.length <= utf16Length - range.location
}

func accessibilityReplacingText(in currentValue: String, range: NSRange, with replacement: String) -> String? {
    guard isValidAccessibilityRange(range, in: currentValue) else { return nil }
    let currentNSString = currentValue as NSString
    return currentNSString.replacingCharacters(in: range, with: replacement)
}
