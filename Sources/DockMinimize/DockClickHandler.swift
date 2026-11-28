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
    static func handle(at point: CGPoint) -> Bool {
        guard let app = DockHitTest.runningApp(at: point),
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

        guard let windows = AppWindows.list(pid: app.processIdentifier) else {
            #if DEBUG
            log.notice("\(name, privacy: .public): could not read windows, Dock handles the click")
            #endif
            return false
        }
        let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        #if DEBUG
        let state = "front=\(isFrontmost) open=\(windows.open.count) minimized=\(windows.minimized.count) otherOpen=\(windows.hasOtherOpen)"
        #endif

        if Preferences.shared.isEnabled, isFrontmost, !windows.open.isEmpty {
            #if DEBUG
            log.notice("\(name, privacy: .public): \(state, privacy: .public) -> minimize")
            #endif
            WindowActions.minimize(windows.open, of: app)
            return true
        }
        if Preferences.shared.restoreAllMinimized, windows.open.isEmpty, !windows.hasOtherOpen, !windows.minimized.isEmpty {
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
    static func runningApp(at point: CGPoint) -> NSRunningApplication? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }

        // Hit-testing the Dock's own element only asks the Dock, never the app under the pointer.
        let dockElement = AXUIElementCreateApplication(dock.processIdentifier)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(dockElement, Float(point.x), Float(point.y), &hit) == .success,
              let item = hit,
              item.string(kAXRoleAttribute) == "AXDockItem",
              item.string(kAXSubroleAttribute) == "AXApplicationDockItem",
              let url = item.url(kAXURLAttribute)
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
            // Some apps (Safari, settings windows) use AXDialog for normal windows.
            let subrole = window.string(kAXSubroleAttribute)
            guard subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole else { continue }

            if window.bool("AXFullScreen") == true {
                hasOtherOpen = true
                continue
            }
            guard let isMinimized = window.bool(kAXMinimizedAttribute) else { continue }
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
    /// Two or more windows: the app's own Minimize All (⌥⌘M), which animates every window
    /// together. Windows it missed (apps without Minimize All) are then minimized one by one.
    static func minimize(_ elements: [AXUIElement], of app: NSRunningApplication) {
        let pid = app.processIdentifier
        #if DEBUG
        let appName = app.localizedName ?? "app"
        #else
        let appName = ""
        #endif
        DispatchQueue.global(qos: .userInteractive).async {
            guard elements.count > 1, triggerMinimizeAll(pid: pid, appName: appName) else {
                minimizeEach(elements, appName: appName)
                return
            }
            Thread.sleep(forTimeInterval: 0.6)
            let missed = elements.filter { $0.bool(kAXMinimizedAttribute) == false }
            if !missed.isEmpty {
                #if DEBUG
                log.notice("\(appName, privacy: .public): Minimize All missed \(missed.count) windows")
                #endif
                minimizeEach(missed, appName: appName)
            }
        }
    }

    /// Presses the app's Minimize All menu item, or sends ⌥⌘M when only the plain Minimize (⌘M)
    /// is visible, since Minimize All is its hidden Option variant. False when the app has neither.
    private static func triggerMinimizeAll(pid: pid_t, appName: String) -> Bool {
        let items = minimizeMenuItems(pid: pid)
        if let minimizeAll = items.all {
            AXUIElementSetMessagingTimeout(minimizeAll, 0.15)
            let result = AXUIElementPerformAction(minimizeAll, kAXPressAction as CFString)
            #if DEBUG
            log.notice("\(appName, privacy: .public): pressed Minimize All, AX result \(result.rawValue)")
            #endif
            return result == .success || result == .cannotComplete
        }
        guard items.minimize else { return false }
        let source = CGEventSource(stateID: .hidSystemState)
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 46, keyDown: keyDown) else { return false }
            event.flags = [.maskCommand, .maskAlternate]
            event.postToPid(pid)
        }
        #if DEBUG
        log.notice("\(appName, privacy: .public): sent Option-Command-M")
        #endif
        return true
    }

    /// Looks through the menu bar (from the end, where the Window menu sits) for ⌥⌘M and ⌘M items.
    private static func minimizeMenuItems(pid: pid_t) -> (all: AXUIElement?, minimize: Bool) {
        guard let bar = AXUIElementCreateApplication(pid).attribute(kAXMenuBarAttribute) else { return (nil, false) }
        let menuBar = bar as! AXUIElement
        for barItem in (menuBar.elements(kAXChildrenAttribute) ?? []).reversed() {
            for menu in barItem.elements(kAXChildrenAttribute) ?? [] {
                var all: AXUIElement?
                var minimize = false
                for item in menu.elements(kAXChildrenAttribute) ?? [] where item.string(kAXMenuItemCmdCharAttribute)?.uppercased() == "M" {
                    // AX modifier bits: 0 = Command only, 2 = Option + Command.
                    switch item.int(kAXMenuItemCmdModifiersAttribute) {
                    case 0: minimize = true
                    case 2: all = item
                    default: break
                    }
                }
                if minimize || all != nil { return (all, minimize) }
            }
        }
        return (nil, false)
    }

    /// Unminimizes every minimized window, reopening the last-minimized (frontmost) window last so it stays focused in front.
    static func unminimize(_ elements: [AXUIElement], of app: NSRunningApplication) {
        guard let frontWindow = elements.first else { return }
        let otherWindows = Array(elements.dropFirst().reversed())
        let pid = app.processIdentifier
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

    /// Sends every window its own minimize request back-to-front so the front window is minimized last.
    private static func minimizeEach(_ windows: [AXUIElement], appName: String) {
        for window in windows.reversed() {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        }
        #if DEBUG
        log.notice("\(appName, privacy: .public): minimized \(windows.count) windows by AX")
        #endif
    }
}
