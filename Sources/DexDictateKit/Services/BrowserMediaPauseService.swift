import AppKit

// MARK: - Session

public struct BrowserMediaPauseSession: Sendable {
    public struct BrowserEntry: Sendable {
        public let bundleIdentifier: String
        public let pausedCount: Int
        public let timedOut: Bool

        public init(bundleIdentifier: String, pausedCount: Int, timedOut: Bool = false) {
            self.bundleIdentifier = bundleIdentifier
            self.pausedCount = pausedCount
            self.timedOut = timedOut
        }
    }
    public let entries: [BrowserEntry]
    public var hasPausedMedia: Bool { entries.contains { $0.pausedCount > 0 } }
    public var hadAutomationTimeout: Bool { entries.contains(where: \.timedOut) }
    public init(entries: [BrowserEntry]) { self.entries = entries }
}

// MARK: - Protocol

public protocol BrowserMediaControlling: Sendable {
    func pauseIfNeeded() async -> BrowserMediaPauseSession?
    func resume(session: BrowserMediaPauseSession) async
}

// MARK: - Service

public final class BrowserMediaPauseService: BrowserMediaControlling {
    private struct ScriptExecutionResult: Sendable {
        let pausedCount: Int
        let timedOut: Bool
    }

    private final class ScriptResultGate: @unchecked Sendable {
        private let lock = NSLock()
        private var hasResolved = false
        private let continuation: CheckedContinuation<ScriptExecutionResult, Never>

        init(_ continuation: CheckedContinuation<ScriptExecutionResult, Never>) {
            self.continuation = continuation
        }

