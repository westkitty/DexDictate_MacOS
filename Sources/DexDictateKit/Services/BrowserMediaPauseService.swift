import AppKit

// MARK: - Session

public struct BrowserMediaPauseSession: Sendable {
    public struct BrowserEntry: Sendable {
        public let bundleIdentifier: String
        public let pausedCount: Int
        public let needsCleanup: Bool

        public init(bundleIdentifier: String, pausedCount: Int, needsCleanup: Bool = false) {
            self.bundleIdentifier = bundleIdentifier
            self.pausedCount = pausedCount
            self.needsCleanup = needsCleanup
        }
    }
    public let entries: [BrowserEntry]
    public let leaseID: UUID
    public var hasPausedMedia: Bool { entries.contains { $0.pausedCount > 0 } }

    public init(entries: [BrowserEntry], leaseID: UUID = UUID()) {
        self.entries = entries
        self.leaseID = leaseID
    }
}

// MARK: - Protocol

public protocol BrowserMediaControlling: Sendable {
    func pauseIfNeeded() async -> BrowserMediaPauseSession?
    func resume(session: BrowserMediaPauseSession) async
}

// MARK: - Service

public final class BrowserMediaPauseService: BrowserMediaControlling {

    /// Returns the bundle identifiers of currently running applications.
    /// Changed from `[NSRunningApplication]` to `[String]` so tests can inject
    /// arbitrary bundle IDs without needing real system processes.
    public typealias RunningAppsProvider = @Sendable () -> [String]
    public typealias ScriptRunner = @Sendable (_ script: String) async -> Int

    public static let protectedBundleIdentifiers: Set<String> = ["us.zoom.xos"]

    // Safari excluded: it does not support `execute tab javascript` via AppleScript.
    static let supportedBrowsers: [(displayName: String, bundleID: String)] = [
        ("Google Chrome", "com.google.Chrome"),
        ("Brave Browser", "com.brave.Browser"),
        ("Microsoft Edge",  "com.microsoft.edgemac"),
    ]

    static let pauseScript: String = """
        (function(){
            if (Date.now() >= __DEX_DEADLINE__ ||
                /(^|[.])(zoom[.]us|teams[.]microsoft[.]com|meet[.]google[.]com|discord[.]com)$/i.test(location.hostname)) return 0;
            var key = '__dexDictatePause_' + '__DEX_LEASE__';
            var records = window[key] || (window[key] = []);
            var count = 0;
            for (var el of document.querySelectorAll('video,audio')) {
                if (Date.now() >= __DEX_DEADLINE__) break;
                if (el.paused || el.ended || el.srcObject) continue;
                try {
                    var record = { el: el, src: el.currentSrc, time: 0, played: false };
                    el.pause();
                    if (!el.paused) continue;
                    record.time = el.currentTime;
                    record.onPlay = (function(r) { return function() { r.played = true; }; })(record);
                    el.addEventListener('play', record.onPlay, {once: true});
                    records.push(record);
                    count++;
                } catch (_) {}
            }
            if (!records.length) delete window[key];
            return count;
        })()
        """

    static let resumeScript: String = """
        (function(){
            var key = '__dexDictatePause_' + '__DEX_LEASE__';
            var records = window[key] || [];
            delete window[key];
            var count = 0;
            for (var r of records) {
                var el = r.el;
                el.removeEventListener('play', r.onPlay);
                if (!el.isConnected || !el.paused || el.ended || el.srcObject || r.played ||
                    el.currentSrc !== r.src || Math.abs(el.currentTime - r.time) > 0.25) continue;
                try { Promise.resolve(el.play()).catch(function(){}); count++; } catch (_) {}
            }
            return count;
        })()
        """

    private let runningAppsProvider: RunningAppsProvider
    private let isInCall: @Sendable () -> Bool
    private let scriptRunner: ScriptRunner
    private let settingsProvider: @Sendable () -> Bool

