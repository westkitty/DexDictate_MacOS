import Foundation

/// Field identity is supplied by the native adapter only after rechecking the pinned
/// AX element and foreground application. Neither value belongs in logs or history.
struct InlineDictationRangeSession {
    struct Snapshot {
        let identity: UUID
        let value: String
        let selection: NSRange
        let secure: Bool
    }

    struct WritePlan {
        let id: UUID
        let affectedRange: NSRange
        let replacement: String
        let expectedValue: String
        let expectedSelection: NSRange
        fileprivate let newOwnedText: String
    }

    let identity: UUID
    private let insertionOffset: Int
    private let originalSelection: NSRange
    private let originalText: String
    private var expectedValue: String
    private var expectedSelection: NSRange
    private var ownedText: String?
    private var pending: WritePlan?
    private(set) var invalidated = false

    init?(_ initial: Snapshot) {
        guard !initial.secure, initial.value.utf16.count <= 65_536,
              let selection = Self.graphemeRange(initial.selection, in: initial.value) else { return nil }
        identity = initial.identity
        insertionOffset = initial.selection.location
        originalSelection = initial.selection
        originalText = String(initial.value[selection])
        expectedValue = initial.value
        expectedSelection = initial.selection
    }

    mutating func invalidate() {
        invalidated = true
        pending = nil
    }

    private static func graphemeRange(_ range: NSRange, in text: String) -> Range<String.Index>? {
        let length = text.utf16.count
        guard range.location >= 0, range.length >= 0, range.location <= length,
              range.length <= length - range.location,
              let bounds = Range(range, in: text) else { return nil }
        let lowerAligned = bounds.lowerBound == text.endIndex || text.indices.contains(bounds.lowerBound)
        let upperAligned = bounds.upperBound == text.endIndex || text.indices.contains(bounds.upperBound)
        guard lowerAligned, upperAligned else { return nil }
        return bounds
    }

    private func matches(_ snapshot: Snapshot, text: String, caret: NSRange) -> Bool {
        !snapshot.secure && snapshot.identity == identity
            && snapshot.value.utf16.elementsEqual(text.utf16) && snapshot.selection == caret
    }

    func confirmsExistingDraft(_ text: String, in snapshot: Snapshot) -> Bool {
        guard !invalidated, pending == nil, let ownedText, !ownedText.isEmpty,
              ownedText.utf16.elementsEqual(text.utf16) else { return false }
        return matches(snapshot, text: expectedValue, caret: expectedSelection)
    }

    mutating func propose(_ newText: String, from snapshot: Snapshot) -> WritePlan? {
        guard !invalidated, pending == nil else { return nil }
        guard matches(snapshot, text: expectedValue, caret: expectedSelection) else {
            invalidate()
            return nil
        }
        let alreadyOwned = ownedText?.utf16.elementsEqual(newText.utf16) ?? false
        guard !newText.isEmpty, newText.utf16.count <= 8192, !alreadyOwned else { return nil }

        let prefix = zip(ownedText ?? "", newText).prefix(while: {
            String($0.0).utf16.elementsEqual(String($0.1).utf16)
        }).reduce(into: "") { $0.append($1.0) }
        let prefixLength = prefix.utf16.count
        let replacement = String(newText.dropFirst(prefix.count))
        let affected = ownedText.map {
            NSRange(location: insertionOffset + prefixLength, length: $0.utf16.count - prefixLength)
        } ?? originalSelection
        return prepare(range: affected, replacement: replacement, newOwnedText: newText)
    }

    mutating func rollback(from snapshot: Snapshot) -> WritePlan? {
        guard !invalidated, pending == nil, let ownedText else { return nil }
        guard matches(snapshot, text: expectedValue, caret: expectedSelection) else {
            invalidate()
            return nil
        }
        return prepare(
            range: NSRange(location: insertionOffset, length: ownedText.utf16.count),
            replacement: originalText,
            newOwnedText: ""
        )
    }

    private mutating func prepare(range: NSRange, replacement: String, newOwnedText: String) -> WritePlan? {
        guard let bounds = Self.graphemeRange(range, in: expectedValue) else {
            invalidate()
            return nil
        }
        var proposed = expectedValue
        proposed.replaceSubrange(bounds, with: replacement)
        let plan = WritePlan(
            id: UUID(),
            affectedRange: range,
            replacement: replacement,
            expectedValue: proposed,
            expectedSelection: NSRange(location: range.location + replacement.utf16.count, length: 0),
            newOwnedText: newOwnedText
        )
        pending = plan
        return plan
    }

    /// A setter's success code is not a receipt. Read the field and caret back.
    mutating func verify(_ plan: WritePlan, observed: Snapshot) -> Bool {
        guard !invalidated, pending?.id == plan.id else { return false }
        pending = nil
        guard matches(observed, text: plan.expectedValue, caret: plan.expectedSelection) else {
            invalidate()
            return false
        }
        expectedValue = plan.expectedValue
        expectedSelection = plan.expectedSelection
        ownedText = plan.newOwnedText
        return true
    }
}
