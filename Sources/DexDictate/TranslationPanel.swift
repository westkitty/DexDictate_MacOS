import AppKit
import DexDictateKit
import SwiftUI

/// Shows translations without ever taking keyboard focus, so the chat box stays ready for typing
/// or the next dictation. Highlighted text is collected in its own panel, which stays until it is
/// closed; speaking a reply must not replace it.
@MainActor
final class TranslationPanelController {
    private let readingPanel = TranslationPanelWindow()
    private let noticePanel = TranslationPanelWindow()
    private let shiftHighlightMonitor = ShiftHighlightMonitor()
    private let screenTranslation = ScreenTranslationController()
    private var readingList = TranslationReadingList()
    private var readingTimer: Task<Void, Never>?
    private var noticeTimer: Task<Void, Never>?
    private var isSpeaking = false
    /// Esc hides the live text until the next recording.
    private var isLiveHidden = false

    func start() {
        TranslationService.shared.presenter = { [weak self] in self?.show($0) }
        shiftHighlightMonitor.start()
        TranslationService.shared.toggleScreen = { [weak self] in self?.screenTranslation.toggle() }
        readingPanel.onClickElsewhere = { [weak self] in
            // With translations in it, only the user closes this panel.
            if self?.readingList.entries.isEmpty == true { self?.closeReading() }
        }
        readingPanel.onEscape = { [weak self] in self?.closeReading() }
        noticePanel.onClickElsewhere = { [weak self] in
            // Clicking into the chat box while speaking must not hide the live text.
            if self?.isSpeaking == false { self?.noticePanel.close() }
        }
        noticePanel.onEscape = { [weak self] in
            self?.isLiveHidden = self?.isSpeaking == true
            self?.noticePanel.close()
        }

        if UserDefaults.standard.bool(forKey: TranslationPreferences.speakKey)
            || UserDefaults.standard.bool(forKey: TranslationPreferences.selectionKey)
            || TranslationPreferences.isScreenEnabled {
            Task { await TranslationService.shared.refreshReadiness() }
        }
    }

    private func show(_ presentation: TranslationPresentation) {
        switch presentation {
        case .working, .selection:
            addToReadingList(presentation)
        case .message where readingList.isWorking:
            // The highlighted text couldn't be translated, so this replaces "Translating…".
            addToReadingList(presentation)
        case .live(let english, let translation, let pair):
            isSpeaking = true
            guard !isLiveHidden else { return }
            showNotice(SpokenTranslationView(english: english, translation: translation, pair: pair), for: nil)
        case .liveEnded:
            isSpeaking = false
            isLiveHidden = false
            closeNotice(after: 1)
        case .pasted(let english, let text, let timing):
            showNotice(
                SpokenTranslationView(english: english, translation: text, pair: timing.pair, timing: timing), for: 10
            )
        case .message(let message):
            showNotice(Text(message).fixedSize(horizontal: false, vertical: true), for: 8)
        }
    }

    private func addToReadingList(_ presentation: TranslationPresentation) {
        readingList.add(presentation)
        showReadingList()

        readingTimer?.cancel()
        guard readingList.problem != nil else { return }
        readingTimer = after(seconds: 8) { [weak self] in
            guard let self else { return }
            self.readingList.clearProblem()
            if self.readingList.entries.isEmpty { self.closeReading() } else { self.showReadingList() }
        }
    }

    private func showReadingList() {
        readingPanel.show(ReadingListView(list: readingList) { [weak self] in self?.closeReading() })
    }

    private func closeReading() {
        readingTimer?.cancel()
        readingList = TranslationReadingList()
        readingPanel.close()
    }

    /// `nil` keeps it open until something replaces or closes it.
    private func showNotice(_ content: some View, for seconds: Double?) {
        noticePanel.show(content, avoiding: readingPanel.visibleFrame)
        noticeTimer?.cancel()
        if let seconds { closeNotice(after: seconds) }
    }

    private func closeNotice(after seconds: Double) {
        noticeTimer?.cancel()
        noticeTimer = after(seconds: seconds) { [weak self] in self?.noticePanel.close() }
    }

    private func after(seconds: Double, _ action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { action() }
        }
    }
}

/// One floating panel. Its owner decides what a click elsewhere or Esc does.
@MainActor
private final class TranslationPanelWindow {
    var onClickElsewhere: (() -> Void)?
    var onEscape: (() -> Void)?
    private var panel: NSPanel?
    private var dismissMonitor: Any?

