import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
#if DEBUG
import os

private let log = Logger(subsystem: "io.github.sameercrestha.dockminimize", category: "auto-quit")
#endif

enum DockPinnedApps {
    struct Snapshot {
        let bundleIDs: Set<String>
        let bundlePaths: Set<String>
    }

    private struct PlistMtime: Equatable {
        let sec: Int
        let nsec: Int
    }

    private static let cacheLock = NSLock()
    private static var cachedSnapshot: Snapshot?
    private static var cachedMtime: PlistMtime?
    private static var cachedAt: Date = .distantPast
    private static let cacheTTL: TimeInterval = 10.0
    private static let dockPlistPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/Preferences/com.apple.dock.plist")

    static func invalidateCache() {
        cacheLock.lock()
        cachedSnapshot = nil
        cachedMtime = nil
        cachedAt = .distantPast
        cacheLock.unlock()
    }

    /// Reads the Dock's persistent apps list, reusing a cached snapshot when the Dock plist
    /// has not changed on disk within the cache window. Returns nil if preferences cannot be read.
    static func snapshot(forceRefresh: Bool = false) -> Snapshot? {
        let currentMtime = plistMtime()
        let now = Date()

        if !forceRefresh {
            cacheLock.lock()
            if let cached = cachedSnapshot,
               currentMtime != nil,
               currentMtime == cachedMtime,
               now.timeIntervalSince(cachedAt) < cacheTTL {
                cacheLock.unlock()
                return cached
            }
            cacheLock.unlock()
        }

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

        let snapshot = Snapshot(bundleIDs: bundleIDs, bundlePaths: bundlePaths)
        cacheLock.lock()
        cachedSnapshot = snapshot
        cachedMtime = currentMtime
        cachedAt = now
        cacheLock.unlock()
        return snapshot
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

    private static func plistMtime() -> PlistMtime? {
        var st = stat()
        guard stat(dockPlistPath, &st) == 0 else { return nil }
        return PlistMtime(sec: st.st_mtimespec.tv_sec, nsec: st.st_mtimespec.tv_nsec)
    }
}

/// Event-driven monitor that watches unpinned regular apps via passive AXObservers and
/// NSWorkspace notifications, politely quitting any that remain with zero windows after
/// a brief grace period. Uses zero periodic timers when idle.
final class AutoQuitMonitor {
    private enum WindowPresence {
        case hasWindows([AXUIElement])
        case noWindows
        case unknown
    }

    private final class AppObserverEntry {
        let pid: pid_t
        let observer: AXObserver
        let appElement: AXUIElement
        var watchedWindows: [AXUIElement] = []

        init(pid: pid_t, observer: AXObserver, appElement: AXUIElement) {
            self.pid = pid
            self.observer = observer
            self.appElement = appElement
        }
    }

    private static let graceInterval: TimeInterval = 1.0
    private static let launchRetryDelay: TimeInterval = 1.5

    private let queue = DispatchQueue(label: "io.github.sameercrestha.dockminimize.autoquit", qos: .utility)

    // Main-thread state
    private var isRunning = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var observersByPID: [pid_t: AppObserverEntry] = [:]

    // Queue-owned state
    private var seenOpenOnCurrentSpace: Set<pid_t> = []
    private var attemptedQuitPIDs: Set<pid_t> = []
    private var pendingQuitWorkItems: [pid_t: DispatchWorkItem] = [:]
    private var pendingRetryWorkItems: [pid_t: DispatchWorkItem] = [:]

