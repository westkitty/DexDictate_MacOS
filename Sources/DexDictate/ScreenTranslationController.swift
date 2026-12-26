import AppKit
import Combine
import DexDictateKit
import ScreenCaptureKit
import SwiftUI

/// Window → English: watches the one window the user picked and covers its foreign text with
/// English in red. Runs only between two presses of the hotkey.
@MainActor
final class ScreenTranslationController {
    private static let lookInterval: Duration = .milliseconds(350)
    private static let followInterval: Duration = .milliseconds(60)
    private static let maximumPixelWidth: CGFloat = 2600

    private let translator = ScreenTranslator()
    private let overlay = ScreenTranslationOverlay()
    private var tasks: [Task<Void, Never>] = []
    private var settingObserver: AnyCancellable?

    func toggle() {
        if !tasks.isEmpty {
            stop()
            say("Stopped translating the window.")
            return
        }
        guard TranslationPreferences.isScreenEnabled else { return }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            say("Allow DexDictate in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen DexDictate.")
            return
        }
        guard let window = PickedWindow.inFront() else {
            say("Click the window you want to translate, then press the hotkey.")
            return
        }
        start(window)
    }

    private func start(_ window: PickedWindow) {
        translator.onChange = { [weak self] in self?.overlay.show($0) }
        translator.onFailure = { [weak self] message in
            self?.stop()
            self?.say(message)
        }
        translator.onSlowStart = { [weak self] in
            self?.say("Getting a better text reader ready, which can take a few minutes. Until then, expect some mistakes.")
        }
        translator.onReaderStuck = { [weak self] in
            self?.say("The better text reader didn't start, so expect some mistakes. Quitting and reopening DexDictate may help.")
        }
        settingObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in if !TranslationPreferences.isScreenEnabled { self?.stop() } }
        tasks = [Task { [weak self] in await self?.look(at: window.id) }, Task { [weak self] in await self?.follow(window.id) }]
        say("Translating \(window.appName). Press \(TranslationPreferences.screenShortcut.displayString) to stop.")
    }

    private func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        settingObserver = nil
        translator.stop()
        overlay.close()
    }

    private func say(_ message: String) {
        TranslationService.shared.presenter?(.message(message))
    }

    /// Takes a picture of the window now and then. The overlay is a window of its own, so it is
    /// never in the picture.
    private func look(at id: CGWindowID) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw CocoaError(.featureUnsupported)
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            while !Task.isCancelled {
                if let place = PickedWindow.place(of: id), place.isOnScreen {
                    let image = try await SCScreenshotManager.captureImage(
                        contentFilter: filter, configuration: configuration(for: place.frame.size, scale: CGFloat(filter.pointPixelScale))
                    )
                    guard !Task.isCancelled else { return }
                    let state = TranscriptionEngine.shared.state
                    translator.update(
                        with: image, size: place.frame.size, isBusy: state == .listening || state == .transcribing
                    )
                }
                try await Task.sleep(for: Self.lookInterval)
            }
        } catch {
            guard !Task.isCancelled else { return }
            stop()
            say("DexDictate can't see that window. \(error.localizedDescription)")
        }
    }

    private func configuration(for size: CGSize, scale: CGFloat) -> SCStreamConfiguration {
        let scale = min(scale, Self.maximumPixelWidth / max(size.width, 1))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(size.width * scale))
        configuration.height = max(1, Int(size.height * scale))
        // The window can move to a display with another scale. Without this it may then fill only part
        // of the picture, and every label lands at the wrong size and position.
        configuration.scalesToFit = true
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        return configuration
    }

    /// Keeps the overlay on the window while it is moved, hidden or covered.
    private func follow(_ id: CGWindowID) async {
        while !Task.isCancelled {
            guard let place = PickedWindow.place(of: id) else {
                stop()
                return
            }
            overlay.place(over: place, windowID: id)
            try? await Task.sleep(for: Self.followInterval)
        }
    }
}

/// What macOS says about another app's window. Needs no permission.
struct PickedWindow {
    struct Place: Equatable {
        /// Measured from the top left of the main screen.
        let frame: CGRect
        let isOnScreen: Bool
    }

