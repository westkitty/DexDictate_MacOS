import AppKit
import DexDictateKit

/// Translates text highlighted with ⇧ held. It only observes the mouse; every click still
/// reaches the app it was meant for.
@MainActor
final class ShiftHighlightMonitor {
    private var monitor: Any?
    private var tracker = ShiftHighlightTracker()

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            let isDown = event.type == .leftMouseDown
            let isShiftHeld = event.modifierFlags.contains(.shift)
            let clickCount = event.clickCount
            let point = NSEvent.mouseLocation
            MainActorAction.run {
                self?.handle(isDown: isDown, at: point, isShiftHeld: isShiftHeld, clickCount: clickCount)
            }
        }
    }

    private func handle(isDown: Bool, at point: CGPoint, isShiftHeld: Bool, clickCount: Int) {
        if isDown {
            tracker.mouseDown(at: point)
            return
        }
        guard let gesture = tracker.mouseUp(at: point, isShiftHeld: isShiftHeld, clickCount: clickCount),
              TranslationPreferences.isShiftHighlightEnabled else { return }
        // Copy is only worth trying when text was probably highlighted. In Finder it copies files.
        let isFinder = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
        Task {
            await SelectionTranslationController.shared.translateHighlight(
                allowingCopy: gesture == .highlight && !isFinder
            )
        }
    }
}