    public init(
        runningAppsProvider: @escaping RunningAppsProvider = { NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier) },
        scriptRunner: @escaping ScriptRunner = { await BrowserMediaPauseService.defaultScriptRunner($0) },
        settingsProvider: @escaping @Sendable () -> Bool = { false },
        // If macOS can't say, assume a call rather than interrupt one.
        isInCall: @escaping @Sendable () -> Bool = { AudioProcessActivity.isActive(bundlePrefix: "us.zoom.") ?? true }
    ) {
        self.runningAppsProvider = runningAppsProvider
        self.scriptRunner = scriptRunner
        self.settingsProvider = settingsProvider
        self.isInCall = isInCall
    }

    // MARK: - BrowserMediaControlling

    public func pauseIfNeeded() async -> BrowserMediaPauseSession? {
        guard settingsProvider() else { return nil }
        guard !isProtectedAppInCall() else {
            Safety.log("BrowserMediaPauseService: skipping pause — Zoom is using audio", category: .audio)
            return nil
        }
        let leaseID = UUID()
        let deadline = Date().addingTimeInterval(1.4)
        let deadlineMillis = Int64(deadline.timeIntervalSince1970 * 1000)
        var entries: [BrowserMediaPauseSession.BrowserEntry] = []
        for browser in Self.supportedBrowsers {
            guard !Task.isCancelled, Date() < deadline, !isProtectedAppInCall() else { break }
            guard isBrowserRunning(bundleID: browser.bundleID) else { continue }
            let js = Self.pauseScript
                .replacingOccurrences(of: "__DEX_LEASE__", with: leaseID.uuidString)
                .replacingOccurrences(of: "__DEX_DEADLINE__", with: String(deadlineMillis))
            let code = await scriptRunner(appleScriptForAllTabs(bundleID: browser.bundleID, js: js))
            // An incomplete script may already have paused media in an earlier tab.
            entries.append(.init(bundleIdentifier: browser.bundleID, pausedCount: max(0, code), needsCleanup: code < 0))
        }
        guard !entries.isEmpty else { return nil }
        let total = entries.reduce(0) { $0 + $1.pausedCount }
        if total > 0 {
            Safety.log("BrowserMediaPauseService: paused \(total) media element(s) across browsers", category: .audio)
        }
        return BrowserMediaPauseSession(entries: entries, leaseID: leaseID)
    }

    public func resume(session: BrowserMediaPauseSession) async {
        for entry in session.entries where entry.pausedCount > 0 || entry.needsCleanup {
            guard let browser = Self.supportedBrowsers.first(where: { $0.bundleID == entry.bundleIdentifier }) else {
                Safety.log("BrowserMediaPauseService: resume skipped unknown bundleID \(entry.bundleIdentifier)", category: .audio)
                continue
            }
            guard isBrowserRunning(bundleID: browser.bundleID) else { continue }
            let js = Self.resumeScript.replacingOccurrences(of: "__DEX_LEASE__", with: session.leaseID.uuidString)
            _ = await scriptRunner(appleScriptForAllTabs(bundleID: browser.bundleID, js: js))
        }
    }

    // MARK: - Helpers

    /// Zoom being open isn't enough: it has to be using the microphone or playing sound.
    private func isProtectedAppInCall() -> Bool {
        runningAppsProvider().contains { Self.protectedBundleIdentifiers.contains($0) } && isInCall()
    }

    private func isBrowserRunning(bundleID: String) -> Bool {
        runningAppsProvider().contains { $0 == bundleID }
    }

    private func appleScriptForAllTabs(bundleID: String, js: String) -> String {
        // Escape order matters: backslashes first, then newlines (AppleScript string
        // literals cannot span lines), then double-quotes.
        let escaped = js
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
            if application id "\(bundleID)" is not running then return 0
            tell application id "\(bundleID)"
                set totalCount to 0
                set hadTabError to false
                repeat with w in windows
                    repeat with t in tabs of w
                        try
                            with timeout of 1 second
                                set tabResult to execute t javascript "\(escaped)"
                            end timeout
                            if class of tabResult is integer then
                                set totalCount to totalCount + tabResult
                            end if
                        on error
                            set hadTabError to true
                        end try
                    end repeat
                end repeat
                if hadTabError then return -1
                return totalCount
            end tell
            """
    }

    // MARK: - Default Script Runner

    /// Returns a nonnegative paused count, or -1 when a partial result is possible.
    /// Uses Process rather than NSAppleScript to avoid Swift bridging issues with
    /// NSAppleEventDescriptor value accessors on macOS 26 / Swift 6.
    nonisolated public static func defaultScriptRunner(_ script: String) async -> Int {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script]
                let stdoutPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let deadline = DispatchTime.now() + .milliseconds(1400)
                    while process.isRunning && DispatchTime.now() < deadline {
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                    guard !process.isRunning else {
                        process.terminate()
                        continuation.resume(returning: -1)
                        return
                    }
                    guard process.terminationStatus == 0 else {
                        continuation.resume(returning: -1)
                        return
                    }
                    let data = stdoutPipe.fileHandleForReading.readData(ofLength: 64)
                    let output = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(returning: Int(output) ?? -1)
                } catch {
                    Safety.log("BrowserMediaPauseService: osascript launch failed — \(error)", category: .audio)
                    continuation.resume(returning: -1)
                }
            }
        }
    }
}
