import AppKit
import ApplicationServices
import CoreGraphics
#if DEBUG
import os

private let log = Logger(subsystem: "io.github.sameercrestha.dockminimize", category: "auto-quit")
#endif

enum DockPinnedApps {
    struct Snapshot {
        let bundleIDs: Set<String>
        let bundlePaths: Set<String>
    }

    /// Reads the Dock's persistent apps list. Returns nil if preferences cannot be read so callers fail safe.
    static func snapshot() -> Snapshot? {
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        guard let persistent = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] else {
            return nil
        }

        // Finder is always pinned in the Dock even though it is omitted from persistent-apps.
        var bundleIDs: Set<String> = ["com.apple.finder"]
        var bundlePaths: Set<String> = []

        for item in persistent {
            guard let tileData = item["tile-data"] as? [String: Any] else { continue }
            if let bundleID = tileData["bundle-identifier"] as? String, !bundleID.isEmpty {
                bundleIDs.insert(bundleID)
            }
            if let fileData = tileData["file-data"] as? [String: Any],
               let urlString = fileData["_CFURLString"] as? String,
               let url = URL(string: urlString) {
                bundlePaths.insert(url.standardizedFileURL.path)
            }
        }

        return Snapshot(bundleIDs: bundleIDs, bundlePaths: bundlePaths)
    }

    static func isPinned(_ app: NSRunningApplication, in pinned: Snapshot) -> Bool {
        if let bundleID = app.bundleIdentifier, pinned.bundleIDs.contains(bundleID) {
            return true
        }
        if let path = app.bundleURL?.standardizedFileURL.path, pinned.bundlePaths.contains(path) {
            return true
        }
        return false
    }
}

/// Periodically checks running regular apps that are not pinned in the Dock and politely
/// quits any that remain with zero windows after a brief grace period.
final class AutoQuitMonitor {
    private enum WindowPresence {
        case hasWindows
        case noWindows
        case unknown
    }

    private let queue = DispatchQueue(label: "io.github.sameercrestha.dockminimize.autoquit", qos: .utility)

    // Main-thread state
    private var isRunning = false
    private var timer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []

    // Queue-owned state
    private var isChecking = false
    private var didInitialSweep = false
    private var seenOpenOnCurrentSpace: Set<pid_t> = []
    private var pendingQuitSince: [pid_t: Date] = [:]
    private var attemptedQuitPIDs: Set<pid_t> = []

    func start() {
        guard !isRunning else { return }
        isRunning = true

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                self?.checkNow()
            },
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                self?.queue.async {
                    self?.seenOpenOnCurrentSpace.remove(pid)
                    self?.pendingQuitSince.removeValue(forKey: pid)
                    self?.attemptedQuitPIDs.remove(pid)
                }
            },
            center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.queue.async {
                    // Switching Spaces hides windows on other Spaces from AXWindows; re-baseline on the new Space.
                    self?.seenOpenOnCurrentSpace.removeAll()
                    self?.pendingQuitSince.removeAll()
                }
            },
        ]

        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkNow()
        }
        timer.tolerance = 0.2
        self.timer = timer

        checkNow()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        timer?.invalidate()
        timer = nil

        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        queue.async {
            self.didInitialSweep = false
            self.seenOpenOnCurrentSpace.removeAll()
            self.pendingQuitSince.removeAll()
            self.attemptedQuitPIDs.removeAll()
        }
    }

    private func checkNow() {
        guard isRunning,
              Preferences.shared.autoQuitUnpinnedApps,
              Preferences.shared.isTrusted
        else { return }

        let excluded = Set(Preferences.shared.excludedBundleIDs)
        let currentPID = NSRunningApplication.current.processIdentifier
        let candidates = NSWorkspace.shared.runningApplications.filter { app in
            app.activationPolicy == .regular
                && !app.isTerminated
                && !app.isHidden
                && app.processIdentifier != currentPID
                && !(app.bundleIdentifier.map(excluded.contains) ?? false)
        }

        queue.async { [weak self] in
            self?.evaluate(candidates: candidates)
        }
    }

    private func evaluate(candidates: [NSRunningApplication]) {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        guard let pinned = DockPinnedApps.snapshot() else { return }

        let initialSweep = !didInitialSweep
        didInitialSweep = true
        let cgWindows = initialSweep
            ? (CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            : []

        let unpinned = candidates.filter { !DockPinnedApps.isPinned($0, in: pinned) }
        let unpinnedPIDs = Set(unpinned.map(\.processIdentifier))
        seenOpenOnCurrentSpace = seenOpenOnCurrentSpace.intersection(unpinnedPIDs)
        pendingQuitSince = pendingQuitSince.filter { unpinnedPIDs.contains($0.key) }

        let now = Date()
        for app in unpinned {
            let pid = app.processIdentifier
            switch windowPresence(pid: pid) {
            case .unknown:
                pendingQuitSince.removeValue(forKey: pid)

            case .hasWindows:
                seenOpenOnCurrentSpace.insert(pid)
                pendingQuitSince.removeValue(forKey: pid)
                attemptedQuitPIDs.remove(pid)

            case .noWindows:
                guard !attemptedQuitPIDs.contains(pid) else { continue }

                if seenOpenOnCurrentSpace.contains(pid) || pendingQuitSince[pid] != nil {
                    if let since = pendingQuitSince[pid] {
                        if now.timeIntervalSince(since) >= 1.0 {
                            pendingQuitSince.removeValue(forKey: pid)
                            seenOpenOnCurrentSpace.remove(pid)
                            attemptedQuitPIDs.insert(pid)
                            #if DEBUG
                            let appName = app.localizedName ?? "app"
                            log.notice("auto-quitting \(appName, privacy: .public) (pid \(pid)) with no open windows")
                            #endif
                            DispatchQueue.main.async {
                                guard Preferences.shared.autoQuitUnpinnedApps, !app.isTerminated, !app.isHidden else { return }
                                _ = app.terminate()
                            }
                        }
                    } else {
                        pendingQuitSince[pid] = now
                    }
                } else if initialSweep,
                          let launchDate = app.launchDate,
                          now.timeIntervalSince(launchDate) >= 5.0,
                          !hasPossibleCGWindow(pid: pid, in: cgWindows) {
                    pendingQuitSince[pid] = now
                }
            }
        }
    }

    private func windowPresence(pid: pid_t) -> WindowPresence {
        let appElement = AXUIElementCreateApplication(pid)
        guard let windows = appElement.elements(kAXWindowsAttribute) else {
            return .unknown
        }
        if !windows.isEmpty
            || appElement.attribute(kAXMainWindowAttribute) != nil
            || appElement.attribute(kAXFocusedWindowAttribute) != nil {
            return .hasWindows
        }
        return .noWindows
    }

    private func hasPossibleCGWindow(pid: pid_t, in cgWindows: [[String: Any]]) -> Bool {
        cgWindows.contains { window in
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? Double,
                  let height = bounds["Height"] as? Double
            else { return false }
            return width > 64 && height > 64
        }
    }
}
