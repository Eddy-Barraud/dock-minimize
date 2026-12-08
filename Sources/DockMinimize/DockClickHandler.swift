import AppKit
import ApplicationServices
#if DEBUG
import os

private let log = Logger(subsystem: "io.github.sameercrestha.dockminimize", category: "dock-click")
#endif

enum DockClickHandler {
    /// Runs on mouse down. Returns true when it acted, so the click must not reach the Dock.
    ///
    /// - App in front with open windows: minimize all of them.
    /// - App with all windows minimized: bring all of them back at once.
    /// - Anything else: the Dock handles the click as usual.
    static func handle(at point: CGPoint, dockPID: pid_t? = nil) -> Bool {
        guard let app = DockHitTest.runningApp(at: point, dockPID: dockPID),
              !app.isHidden,
              app.processIdentifier != NSRunningApplication.current.processIdentifier
        else { return false }
        #if DEBUG
        let name = app.localizedName ?? "app"
        #endif
        if Preferences.shared.isExcluded(app) {
            #if DEBUG
            log.notice("\(name, privacy: .public): excluded, Dock handles the click")
            #endif
            return false
        }

        let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        let shouldMinimize = Preferences.shared.isEnabled && isFrontmost
        let shouldRestore = Preferences.shared.restoreAllMinimized
        guard shouldMinimize || shouldRestore else {
            #if DEBUG
            log.notice("\(name, privacy: .public): front=\(isFrontmost), skipping AX window query")
            #endif
            return false
        }

        guard let windows = AppWindows.list(pid: app.processIdentifier) else {
            #if DEBUG
            log.notice("\(name, privacy: .public): could not read windows, Dock handles the click")
            #endif
            return false
        }
        #if DEBUG
        let state = "front=\(isFrontmost) open=\(windows.open.count) minimized=\(windows.minimized.count) otherOpen=\(windows.hasOtherOpen)"
        #endif

        if shouldMinimize, !windows.open.isEmpty {
            #if DEBUG
            log.notice("\(name, privacy: .public): \(state, privacy: .public) -> minimize")
            #endif
            WindowActions.minimize(windows.open, of: app)
            return true
        }
        if shouldRestore, windows.open.isEmpty, !windows.hasOtherOpen, !windows.minimized.isEmpty {
            #if DEBUG
            log.notice("\(name, privacy: .public): \(state, privacy: .public) -> unminimize")
            #endif
            WindowActions.unminimize(windows.minimized, of: app)
            return true
        }
        #if DEBUG
        log.notice("\(name, privacy: .public): \(state, privacy: .public) -> Dock handles the click")
        #endif
        return false
    }
}

enum DockHitTest {
    /// The running app whose Dock icon is under the point, or nil.
    static func runningApp(at point: CGPoint, dockPID: pid_t? = nil) -> NSRunningApplication? {
        guard let pid = dockPID ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else { return nil }

        // Hit-testing the Dock's own element only asks the Dock, never the app under the pointer.
        let dockElement = AXUIElementCreateApplication(pid)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(dockElement, Float(point.x), Float(point.y), &hit) == .success,
              let item = hit
        else { return nil }

        let attrs = item.attributes([kAXRoleAttribute, kAXSubroleAttribute, kAXURLAttribute])
        guard attrs[kAXRoleAttribute] as? String == "AXDockItem",
              attrs[kAXSubroleAttribute] as? String == "AXApplicationDockItem",
              let url = attrs[kAXURLAttribute] as? URL
        else { return nil }

        let apps = NSWorkspace.shared.runningApplications
        let path = url.standardizedFileURL.path
        if let app = apps.first(where: { $0.bundleURL?.standardizedFileURL.path == path }) { return app }
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else { return nil }
        return apps.first { $0.bundleIdentifier == bundleID }
    }
}

struct AppWindowList {
    let open: [AXUIElement]
    let minimized: [AXUIElement]
    let hasOtherOpen: Bool
}