        @discardableResult
        func resolve(_ value: ScriptExecutionResult) -> Bool {
            let shouldResume = lock.withLock {
                guard !hasResolved else { return false }
                hasResolved = true
                return true
            }
            guard shouldResume else { return false }
            continuation.resume(returning: value)
            return true
        }
    }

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
        ("Microsoft Edge", "com.microsoft.edgemac")
    ]

    static let pauseScript: String = """
        (function(){
            var els = document.querySelectorAll('video,audio');
            var count = 0;
            for (var i = 0; i < els.length; i++) {
                var el = els[i];
                if (!el.paused && !el.ended) {
                    el.dataset.dexdictatePaused = 'true';
                    el.pause();
                    count++;
                }
            }
            return count;
        })()
        """

    static let resumeScript: String = """
        (function(){
            var els = document.querySelectorAll('video,audio');
            var count = 0;
            for (var i = 0; i < els.length; i++) {
                var el = els[i];
                if (el.dataset.dexdictatePaused === 'true') {
                    delete el.dataset.dexdictatePaused;
                    el.play();
                    count++;
                }
            }
            return count;
        })()
        """

    private let runningAppsProvider: RunningAppsProvider
    private let scriptRunner: ScriptRunner
    private let settingsProvider: @Sendable () -> Bool
    private let scriptTimeoutNanoseconds: UInt64

    static let defaultScriptTimeoutNanoseconds: UInt64 = 2_000_000_000

    public init(
        runningAppsProvider: @escaping RunningAppsProvider = { NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier) },
        scriptRunner: @escaping ScriptRunner = { await BrowserMediaPauseService.defaultScriptRunner($0) },
        settingsProvider: @escaping @Sendable () -> Bool = { false },
        scriptTimeoutNanoseconds: UInt64 = 2_000_000_000
    ) {
        self.runningAppsProvider = runningAppsProvider
        self.scriptRunner = scriptRunner
        self.settingsProvider = settingsProvider
        self.scriptTimeoutNanoseconds = scriptTimeoutNanoseconds
    }

    // MARK: - BrowserMediaControlling

    public func pauseIfNeeded() async -> BrowserMediaPauseSession? {
        guard settingsProvider() else { return nil }
        guard !isProtectedAppRunning() else {
            Safety.log("BrowserMediaPauseService: skipping pause — protected app is running", category: .audio)
            return nil
        }
        Safety.log("BrowserMediaPauseService: pause request started", category: .audio)
        var entries: [BrowserMediaPauseSession.BrowserEntry] = []
        for browser in Self.supportedBrowsers {
            guard isBrowserRunning(bundleID: browser.bundleID) else { continue }
            let result = await pauseMediaInBrowser(displayName: browser.displayName, bundleID: browser.bundleID)
            entries.append(.init(
                bundleIdentifier: browser.bundleID,
                pausedCount: result.pausedCount,
                timedOut: result.timedOut
            ))
        }
        guard !entries.isEmpty else { return nil }
        let total = entries.reduce(0) { $0 + $1.pausedCount }
        if total > 0 {
            Safety.log("BrowserMediaPauseService: paused \(total) media element(s) across browsers", category: .audio)
        }
        return BrowserMediaPauseSession(entries: entries)
    }

    public func resume(session: BrowserMediaPauseSession) async {
        guard session.hasPausedMedia else { return }
        for entry in session.entries where entry.pausedCount > 0 {
            guard let browser = Self.supportedBrowsers.first(where: { $0.bundleID == entry.bundleIdentifier }) else {
                Safety.log("BrowserMediaPauseService: resume skipped unknown bundleID \(entry.bundleIdentifier)", category: .audio)
                continue
            }
            _ = await resumeMediaInBrowser(displayName: browser.displayName, bundleID: browser.bundleID)
        }
    }

    // MARK: - Helpers

    private func isProtectedAppRunning() -> Bool {
        runningAppsProvider().contains { Self.protectedBundleIdentifiers.contains($0) }
    }

    private func isBrowserRunning(bundleID: String) -> Bool {
        runningAppsProvider().contains { $0 == bundleID }
    }

    private func pauseMediaInBrowser(displayName: String, bundleID: String) async -> ScriptExecutionResult {
        let script = appleScriptForAllTabs(bundleID: bundleID, js: Self.pauseScript)
        let result = await runScriptWithTimeout(script, displayName: displayName)
        if result.pausedCount > 0 {
            Safety.log("BrowserMediaPauseService: paused \(result.pausedCount) element(s) in \(displayName)", category: .audio)
        }
        return result
    }

    private func resumeMediaInBrowser(displayName: String, bundleID: String) async -> Int {
        let script = appleScriptForAllTabs(bundleID: bundleID, js: Self.resumeScript)
        let result = await runScriptWithTimeout(script, displayName: displayName)
        if result.pausedCount > 0 {
            Safety.log("BrowserMediaPauseService: resumed \(result.pausedCount) element(s) in \(displayName)", category: .audio)
        }
        return result.pausedCount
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
            tell application id "\(bundleID)"
                set totalCount to 0
                repeat with w in windows
                    repeat with t in tabs of w
                        try
                            set tabResult to execute t javascript "\(escaped)"
                            if class of tabResult is integer then
                                set totalCount to totalCount + tabResult
                            end if
                        end try
                    end repeat
                end repeat
                return totalCount
            end tell
            """
    }

    private func runScriptWithTimeout(_ script: String, displayName: String) async -> ScriptExecutionResult {
        await withCheckedContinuation { continuation in
            let gate = ScriptResultGate(continuation)
            let runner = scriptRunner
            let timeout = scriptTimeoutNanoseconds
            let runnerTask = Task.detached {
                gate.resolve(ScriptExecutionResult(pausedCount: await runner(script), timedOut: false))
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: timeout)
                if gate.resolve(ScriptExecutionResult(pausedCount: 0, timedOut: true)) {
                    runnerTask.cancel()
                    Safety.log(
                        "BrowserMediaPauseService: " + displayName + " automation timed out after " + String(timeout / 1_000_000) + "ms; continuing dictation without pausing media",
                        category: .audio
                    )
                }
            }
        }
    }

    // MARK: - Default Script Runner

    /// Runs an AppleScript string via `osascript` and returns the integer result (0 on any error).
    /// Uses Process rather than NSAppleScript to avoid Swift bridging issues with
    /// NSAppleEventDescriptor value accessors on macOS 26 / Swift 6.
    nonisolated public static func defaultScriptRunner(_ script: String) async -> Int {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script]
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                do {
                    try process.run()
                    let timeoutLock = NSLock()
                    var didTimeout = false
                    let timeoutWork = DispatchWorkItem {
                        let shouldTerminate = timeoutLock.withLock { () -> Bool in
                            guard !didTimeout else { return false }
                            didTimeout = true
                            return process.isRunning
                        }
                        if shouldTerminate {
                            process.terminate()
                        }
                    }
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(
                        deadline: .now() + .nanoseconds(Int(Self.defaultScriptTimeoutNanoseconds)),
                        execute: timeoutWork
                    )
                    process.waitUntilExit()
                    timeoutWork.cancel()
                    if timeoutLock.withLock({ didTimeout }) {
                        Safety.log(
                            "BrowserMediaPauseService: osascript exceeded \(Self.defaultScriptTimeoutNanoseconds / 1_000_000)ms and was terminated",
                            category: .audio
                        )
                    }
                    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let output = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(returning: Int(output) ?? 0)
                } catch {
                    Safety.log("BrowserMediaPauseService: osascript launch failed — \(error)", category: .audio)
                    continuation.resume(returning: 0)
                }
            }
        }
    }
}
