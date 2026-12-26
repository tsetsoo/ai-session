#if os(macOS)
import AppKit

/// Keeps one copy of the installed app running: the one started last, which after an update is
/// the new build. `open -n` (the updater uses it) and a reopen during an update get around
/// macOS's own check.
enum SingleInstance {
    /// Quits the copies that started before this one, and force-quits any still there after
    /// `patience`. Conversations run in tmux, so they are not affected.
    /// `isInstalled` says which bundles count, so development and test builds are left alone.
    static func quitOlderCopies(
        bundleID: String, patience: Duration = .seconds(10), isInstalled: (URL) -> Bool
    ) async {
        let current = NSRunningApplication.current
        let older = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter {
            $0.processIdentifier != current.processIdentifier && !$0.isTerminated
                && startedBefore($0, current) && ($0.bundleURL.map(isInstalled) ?? false)
        }
        guard !older.isEmpty else { return }
        for app in older { _ = app.terminate() }
        let deadline = ContinuousClock.now + patience
        while older.contains(where: isRunning), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(200))
        }
        for app in older where isRunning(app) { _ = app.forceTerminate() }
    }

    /// A strict order, so two copies starting together never quit each other.
    private static func startedBefore(_ one: NSRunningApplication, _ other: NSRunningApplication) -> Bool {
        (one.launchDate ?? .distantPast, one.processIdentifier) < (other.launchDate ?? .distantPast, other.processIdentifier)
    }

    private static func isRunning(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && kill(app.processIdentifier, 0) == 0
    }
}
#endif
