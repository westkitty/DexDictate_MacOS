import AppKit
import ApplicationServices

struct PasteDeliveryProfile: Equatable {
    let initialDelay: TimeInterval
    let activationTimeout: TimeInterval
    let activationPollInterval: TimeInterval
    let postsToTargetProcess: Bool

    static func resolve(for targetApplication: OutputTargetApplication?) -> PasteDeliveryProfile {
        let bundleIdentifier = targetApplication?.bundleIdentifier.lowercased() ?? ""
        if bundleIdentifier.hasPrefix("us.zoom.") {
            return PasteDeliveryProfile(
                initialDelay: 0.22,
                activationTimeout: 0.45,
                activationPollInterval: 0.02,
                postsToTargetProcess: true
            )
        }

        return PasteDeliveryProfile(
            initialDelay: 0.12,
            activationTimeout: 0.20,
            activationPollInterval: 0.02,
            postsToTargetProcess: true
        )
    }
}

/// Writes text to the system pasteboard and simulates a Cmd+V keystroke to paste it into
/// the currently focused application.
///
/// - Important: Requires the Accessibility entitlement and user approval so that
///   `CGEvent.post(tap:)` is permitted to inject synthetic keyboard events.
enum ClipboardManager {
    /// Generation of pending (scheduled but not yet dispatched) synthetic pastes. Main-thread
    /// only. Bumping it withdraws every paste whose Cmd+V has not been posted yet; a paste that
    /// was already posted cannot be recalled. Clipboard restoration is unaffected.
    private static var pasteDispatchGeneration = 0
    static let pendingPasteCancelledReason = "Dictation was stopped before the paste was sent. Nothing was pasted."

    /// Withdraws all scheduled-but-undispatched synthetic pastes. Must be called on the main thread.
    static func cancelPendingPasteDispatches() {
        precondition(Thread.isMainThread, "cancelPendingPasteDispatches must run on the main thread")
        pasteDispatchGeneration &+= 1
        Safety.log("ClipboardManager — pending paste dispatches withdrawn (generation=\(pasteDispatchGeneration))", category: .output)
    }

    private static func isPasteStillWanted(_ generation: Int, completion: (OutputDelivery) -> Void) -> Bool {
        guard generation == pasteDispatchGeneration else {
            Safety.log("ClipboardManager — pending paste withdrawn before dispatch (stopped).", category: .output)
            completion(.blocked(reason: pendingPasteCancelledReason))
            return false
        }
        return true
    }

    struct SavedPasteboardContents {
        let hadOriginalContents: Bool
        let items: [SavedPasteboardItem]

        func makePasteboardItems() -> [NSPasteboardItem] {
            items.map { $0.makePasteboardItem() }
        }
    }

    struct SavedPasteboardItem {
        let representations: [SavedPasteboardRepresentation]

        var isEmpty: Bool {
            representations.isEmpty
        }

        func makePasteboardItem() -> NSPasteboardItem {
            let item = NSPasteboardItem()
            for representation in representations {
                representation.apply(to: item)
            }
            return item
        }
    }

    struct SavedPasteboardRepresentation {
        enum Value {
            case data(Data)
            case string(String)
            case propertyList(Any)
        }

        let type: NSPasteboard.PasteboardType
        let value: Value

        func apply(to item: NSPasteboardItem) {
            switch value {
            case .data(let data):
                item.setData(data, forType: type)
            case .string(let string):
                item.setString(string, forType: type)
            case .propertyList(let propertyList):
                item.setPropertyList(propertyList, forType: type)
            }
        }
    }

    private static let clipboardRestoreDelay: TimeInterval = 1.0

    @discardableResult
    static func copy(_ text: String) -> Bool {
        runOnMainThread { writeString(text, to: NSPasteboard.general) }
    }

