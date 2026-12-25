import AppKit
import Carbon.HIToolbox

enum SelectionReadFailure: LocalizedError, Equatable {
    case nothingHighlighted, passwordField, clipboardNotRestorable

    var errorDescription: String? {
        switch self {
        case .nothingHighlighted:
            return "Nothing is highlighted, or this app wouldn't share it."
        case .passwordField:
            return "DexDictate doesn't read text while a password field is active."
        case .clipboardNotRestorable:
            return "This app needs Copy, but your clipboard is too large to put back safely."
        }
    }
}

/// Reads highlighted text: Accessibility first, then a brief ⌘C with the clipboard restored.
@MainActor
struct SelectedTextReader {
    var isSensitive: () -> Bool = {
        IsSecureEventInputEnabled() || AccessibilityFocusedContextInspector().inspectFocusedContext() != .standard
    }
    var accessibilitySelection: () -> String? = {
        let accessibility = SystemAccessibilityElementOperator()
        guard let element = accessibility.focusedElement() else { return nil }
        return accessibility.getString(kAXSelectedTextAttribute as CFString, element: element)
    }
    var copySelection: () async throws -> String? = { try await SelectionCopier().copy() }

    func read(allowingCopy: Bool = true) async throws -> String {
        guard !isSensitive() else { throw SelectionReadFailure.passwordField }
        if let text = Self.usable(accessibilitySelection()) { return text }
        if allowingCopy, let text = Self.usable(try await copySelection()) { return text }
        throw SelectionReadFailure.nothingHighlighted
    }

    private static func usable(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}

/// Copies the selection in the frontmost app and puts the previous clipboard back.
@MainActor
struct SelectionCopier {
    var pasteboard: NSPasteboard = .general
    var waitForCopy: Duration = .milliseconds(500)
    /// The user is often still holding the shortcut's modifiers, which would turn ⌘C into
    /// something else, such as ⌃⌥⌘C.
    var areModifiersHeld: () -> Bool = {
        !CGEventSource.flagsState(.combinedSessionState)
            .isDisjoint(with: [.maskControl, .maskAlternate, .maskShift, .maskCommand])
    }
    var sendCopy: () -> Bool = SelectionCopier.postCommandC

    func copy() async throws -> String? {
        let saved = ClipboardManager.clonePasteboardItems(pasteboard.pasteboardItems)
        guard !saved.hadOriginalContents || !saved.items.isEmpty else {
            throw SelectionReadFailure.clipboardNotRestorable
        }
        _ = await poll(for: .seconds(1)) { !areModifiersHeld() }

        let before = pasteboard.changeCount
        guard sendCopy(), await poll(for: waitForCopy, until: { pasteboard.changeCount != before }) else { return nil }
        let copied = pasteboard.string(forType: .string)

        pasteboard.clearContents()
        let items = saved.makePasteboardItems()
        if !items.isEmpty, !pasteboard.writeObjects(items) {
            Safety.log("Clipboard could not be restored after reading a selection.", category: .output)
        }
        return copied
    }

    private func poll(for limit: Duration, until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private static func postCommandC() -> Bool {
        guard let target = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              target != ProcessInfo.processInfo.processIdentifier else { return false }
        let source = CGEventSource(stateID: .privateState)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0x08, keyDown: isDown) else { return false }
            event.flags = .maskCommand
            event.postToPid(target)
        }
        return true
    }
}