    var visibleFrame: NSRect? {
        guard let panel, panel.isVisible else { return nil }
        return panel.frame
    }

    func show(_ content: some View, avoiding other: NSRect? = nil) {
        let previousFrame = visibleFrame
        let panel = panel ?? makePanel()
        self.panel = panel

        let hosting = FirstClickHostingView(
            rootView: content
                .padding(12)
                .frame(width: 340, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        )
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        place(panel, replacing: previousFrame, avoiding: other)
        panel.orderFrontRegardless()
        installDismissMonitor()
    }

    func close() {
        if let dismissMonitor { NSEvent.removeMonitor(dismissMonitor) }
        dismissMonitor = nil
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

    /// A new panel opens beside the pointer. One that is already open keeps its top left corner,
    /// so it stays where the user put it while it grows.
    private func place(_ panel: NSPanel, replacing previous: NSRect?, avoiding other: NSRect?) {
        let size = panel.frame.size
        let pointer = NSEvent.mouseLocation
        var origin = previous.map { NSPoint(x: $0.minX, y: $0.maxY - size.height) }
            ?? NSPoint(x: pointer.x + 12, y: pointer.y - size.height - 12)
        if let other, NSRect(origin: origin, size: size).intersects(other) {
            origin.y = other.minY - size.height - 8
        }
        let anchor = previous.map { NSPoint(x: $0.midX, y: $0.midY) } ?? pointer
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            origin.x = max(visible.minX + 8, min(origin.x, visible.maxX - size.width - 8))
            // No room underneath the other panel: go above it.
            if let other, origin.y < visible.minY + 8 { origin.y = other.maxY + 8 }
            origin.y = max(visible.minY + 8, min(origin.y, visible.maxY - size.height - 8))
        }
        panel.setFrameOrigin(origin)
    }

    /// This only observes; the click and the key still reach the app they were meant for.
    private func installDismissMonitor() {
        guard dismissMonitor == nil else { return }
        dismissMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            let isKey = event.type == .keyDown
            guard !isKey || event.keyCode == 0x35 else { return }
            MainActorAction.run { isKey ? self?.onEscape?() : self?.onClickElsewhere?() }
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

/// Every translation since the panel was opened, newest at the bottom.
private struct ReadingListView: View {
    let list: TranslationReadingList
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !list.entries.isEmpty {
                NewestLastScroller(maximumHeight: 360) { entries }
            }
            if list.isWorking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Translating…")
                }
            }
            if let problem = list.problem {
                Text(problem)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !list.entries.isEmpty {
                HStack {
                    if list.entries.count > 1 {
                        Button("Copy All") {
                            TranscriptCopyAction.copy(list.entries.map(\.text).joined(separator: "\n"))
                        }
                    }
                    Spacer()
                    Button("Close", action: onClose)
                }
                .controlSize(.small)
            }
        }
    }

    private var entries: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(list.entries) { entry in
                if entry.id != list.entries.first?.id { Divider() }
                ReadingEntryView(entry: entry)
            }
        }
    }
}

/// Grows with its content up to a limit, then scrolls and stays at the end.
private struct NewestLastScroller<Content: View>: View {
    let maximumHeight: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView { sized }
            .defaultScrollAnchor(.bottom)
            .frame(height: min(NSHostingView(rootView: sized).fittingSize.height, maximumHeight))
    }

    private var sized: some View {
        content.frame(width: 316, alignment: .leading)
    }
}

private struct ReadingEntryView: View {
    let entry: TranslationReadingList.Entry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.original)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Text(entry.text)
                .fixedSize(horizontal: false, vertical: true)
            if entry.wasShortened {
                Text("Only the first 5,000 characters were translated.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text(entry.timing.summary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Copy") { TranscriptCopyAction.copy(entry.text) }
                    .controlSize(.mini)
            }
        }
    }
}

/// What the user is saying, or has just said, in both languages.
private struct SpokenTranslationView: View {
    let english: String
    let translation: String
    let pair: TranslationPair
    /// Set once it has been pasted.
    var timing: TranslationTiming?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            section("English", english)
            Divider()
            section(pair.targetName, translation.isEmpty ? "…" : translation)
            if let timing {
                Text(timing.summary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            NewestLastScroller(maximumHeight: 130) {
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