    deinit {
        stop()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                if app.bundleIdentifier == "com.apple.dock" {
                    DockPinnedApps.invalidateCache()
                    return
                }
                self?.checkSingleApp(app, retryIfUnknown: true)
            },
            center.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.checkSingleApp(app, retryIfUnknown: false)
            },
            center.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.checkSingleApp(app, retryIfUnknown: false)
            },
            center.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                self?.queue.async {
                    self?.cancelPendingQuit(for: pid)
                }
            },
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                self?.removeObserver(for: pid)
                self?.queue.async {
                    self?.cancelPendingQuit(for: pid)
                    self?.cancelPendingRetry(for: pid)
                    self?.seenOpenOnCurrentSpace.remove(pid)
                    self?.attemptedQuitPIDs.remove(pid)
                }
            },
            center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.handleSpaceChange()
            },
        ]

        sweepAll(initialSweep: true)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        removeAllObservers()

        queue.async {
            for item in self.pendingQuitWorkItems.values { item.cancel() }
            self.pendingQuitWorkItems.removeAll()
            for item in self.pendingRetryWorkItems.values { item.cancel() }
            self.pendingRetryWorkItems.removeAll()
            self.seenOpenOnCurrentSpace.removeAll()
            self.attemptedQuitPIDs.removeAll()
        }
    }

    // MARK: - Main-Thread Eligibility & Sweeps

    private func isEligibleCandidate(_ app: NSRunningApplication) -> Bool {
        app.activationPolicy == .regular
            && !app.isTerminated
            && !app.isHidden
            && app.processIdentifier != NSRunningApplication.current.processIdentifier
            && !Preferences.shared.isExcluded(app)
    }

    private func sweepAll(initialSweep: Bool) {
        guard isRunning,
              Preferences.shared.autoQuitUnpinnedApps,
              Preferences.shared.isTrusted
        else { return }

        let candidates = NSWorkspace.shared.runningApplications.filter(isEligibleCandidate)
        queue.async { [weak self] in
            self?.evaluateSweep(candidates: candidates, initialSweep: initialSweep)
        }
    }

    private func checkSingleApp(_ app: NSRunningApplication, retryIfUnknown: Bool) {
        guard isRunning,
              Preferences.shared.autoQuitUnpinnedApps,
              Preferences.shared.isTrusted,
              isEligibleCandidate(app)
        else { return }

        queue.async { [weak self] in
            guard let self, let pinned = DockPinnedApps.snapshot() else { return }
            self.evaluateSingle(
                app: app,
                pinned: pinned,
                initialSweep: false,
                cgWindows: [],
                retryIfUnknown: retryIfUnknown
            )
        }
    }

    private func handleSpaceChange() {
        guard isRunning else { return }
        let candidates = NSWorkspace.shared.runningApplications.filter(isEligibleCandidate)
        queue.async { [weak self] in
            guard let self else { return }
            // Switching Spaces hides windows on other Spaces from AXWindows; re-baseline on the new Space.
            for item in self.pendingQuitWorkItems.values { item.cancel() }
            self.pendingQuitWorkItems.removeAll()
            self.seenOpenOnCurrentSpace.removeAll()
            self.evaluateSweep(candidates: candidates, initialSweep: false)
        }
    }

    // MARK: - Background Evaluation

    private func evaluateSweep(candidates: [NSRunningApplication], initialSweep: Bool) {
        guard let pinned = DockPinnedApps.snapshot() else { return }

        let cgWindows = initialSweep
            ? (CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            : []

        let unpinned = candidates.filter { !DockPinnedApps.isPinned($0, in: pinned) }
        let unpinnedPIDs = Set(unpinned.map(\.processIdentifier))
        seenOpenOnCurrentSpace = seenOpenOnCurrentSpace.intersection(unpinnedPIDs)
        for pid in Array(pendingQuitWorkItems.keys) where !unpinnedPIDs.contains(pid) {
            cancelPendingQuit(for: pid)
        }

        DispatchQueue.main.async { [weak self] in
            self?.pruneObservers(keeping: unpinnedPIDs)
        }

        for app in unpinned {
            evaluateSingle(
                app: app,
                pinned: pinned,
                initialSweep: initialSweep,
                cgWindows: cgWindows,
                retryIfUnknown: false
            )
        }
    }

    private func evaluateSingle(
        app: NSRunningApplication,
        pinned: DockPinnedApps.Snapshot,
        initialSweep: Bool,
        cgWindows: [[String: Any]],
        retryIfUnknown: Bool
    ) {
        let pid = app.processIdentifier
        if DockPinnedApps.isPinned(app, in: pinned) {
            cancelPendingQuit(for: pid)
            DispatchQueue.main.async { [weak self] in
                self?.removeObserver(for: pid)
            }
            return
        }

        switch windowPresence(pid: pid) {
        case .unknown:
            cancelPendingQuit(for: pid)
            if retryIfUnknown {
                scheduleLaunchRetry(for: app)
            }

        case .hasWindows(let windows):
            cancelPendingRetry(for: pid)
            cancelPendingQuit(for: pid)
            seenOpenOnCurrentSpace.insert(pid)
            attemptedQuitPIDs.remove(pid)
            DispatchQueue.main.async { [weak self] in
                self?.ensureObserver(for: pid, windows: windows)
            }

        case .noWindows:
            cancelPendingRetry(for: pid)
            DispatchQueue.main.async { [weak self] in
                self?.ensureObserver(for: pid, windows: [])
            }
            guard !attemptedQuitPIDs.contains(pid) else { return }

            if seenOpenOnCurrentSpace.contains(pid) {
                scheduleGraceQuit(for: app)
            } else if initialSweep,
                      let launchDate = app.launchDate,
                      Date().timeIntervalSince(launchDate) >= 5.0,
                      !hasPossibleCGWindow(pid: pid, in: cgWindows) {
                scheduleGraceQuit(for: app)
            }
        }
    }

    private func scheduleGraceQuit(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pendingQuitWorkItems[pid] == nil else { return }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingQuitWorkItems.removeValue(forKey: pid)
            guard !self.attemptedQuitPIDs.contains(pid) else { return }

            // Always verify pinned status freshly before terminating so a newly pinned app is never quit.
            guard let pinned = DockPinnedApps.snapshot(forceRefresh: true),
                  !DockPinnedApps.isPinned(app, in: pinned)
            else {
                DispatchQueue.main.async { [weak self] in
                    self?.removeObserver(for: pid)
                }
                return
            }

            switch self.windowPresence(pid: pid) {
            case .hasWindows(let windows):
                self.seenOpenOnCurrentSpace.insert(pid)
                self.attemptedQuitPIDs.remove(pid)
                DispatchQueue.main.async { [weak self] in
                    self?.ensureObserver(for: pid, windows: windows)
                }

            case .unknown:
                break

            case .noWindows:
                self.seenOpenOnCurrentSpace.remove(pid)
                self.attemptedQuitPIDs.insert(pid)
                #if DEBUG
                let appName = app.localizedName ?? "app"
                log.notice("auto-quitting \(appName, privacy: .public) (pid \(pid)) with no open windows")
                #endif
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.isRunning,
                          Preferences.shared.autoQuitUnpinnedApps,
                          !Preferences.shared.isExcluded(app),
                          !app.isTerminated,
                          !app.isHidden
                    else { return }
                    _ = app.terminate()
                }
            }
        }
        pendingQuitWorkItems[pid] = item
        queue.asyncAfter(deadline: .now() + Self.graceInterval, execute: item)
    }

    private func scheduleLaunchRetry(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pendingRetryWorkItems[pid] == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRetryWorkItems.removeValue(forKey: pid)
            DispatchQueue.main.async { [weak self] in
                self?.checkSingleApp(app, retryIfUnknown: false)
            }
        }
        pendingRetryWorkItems[pid] = item
        queue.asyncAfter(deadline: .now() + Self.launchRetryDelay, execute: item)
    }

    private func cancelPendingQuit(for pid: pid_t) {
        pendingQuitWorkItems.removeValue(forKey: pid)?.cancel()
    }

    private func cancelPendingRetry(for pid: pid_t) {
        pendingRetryWorkItems.removeValue(forKey: pid)?.cancel()
    }

    // MARK: - Passive AXObserver Management (Main Thread)

    private func ensureObserver(for pid: pid_t, windows: [AXUIElement]) {
        guard isRunning else { return }

        let entry: AppObserverEntry
        if let existing = observersByPID[pid] {
            entry = existing
        } else {
            var created: AXObserver?
            guard AXObserverCreate(pid, autoQuitAXCallback, &created) == .success,
                  let observer = created
            else { return }

            let appElement = AXUIElementCreateApplication(pid)
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            AXObserverAddNotification(observer, appElement, kAXWindowCreatedNotification as CFString, refcon)
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)

            entry = AppObserverEntry(pid: pid, observer: observer, appElement: appElement)
            observersByPID[pid] = entry
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for window in windows {
            if !entry.watchedWindows.contains(where: { CFEqual($0, window) }) {
                if AXObserverAddNotification(entry.observer, window, kAXUIElementDestroyedNotification as CFString, refcon) == .success {
                    entry.watchedWindows.append(window)
                }
            }
        }
    }

    private func removeObserver(for pid: pid_t) {
        guard let entry = observersByPID.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(entry.observer), .commonModes)
    }

    private func removeAllObservers() {
        for entry in observersByPID.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(entry.observer), .commonModes)
        }
        observersByPID.removeAll()
    }

    private func pruneObservers(keeping activePIDs: Set<pid_t>) {
        for pid in Array(observersByPID.keys) where !activePIDs.contains(pid) {
            removeObserver(for: pid)
        }
    }

    fileprivate func handleAXNotification(_ notification: CFString, element: AXUIElement) {
        guard isRunning else { return }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid != 0 else { return }

        let name = notification as String
        if name == kAXWindowCreatedNotification {
            if let entry = observersByPID[pid],
               !entry.watchedWindows.contains(where: { CFEqual($0, element) }) {
                let refcon = Unmanaged.passUnretained(self).toOpaque()
                if AXObserverAddNotification(entry.observer, element, kAXUIElementDestroyedNotification as CFString, refcon) == .success {
                    entry.watchedWindows.append(element)
                }
            }
            queue.async { [weak self] in
                self?.cancelPendingQuit(for: pid)
                self?.seenOpenOnCurrentSpace.insert(pid)
                self?.attemptedQuitPIDs.remove(pid)
            }
        } else if name == kAXUIElementDestroyedNotification {
            if let entry = observersByPID[pid] {
                entry.watchedWindows.removeAll { CFEqual($0, element) }
            }
            if let app = NSRunningApplication(processIdentifier: pid) {
                checkSingleApp(app, retryIfUnknown: false)
            }
        }
    }

    // MARK: - Window Inspection

    private func windowPresence(pid: pid_t) -> WindowPresence {
        let appElement = AXUIElementCreateApplication(pid)
        guard let windows = appElement.elements(kAXWindowsAttribute) else {
            return .unknown
        }
        if !windows.isEmpty {
            return .hasWindows(windows)
        }
        let fallback = appElement.attributes([kAXMainWindowAttribute, kAXFocusedWindowAttribute])
        if !fallback.isEmpty {
            return .hasWindows([])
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

private func autoQuitAXCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let monitor = Unmanaged<AutoQuitMonitor>.fromOpaque(refcon).takeUnretainedValue()
    monitor.handleAXNotification(notification, element: element)
}
