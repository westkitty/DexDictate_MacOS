import AppKit
import DexDictateKit
import SwiftUI

/// Shows translations without ever taking keyboard focus, so the chat box stays ready for typing
/// or the next dictation. Highlighted text has its own panel, which stays until it is closed;
/// speaking a reply must not replace it.
@MainActor
final class TranslationPanelController {
    private let reading = TranslationPanelWindow()
    private let notice = TranslationPanelWindow()
    private let shiftHighlightMonitor = ShiftHighlightMonitor()

    func start() {
        TranslationService.shared.presenter = { [weak self] in self?.show($0) }
        shiftHighlightMonitor.start()
        if UserDefaults.standard.bool(forKey: TranslationPreferences.speakKey)
            || UserDefaults.standard.bool(forKey: TranslationPreferences.selectionKey) {
            Task { await TranslationService.shared.refreshReadiness() }
        }
    }

    private func show(_ presentation: TranslationPresentation) {
        switch presentation {
        case .working, .selection:
            reading.show(presentation, avoiding: nil)
        case .message where reading.isWorking:
            // The highlighted text couldn't be translated, so this replaces "Translating…".
            reading.show(presentation, avoiding: nil)
        case .pasted, .message:
            notice.show(presentation, avoiding: reading.visibleFrame)
        }
    }
}

/// One floating panel and the rules for when it goes away.
@MainActor
private final class TranslationPanelWindow {
    private var panel: NSPanel?
    private var dismissMonitor: Any?
    private var autoDismiss: Task<Void, Never>?
    private var presentation: TranslationPresentation?

    var isWorking: Bool { presentation == .working }

    var visibleFrame: NSRect? {
        guard let panel, panel.isVisible else { return nil }
        return panel.frame
    }

    func show(_ presentation: TranslationPresentation, avoiding other: NSRect?) {
        let isUpdate = panel?.isVisible == true
        let panel = panel ?? makePanel()
        self.panel = panel
        self.presentation = presentation

        let content = FirstClickHostingView(
            rootView: TranslationPanelView(presentation: presentation, onClose: { [weak self] in self?.close() })
        )
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        place(panel, besidePointer: !isUpdate, avoiding: other)
        panel.orderFrontRegardless()

        installDismissMonitor()
        scheduleAutoDismiss(for: presentation)
    }

    private func close() {
        autoDismiss?.cancel()
        if let dismissMonitor { NSEvent.removeMonitor(dismissMonitor) }
        dismissMonitor = nil
        presentation = nil
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NeverKeyPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        return panel
    }

    private func place(_ panel: NSPanel, besidePointer: Bool, avoiding other: NSRect?) {
        let size = panel.frame.size
        let pointer = NSEvent.mouseLocation
        var origin = besidePointer
            ? NSPoint(x: pointer.x + 12, y: pointer.y - size.height - 12)
            : panel.frame.origin
        if let other, NSRect(origin: origin, size: size).intersects(other) {
            origin.y = other.minY - size.height - 8
        }
        let anchor = besidePointer ? pointer : origin
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            origin.x = max(visible.minX + 8, min(origin.x, visible.maxX - size.width - 8))
            // No room underneath the other panel: go above it.
            if let other, origin.y < visible.minY + 8 { origin.y = other.maxY + 8 }
            origin.y = max(visible.minY + 8, min(origin.y, visible.maxY - size.height - 8))
        }
        panel.setFrameOrigin(origin)
    }

    /// Esc closes the panel. A click elsewhere does too, except for highlighted text, which the
    /// user closes. This only observes; the click and the key still reach the app they were
    /// meant for.
    private func installDismissMonitor() {
        guard dismissMonitor == nil else { return }
        dismissMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            let isKey = event.type == .keyDown
            guard !isKey || event.keyCode == 0x35 else { return }
            MainActorAction.run {
                guard let self else { return }
                if !isKey, case .selection? = self.presentation { return }
                self.close()
            }
        }
    }

    private func scheduleAutoDismiss(for presentation: TranslationPresentation) {
        autoDismiss?.cancel()
        let seconds: Double
        switch presentation {
        case .working, .selection: return
        case .pasted: seconds = 6
        case .message: seconds = 8
        }
        autoDismiss = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.close()
        }
    }
}

private final class NeverKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The panel is never key, so without this the first click on Copy would be ignored.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct TranslationPanelView: View {
    let presentation: TranslationPresentation
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch presentation {
            case .working:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Translating…")
                }
            case .selection(let text, let timing, let wasShortened):
                translation(text, timing: timing)
                if wasShortened {
                    Text("Only the first 5,000 characters were translated.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Copy") {
                        TranscriptCopyAction.copy(text)
                        onClose()
                    }
                    Spacer()
                    Button("Close", action: onClose)
                }
                .controlSize(.small)
            case .pasted(let text, let timing):
                translation(text, timing: timing)
            case .message(let message):
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 340, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func translation(_ text: String, timing: TranslationTiming) -> some View {
        Text(timing.pair.targetName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
        if text.count > 600 {
            ScrollView { Text(text).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(height: 260)
        } else {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text(timing.summary)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}