    let id: CGWindowID
    let appName: String

    /// The front window of the app the user is in.
    static func inFront() -> PickedWindow? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        // Front to back, so the first match is the one on top.
        let match = (windows as? [[String: Any]])?.first { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier,
                  info[kCGWindowLayer as String] as? Int == 0, let frame = frame(in: info) else { return false }
            return frame.width >= 150 && frame.height >= 100
        }
        guard let id = match?[kCGWindowNumber as String] as? CGWindowID else { return nil }
        return PickedWindow(id: id, appName: app.localizedName ?? "this window")
    }

    /// `nil` once the window has been closed.
    static func place(of id: CGWindowID) -> Place? {
        let windows = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]]
        guard let info = windows?.first, let frame = frame(in: info) else { return nil }
        return Place(frame: frame, isOnScreen: info[kCGWindowIsOnscreen as String] as? Bool ?? false)
    }

    private static func frame(in info: [String: Any]) -> CGRect? {
        (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
    }
}

/// The red English. Clicks and scrolling pass straight through to the window underneath.
@MainActor
private final class ScreenTranslationOverlay {
    private var panel: NSPanel?
    private var size = CGSize.zero
    private var labels: [ScreenTranslator.Label] = []

    func show(_ labels: [ScreenTranslator.Label]) {
        self.labels = labels
        draw()
    }

    func place(over place: PickedWindow.Place, windowID: CGWindowID) {
        let panel = panel ?? makePanel()
        self.panel = panel
        guard place.isOnScreen, !labels.isEmpty else {
            panel.orderOut(nil)
            return
        }
        if size != place.frame.size {
            size = place.frame.size
            draw()
        }
        // AppKit measures from the bottom of the main screen.
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let frame = NSRect(
            x: place.frame.minX, y: screenHeight - place.frame.maxY, width: size.width, height: size.height
        )
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        // Directly above that window, so whatever covers the window covers this too.
        panel.order(.above, relativeTo: Int(windowID))
    }

    func close() {
        labels = []
        panel?.orderOut(nil)
        panel?.contentView = nil
    }

    private func draw() {
        panel?.contentView = NSHostingView(rootView: ScreenLabelsView(labels: labels, size: size))
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.level = .normal
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        return panel
    }
}

struct ScreenLabelsView: View {
    let labels: [ScreenTranslator.Label]
    let size: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(labels) { label in
                let box = Self.frame(for: label, among: labels, in: size)
                Text(label.english)
                    .font(.system(size: max(9, label.source.fontSize), weight: .medium))
                    .minimumScaleFactor(0.5)
                    .foregroundStyle(Color(red: 0.78, green: 0, blue: 0.08))
                    .padding(.horizontal, 3)
                    .frame(width: box.width, height: box.height, alignment: label.source.isWrapped ? .topLeading : .leading)
                    // Solid, so the original can't show through and red stays readable on any colour.
                    .background(Color(red: 1, green: 0.94, blue: 0.94), in: RoundedRectangle(cornerRadius: 4))
                    .offset(x: box.minX, y: box.minY)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    /// Covers the original. English is often a little longer, so a single line may grow to the right,
    /// up to the next label. A paragraph has room to wrap, so it stays inside its own column.
    static func frame(
        for label: ScreenTranslator.Label, among labels: [ScreenTranslator.Label], in size: CGSize
    ) -> CGRect {
        let source = label.source
        let box = source.box.insetBy(dx: -3, dy: -2)
        guard !source.isWrapped else { return box }
        let next = labels.map(\.source.box)
            .filter { $0.minX >= source.box.maxX && $0.minY < box.maxY && $0.maxY > box.minY }
            .map { $0.minX - 3 }.min() ?? size.width
        let room = min(box.width * 1.25, min(next, size.width) - box.minX)
        let needed = ScreenText.width(of: label.english, fontSize: source.fontSize) + 8
        let height = max(box.height, source.fontSize * 1.2)
        return CGRect(
            x: box.minX, y: box.midY - height / 2, width: max(min(needed, room), box.width), height: height
        )
    }
}
