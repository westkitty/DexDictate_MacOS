import CoreGraphics

/// Decides when a left-mouse gesture was "highlighting with ⇧ held". ⇧ is checked at release, so
/// it can be pressed before or during the drag.
public struct ShiftHighlightTracker {
    public enum Gesture: Equatable, Sendable {
        /// A drag, or a double or triple click: these highlight text by themselves.
        case highlight
        /// A single ⇧-click. It may have extended a selection, or opened a link or picked a file.
        case click
    }

    private static let minimumDrag: CGFloat = 4
    private var start: CGPoint?

    public init() {}

    public mutating func mouseDown(at point: CGPoint) {
        start = point
    }

    public mutating func mouseUp(at point: CGPoint, isShiftHeld: Bool, clickCount: Int) -> Gesture? {
        defer { start = nil }
        guard isShiftHeld, let start else { return nil }
        let didDrag = hypot(point.x - start.x, point.y - start.y) >= Self.minimumDrag
        return didDrag || clickCount > 1 ? .highlight : .click
    }
}