    /// Copies `text` to the general pasteboard, then simulates Cmd+V in the frontmost app.
    /// The clipboard is automatically cleared after paste to prevent data leakage.
    ///
    /// - Parameter text: The string to copy and paste.
    @discardableResult
    static func copyAndPaste(
        _ text: String,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDelivery) -> Void = { _ in }
    ) -> Bool {
        runOnMainThread {
            let pasteboard = NSPasteboard.general
            let deliveryProfile = PasteDeliveryProfile.resolve(for: targetApplication)

            // Preserve the full pasteboard payload instead of flattening it to plain text.
            let originalContents = clonePasteboardItems(pasteboard.pasteboardItems)

            guard writeString(text, to: pasteboard) else { return false }
            let dictationChangeCount = pasteboard.changeCount

            activateTargetApplication(targetApplication)
            schedulePaste(
                using: deliveryProfile,
                targetApplication: targetApplication,
                completion: completion
            )

            // Restore the clipboard only if DexDictate still owns the current string payload.
            let restoreDelay = deliveryProfile.initialDelay + deliveryProfile.activationTimeout + clipboardRestoreDelay
            DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                guard shouldRestoreClipboard(
                    currentChangeCount: pasteboard.changeCount,
                    currentStringPayload: pasteboard.string(forType: .string),
                    dictationChangeCount: dictationChangeCount,
                    dictationPayload: text
                ) else {
                    return
                }

                restorePasteboardContents(originalContents, to: pasteboard, fallbackText: text)
            }
            return true
        }
    }

    static func clonePasteboardItem(_ source: NSPasteboardItem) -> NSPasteboardItem {
        snapshotPasteboardItem(source).makePasteboardItem()
    }

    static func shouldRestoreClipboard(
        currentChangeCount: Int,
        currentStringPayload: String?,
        dictationChangeCount: Int,
        dictationPayload: String
    ) -> Bool {
        currentChangeCount == dictationChangeCount &&
        currentStringPayload == dictationPayload
    }

    static func clonePasteboardItems(_ items: [NSPasteboardItem]?) -> SavedPasteboardContents {
        let sourceItems = items ?? []

        var totalBytes = 0
        let snapshotCap = 10 * 1024 * 1024  // 10 MB

        var clonedItems: [SavedPasteboardItem] = []
        for item in sourceItems {
            let snapshot = snapshotPasteboardItem(item)
            // Count bytes from data representations
            let itemBytes = snapshot.representations.reduce(0) { sum, rep in
                if case .data(let d) = rep.value { return sum + d.count }
                return sum
            }
            totalBytes += itemBytes
            if totalBytes > snapshotCap {
                Safety.log(
                    "ClipboardManager — pasteboard snapshot exceeded \(snapshotCap / 1024 / 1024) MB cap (\(totalBytes) bytes); skipping restore to avoid memory pressure.",
                    category: .output
                )
                return SavedPasteboardContents(hadOriginalContents: true, items: [])
            }
            if !snapshot.isEmpty {
                clonedItems.append(snapshot)
            }
        }

        return SavedPasteboardContents(
            hadOriginalContents: !sourceItems.isEmpty,
            items: clonedItems
        )
    }

    private static func schedulePaste(
        using profile: PasteDeliveryProfile,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDelivery) -> Void
    ) {
        let deadline = Date().addingTimeInterval(profile.initialDelay + profile.activationTimeout)
        let generation = pasteDispatchGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + profile.initialDelay) {
            waitForTargetActivationAndPaste(
                targetApplication: targetApplication,
                profile: profile,
                deadline: deadline,
                generation: generation,
                completion: completion
            )
        }
    }

    private static func waitForTargetActivationAndPaste(
        targetApplication: OutputTargetApplication?,
        profile: PasteDeliveryProfile,
        deadline: Date,
        generation: Int,
        completion: @escaping (OutputDelivery) -> Void
    ) {
        guard isPasteStillWanted(generation, completion: completion) else { return }
        guard let targetApplication else {
            guard isFocusedElementEditable() else {
                Safety.log("ClipboardManager — paste aborted: focused element is not editable. Text remains on clipboard.", category: .output)
                completion(.blocked(reason: "Focused element is not editable. Text remains on clipboard."))
                return
            }
            completion(
                simulatePaste(targetProcessIdentifier: nil)
                    ? .requestedButUnverified
                    : .failed(reason: "Could not create synthetic paste events. Text remains on clipboard.")
            )
            return
        }

        if isFrontmost(targetApplication) {
            guard isFocusedElementEditable() else {
                Safety.log("ClipboardManager — paste aborted: focused element in '\(targetApplication.bundleIdentifier)' is not editable. Text remains on clipboard.", category: .output)
                completion(.blocked(reason: "Focused element is not editable. Text remains on clipboard."))
                return
            }
            let targetProcessIdentifier = profile.postsToTargetProcess ? targetApplication.processIdentifier : nil
            completion(
                simulatePaste(targetProcessIdentifier: targetProcessIdentifier)
                    ? .requestedButUnverified
                    : .failed(reason: "Could not create synthetic paste events. Text remains on clipboard.")
            )
            return
        }

        if Date() >= deadline {
            let actualApp = NSWorkspace.shared.frontmostApplication
            let actualBundle = actualApp?.bundleIdentifier ?? "unknown"
            let actualPID = actualApp?.processIdentifier ?? 0
            Safety.log("ClipboardManager — paste aborted: target application '\(targetApplication.bundleIdentifier)' (PID \(targetApplication.processIdentifier)) is not frontmost at deadline. Current frontmost is '\(actualBundle)' (PID \(actualPID)).", category: .output)
            completion(.blocked(reason: "Target application was not focused before paste timed out. Text remains on clipboard."))
            return
        }

        activateTargetApplication(targetApplication)
        DispatchQueue.main.asyncAfter(deadline: .now() + profile.activationPollInterval) {
            waitForTargetActivationAndPaste(
                targetApplication: targetApplication,
                profile: profile,
                deadline: deadline,
                generation: generation,
                completion: completion
            )
        }
    }

    // MARK: - Select-All-Then-Paste (replace-field mode)

    /// Copies `text` to the pasteboard, then sends Cmd+A followed by Cmd+V to the target
    /// application, replacing the entire focused field contents. Use only via the
    /// `.replaceFieldWithClipboardPaste` insertion mode; not as a global default.
    @discardableResult
    static func copySelectAllAndPaste(
        _ text: String,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDelivery) -> Void = { _ in }
    ) -> Bool {
        runOnMainThread {
            let pasteboard = NSPasteboard.general
            let deliveryProfile = PasteDeliveryProfile.resolve(for: targetApplication)
            let originalContents = clonePasteboardItems(pasteboard.pasteboardItems)
            guard writeString(text, to: pasteboard) else { return false }
            let dictationChangeCount = pasteboard.changeCount
            activateTargetApplication(targetApplication)
            scheduleSelectAllAndPaste(
                using: deliveryProfile,
                targetApplication: targetApplication,
                completion: completion
            )
            let restoreDelay = deliveryProfile.initialDelay + deliveryProfile.activationTimeout + clipboardRestoreDelay
            DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                guard shouldRestoreClipboard(
                    currentChangeCount: pasteboard.changeCount,
                    currentStringPayload: pasteboard.string(forType: .string),
                    dictationChangeCount: dictationChangeCount,
                    dictationPayload: text
                ) else { return }
                restorePasteboardContents(originalContents, to: pasteboard, fallbackText: text)
            }
            return true
        }
    }

    private static func scheduleSelectAllAndPaste(
        using profile: PasteDeliveryProfile,
        targetApplication: OutputTargetApplication?,
        completion: @escaping (OutputDelivery) -> Void
    ) {
        let deadline = Date().addingTimeInterval(profile.initialDelay + profile.activationTimeout)
        let generation = pasteDispatchGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + profile.initialDelay) {
            waitForTargetActivationAndSelectAllPaste(
                targetApplication: targetApplication,
                profile: profile,
                deadline: deadline,
                generation: generation,
                completion: completion
            )
        }
    }

    private static func waitForTargetActivationAndSelectAllPaste(
        targetApplication: OutputTargetApplication?,
        profile: PasteDeliveryProfile,
        deadline: Date,
        generation: Int,
        completion: @escaping (OutputDelivery) -> Void
    ) {
        guard isPasteStillWanted(generation, completion: completion) else { return }
        guard let targetApplication else {
            guard isFocusedElementEditable() else {
                Safety.log("ClipboardManager — select-all-paste aborted: focused element is not editable. Text remains on clipboard.", category: .output)
                completion(.blocked(reason: "Focused element is not editable. Text remains on clipboard."))
                return
            }
            completion(
                simulateSelectAllAndPaste(targetProcessIdentifier: nil)
                    ? .requestedButUnverified
                    : .failed(reason: "Could not create synthetic select-all paste events. Text remains on clipboard.")
            )
            return
        }

        if isFrontmost(targetApplication) {
            guard isFocusedElementEditable() else {
                Safety.log("ClipboardManager — select-all-paste aborted: focused element in '\(targetApplication.bundleIdentifier)' is not editable. Text remains on clipboard.", category: .output)
                completion(.blocked(reason: "Focused element is not editable. Text remains on clipboard."))
                return
            }
            let targetProcessIdentifier = profile.postsToTargetProcess ? targetApplication.processIdentifier : nil
            completion(
                simulateSelectAllAndPaste(targetProcessIdentifier: targetProcessIdentifier)
                    ? .requestedButUnverified
                    : .failed(reason: "Could not create synthetic select-all paste events. Text remains on clipboard.")
            )
            return
        }

        if Date() >= deadline {
            let actualApp = NSWorkspace.shared.frontmostApplication
            let actualBundle = actualApp?.bundleIdentifier ?? "unknown"
            Safety.log("ClipboardManager — select-all-paste aborted: target '\(targetApplication.bundleIdentifier)' not frontmost at deadline. Current: '\(actualBundle)'.", category: .output)
            completion(.blocked(reason: "Target application was not focused before replace-field paste timed out. Text remains on clipboard."))
            return
        }

        activateTargetApplication(targetApplication)
        DispatchQueue.main.asyncAfter(deadline: .now() + profile.activationPollInterval) {
            waitForTargetActivationAndSelectAllPaste(
                targetApplication: targetApplication,
                profile: profile,
                deadline: deadline,
                generation: generation,
                completion: completion
            )
        }
    }

    private static func simulateSelectAllAndPaste(targetProcessIdentifier: pid_t?) -> Bool {
        let src = CGEventSource(stateID: .hidSystemState)
        // Hold Cmd while sending A then V: Cmd+A selects all, Cmd+V pastes.
        let cmdDown = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: true)
        let aDown   = CGEvent(keyboardEventSource: src, virtualKey: 0x00, keyDown: true)
        let aUp     = CGEvent(keyboardEventSource: src, virtualKey: 0x00, keyDown: false)
        let vDown   = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: true)
        let vUp     = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: false)
        let cmdUp   = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: false)

        guard let cmdDown, let aDown, let aUp, let vDown, let vUp, let cmdUp else {
            return false
        }

        cmdDown.flags = .maskCommand
        aDown.flags   = .maskCommand
        aUp.flags     = .maskCommand
        vDown.flags   = .maskCommand
        vUp.flags     = .maskCommand

        post(cmdDown, targetProcessIdentifier: targetProcessIdentifier)
        post(aDown,   targetProcessIdentifier: targetProcessIdentifier)
        post(aUp,     targetProcessIdentifier: targetProcessIdentifier)
        post(vDown,   targetProcessIdentifier: targetProcessIdentifier)
        post(vUp,     targetProcessIdentifier: targetProcessIdentifier)
        post(cmdUp,   targetProcessIdentifier: targetProcessIdentifier)
        return true
    }

    private static func activateTargetApplication(_ targetApplication: OutputTargetApplication?) {
        guard let targetApplication,
              targetApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let app = NSRunningApplication(processIdentifier: targetApplication.processIdentifier) else {
            return
        }

        _ = app.activate(options: [])
    }

    internal static var isFrontmostProvider: (OutputTargetApplication) -> Bool = { targetApplication in
        NSWorkspace.shared.frontmostApplication?.processIdentifier == targetApplication.processIdentifier
    }

    /// Testable hook for focused-element editable check. Overridden in unit tests.
    ///
    /// Returns `true` when the focused element appears to accept text input, or when
    /// AX metadata is unavailable / ambiguous. Returns `false` only when the focused
    /// element is positively identified as a non-editable structural role (button, image,
    /// menu item, etc.). Electron apps, browser web content, and custom text views
    /// frequently omit AX settability attributes while still accepting Cmd+V — we allow
    /// paste in all ambiguous cases rather than blocking valid input targets.
    internal static var isFocusedElementEditableProvider: () -> Bool = {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedValue: CFTypeRef?
        // AX unavailable or no focused element: allow paste — inability to introspect is
        // not a reason to block the user's dictation output.
        guard AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedUIElementAttribute as CFString, &focusedValue
        ) == .success,
        let focusedValue,
        CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else { return true }

        let element = unsafeBitCast(focusedValue, to: AXUIElement.self)

        // Positive settability signals — explicitly editable.
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
           settable.boolValue { return true }
        settable = false
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
           settable.boolValue { return true }

        // Role-based classification: text-input roles accept paste even when settability
        // attributes are absent (Electron apps, browser web areas, custom SwiftUI fields).
        var roleValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue) == .success,
           let role = roleValue as? String {
            let editableRoles: Set<String> = [
                "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea"
            ]
            if editableRoles.contains(role) { return true }

            // Definitively non-editable structural roles: block paste.
            let nonEditableRoles: Set<String> = [
                "AXButton", "AXImage", "AXStaticText", "AXToolbar",
                "AXMenuBar", "AXMenu", "AXMenuItem", "AXSplitter",
                "AXTabGroup", "AXTab", "AXScrollArea", "AXList"
            ]
            if nonEditableRoles.contains(role) { return false }
        }

        // Ambiguous (no settability, unknown role): allow paste. The focus identity guard
        // in TranscriptionEngine already blocks wrong-target delivery; at the clipboard
        // layer, blocking an ambiguous-but-valid text field is worse than a no-op paste.
        return true
    }

    private static func isFocusedElementEditable() -> Bool {
        isFocusedElementEditableProvider()
    }

    private static func isFrontmost(_ targetApplication: OutputTargetApplication) -> Bool {
        isFrontmostProvider(targetApplication)
    }

    private static func simulatePaste(targetProcessIdentifier: pid_t?) -> Bool {
        let src = CGEventSource(stateID: .hidSystemState)

        let cmdDown = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: true)
        let vDown = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: true)
        let vUp = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: false)
        let cmdUp = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: false)

        guard let cmdDown, let vDown, let vUp, let cmdUp else { return false }

        cmdDown.flags = .maskCommand
        vDown.flags = .maskCommand
        vUp.flags = .maskCommand

        post(cmdDown, targetProcessIdentifier: targetProcessIdentifier)
        post(vDown, targetProcessIdentifier: targetProcessIdentifier)
        post(vUp, targetProcessIdentifier: targetProcessIdentifier)
        post(cmdUp, targetProcessIdentifier: targetProcessIdentifier)
        return true
    }

    private static func post(_ event: CGEvent?, targetProcessIdentifier: pid_t?) {
        guard let event else { return }

        if let targetProcessIdentifier, targetProcessIdentifier > 0 {
            event.postToPid(targetProcessIdentifier)
            return
        }

        event.post(tap: .cghidEventTap)
    }

    private static func restorePasteboardContents(
        _ contents: SavedPasteboardContents,
        to pasteboard: NSPasteboard,
        fallbackText: String
    ) {
        guard contents.hadOriginalContents else {
            pasteboard.clearContents()
            return
        }

        guard !contents.items.isEmpty else {
            Safety.log("Clipboard restore skipped because the original clipboard contents could not be cloned safely.")
            writeString(fallbackText, to: pasteboard)
            return
        }

        let restoredItems = contents.makePasteboardItems()
        pasteboard.clearContents()
        guard pasteboard.writeObjects(restoredItems) else {
            Safety.log("Clipboard restore failed; leaving dictation text on the clipboard.")
            writeString(fallbackText, to: pasteboard)
            return
        }
    }

    private static func snapshotPasteboardItem(_ source: NSPasteboardItem) -> SavedPasteboardItem {
        let representations = source.types.compactMap { type -> SavedPasteboardRepresentation? in
            if let data = source.data(forType: type) {
                return SavedPasteboardRepresentation(type: type, value: .data(data))
            }

            if let string = source.string(forType: type) {
                return SavedPasteboardRepresentation(type: type, value: .string(string))
            }

            if let propertyList = source.propertyList(forType: type) {
                return SavedPasteboardRepresentation(type: type, value: .propertyList(propertyList))
            }

            return nil
        }

        return SavedPasteboardItem(representations: representations)
    }

    @discardableResult
    private static func writeString(_ text: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            Safety.log("Writing dictation text to the clipboard failed.")
            return false
        }
        return true
    }

    private static func runOnMainThread<Result>(_ work: () -> Result) -> Result {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }
}