enum AppWindows {
    /// Standard windows of the app categorized into minimizable open/minimized windows and other open windows. Nil when the app does not answer.
    static func list(pid: pid_t) -> AppWindowList? {
        guard let windows = AXUIElementCreateApplication(pid).elements(kAXWindowsAttribute) else { return nil }
        var open: [AXUIElement] = []
        var minimized: [AXUIElement] = []
        var hasOtherOpen = false

        for window in windows {
            let attrs = window.attributes([kAXSubroleAttribute, "AXFullScreen", kAXMinimizedAttribute])
            // Some apps (Safari, settings windows) use AXDialog for normal windows.
            let subrole = attrs[kAXSubroleAttribute] as? String
            guard subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole else { continue }

            if attrs["AXFullScreen"] as? Bool == true {
                hasOtherOpen = true
                continue
            }
            guard let isMinimized = attrs[kAXMinimizedAttribute] as? Bool else { continue }
            if !window.isSettable(kAXMinimizedAttribute) {
                if !isMinimized { hasOtherOpen = true }
                continue
            }
            if isMinimized {
                minimized.append(window)
            } else {
                open.append(window)
            }
        }
        return AppWindowList(open: open, minimized: minimized, hasOtherOpen: hasOtherOpen)
    }
}

enum WindowActions {
    private static let focusLock = NSLock()
    private static var lastFocusedByPID: [pid_t: AXUIElement] = [:]

    /// Minimizes background windows back-to-front first, then the focused window last
    /// so reopening restores focus to the window that was active.
    static func minimize(_ elements: [AXUIElement], of app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard let frontWindow = focusedWindow(for: pid, in: elements) else { return }
        let otherWindows = Array(elements.filter { !CFEqual($0, frontWindow) }.reversed())
        rememberLastFocused(frontWindow, for: pid)
        #if DEBUG
        let appName = app.localizedName ?? "app"
        #endif
        DispatchQueue.global(qos: .userInteractive).async {
            for window in otherWindows {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }
            if !otherWindows.isEmpty {
                Thread.sleep(forTimeInterval: 0.05)
            }
            AXUIElementSetAttributeValue(frontWindow, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            #if DEBUG
            log.notice("\(appName, privacy: .public): minimized \(elements.count) windows by AX (focused window last)")
            #endif
        }
    }

    /// Unminimizes every minimized window, reopening the last-minimized (frontmost) window last so it stays focused in front.
    static func unminimize(_ elements: [AXUIElement], of app: NSRunningApplication) {
        let pid = app.processIdentifier
        let remembered = takeLastFocused(for: pid).flatMap { target in elements.first { CFEqual($0, target) } }
        guard let frontWindow = remembered ?? elements.first else { return }
        let otherWindows = Array(elements.filter { !CFEqual($0, frontWindow) }.reversed())
        #if DEBUG
        let appName = app.localizedName ?? "app"
        #endif
        DispatchQueue.global(qos: .userInteractive).async {
            activate(app, pid: pid)
            for window in otherWindows {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            if !otherWindows.isEmpty {
                Thread.sleep(forTimeInterval: 0.05)
            }
            AXUIElementSetAttributeValue(frontWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementSetAttributeValue(frontWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(frontWindow, kAXRaiseAction as CFString)
            activateApp(app)
            #if DEBUG
            log.notice("\(appName, privacy: .public): unminimized \(elements.count) windows by AX")
            #endif
        }
    }

    private static func focusedWindow(for pid: pid_t, in elements: [AXUIElement]) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let target = appElement.attribute(attr),
               let match = elements.first(where: { CFEqual($0, target) }) {
                return match
            }
        }
        return elements.first
    }

    private static func rememberLastFocused(_ window: AXUIElement, for pid: pid_t) {
        focusLock.lock()
        defer { focusLock.unlock() }
        lastFocusedByPID[pid] = window
    }

    static func clearLastFocused(for pid: pid_t) {
        focusLock.lock()
        defer { focusLock.unlock() }
        lastFocusedByPID.removeValue(forKey: pid)
    }

    private static func takeLastFocused(for pid: pid_t) -> AXUIElement? {
        focusLock.lock()
        defer { focusLock.unlock() }
        return lastFocusedByPID.removeValue(forKey: pid)
    }

    private static func activateApp(_ app: NSRunningApplication) {
        if #available(macOS 14, *) {
            app.activate(options: .activateAllWindows)
        } else {
            app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        }
    }

    private static func activate(_ app: NSRunningApplication, pid: pid_t) {
        activateApp(app)
        AXUIElementSetAttributeValue(
            AXUIElementCreateApplication(pid),
            kAXFrontmostAttribute as CFString,
            kCFBooleanTrue
        )
    }
}
