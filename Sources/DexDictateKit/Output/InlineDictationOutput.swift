import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

public enum InlineDictationPreference {
    public static let storageKey = "inlineLivePreviewEnabled"

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: storageKey) }
}

@MainActor
final class InlineDictationOutput {
    private static let editableRoles: Set<String> = [kAXTextAreaRole as String, kAXTextFieldRole as String]
    private static let selectedText = kAXSelectedTextAttribute as CFString
    private static let selectedRange = kAXSelectedTextRangeAttribute as CFString

    private let ax = SystemAccessibilityElementOperator()
    private let element: AXUIElement
    private let pid: pid_t
    private var transaction: InlineDictationRangeSession
    private var lastAttempt = -Double.infinity

    static var isSensitive: Bool {
        IsSecureEventInputEnabled() || AccessibilityFocusedContextInspector().inspectFocusedContext() != .standard
    }

    static func capture() -> InlineDictationOutput? {
        let ax = SystemAccessibilityElementOperator()
        guard AXIsProcessTrusted(), !isSensitive,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let element = ax.focusedElement(),
              ax.isSettable(selectedRange, element: element),
              ax.isSettable(selectedText, element: element) else { return nil }
        let source = ax.editableTextSnapshot(element: element)
        guard let role = source.role, editableRoles.contains(role),
              source.subrole != "AXSecureTextField",
              let value = source.committedValue, source.rawValue == value,
              let range = source.selectedRange,
              let draft = InlineDictationRangeSession(.init(
                  identity: UUID(), value: value, selection: range, secure: false
              )) else { return nil }
        return InlineDictationOutput(element: element, pid: app.processIdentifier, transaction: draft)
    }

    private init(element: AXUIElement, pid: pid_t, transaction: InlineDictationRangeSession) {
        self.element = element
        self.pid = pid
        self.transaction = transaction
    }

    func preview(_ text: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastAttempt >= 0.25 else { return }
        lastAttempt = now
        _ = commit(text)
    }

    func commit(_ text: String) -> Bool {
        guard let current = observe() else {
            transaction.invalidate()
            return false
        }
        if transaction.confirmsExistingDraft(text, in: current) { return true }
        guard let plan = transaction.propose(text, from: current) else { return false }
        return perform(plan, before: current)
    }

    func cancel() {
        if let current = observe(), let plan = transaction.rollback(from: current) {
            _ = perform(plan, before: current)
        }
        transaction.invalidate()
    }

    private func observe() -> InlineDictationRangeSession.Snapshot? {
        guard !transaction.invalidated, AXIsProcessTrusted(), !Self.isSensitive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let focused = ax.focusedElement(), CFEqual(element, focused) else { return nil }
        let field = ax.editableTextSnapshot(element: focused)
        guard let role = field.role, Self.editableRoles.contains(role),
              field.subrole != "AXSecureTextField",
              let value = field.committedValue, field.rawValue == value,
              let range = field.selectedRange else { return nil }
        return .init(identity: transaction.identity, value: value, selection: range, secure: false)
    }

    private func setSelection(_ value: NSRange) -> Bool {
        var range = CFRange(location: value.location, length: value.length)
        guard let encoded = AXValueCreate(.cfRange, &range) else { return false }
        return ax.set(encoded, for: Self.selectedRange, element: element) == .success
    }

    private func perform(_ plan: InlineDictationRangeSession.WritePlan,
                         before: InlineDictationRangeSession.Snapshot) -> Bool {
        guard let latest = observe(), latest.value.utf16.elementsEqual(before.value.utf16),
              latest.selection == before.selection else {
            transaction.invalidate()
            return false
        }
        if plan.affectedRange != latest.selection, !setSelection(plan.affectedRange) {
            transaction.invalidate()
            return false
        }
        guard let selected = observe(), selected.value.utf16.elementsEqual(before.value.utf16),
              selected.selection == plan.affectedRange else {
            transaction.invalidate()
            return false
        }
        // Only write the owned replacement, never reconstruct a whole field via AXValue.
        // No synthetic keys, Enter, or pasteboard writes.
        _ = ax.set(plan.replacement as CFString, for: Self.selectedText, element: element)
        guard let after = observe() else {
            transaction.invalidate()
            return false
        }
        if after.value.utf16.elementsEqual(before.value.utf16),
           after.selection == plan.affectedRange, before.selection != plan.affectedRange {
            // Verified no-op: put back only the selection changed by this transaction.
            _ = setSelection(before.selection)
        }
        return transaction.verify(plan, observed: after)
    }
}
