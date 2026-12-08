import AppKit
import Combine
#if DEBUG
import os

private let log = Logger(subsystem: "io.github.sameercrestha.dockminimize", category: "app")
#endif

/// Runs in the background with no menu bar icon. Opening the app again shows the settings window.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let monitor = DockClickMonitor()
    private let autoQuitMonitor = AutoQuitMonitor()
    private let settingsWindow = SettingsWindowController()
    private var permissionTimer: Timer?
    private var permissionObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []

    deinit {
        stopWaitingForAccessibility()
        if let terminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(terminateObserver)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A hung app must not freeze clicks for long, so every AX call gives up quickly.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.3)

        setUpMainMenu()
        Preferences.shared.enableLaunchAtLoginOnFirstRun()

        Preferences.shared.$autoQuitUnpinnedApps
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateAutoQuitMonitor() }
            .store(in: &cancellables)

        Preferences.shared.$isEnabled
            .combineLatest(Preferences.shared.$restoreAllMinimized)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.updateClickMonitor() }
            .store(in: &cancellables)

        terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            WindowActions.clearLastFocused(for: app.processIdentifier)
        }

        if Accessibility.isTrusted(prompt: true) {
            startMonitors()
        } else {
            waitForAccessibility()
        }

        // At login it starts quietly. Any other launch shows the window,
        // so whoever opened it sees it.
        if !launchedAsLoginItem || !Preferences.shared.isTrusted {
            settingsWindow.show()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settingsWindow.show()
        return false
    }

    /// Set by the Quit button in the window, the only way to really stop DockMinimize.
    static var quitRequested = false

    /// ⌘Q and Quit in the Dock are easy to press by habit while the window is open,
    /// so they only close the window and DockMinimize keeps working.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard settingsWindow.isVisible, !AppDelegate.quitRequested, !isSystemQuit else { return .terminateNow }
        settingsWindow.close()
        return .terminateCancel
    }

    /// Log out, restart and shut down send a quit event with a reason. Those must go through.
    private var isSystemQuit: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == fourCharCode("aevt"),
              event.eventID == fourCharCode("quit")
        else { return false }
        return event.attributeDescriptor(forKeyword: fourCharCode("why?")) != nil
    }

    private var launchedAsLoginItem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == fourCharCode("oapp")
        else { return false }
        return event.paramDescriptor(forKeyword: fourCharCode("prdt"))?.enumCodeValue == fourCharCode("lgit")
    }

    /// Only shown while the settings window is open.
    private func setUpMainMenu() {
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit DockMinimize", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")

        let mainMenu = NSMenu()
        for submenu in [appMenu, windowMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            mainMenu.addItem(item)
        }
        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    // MARK: Permission

    private func startMonitors() {
        stopWaitingForAccessibility()
        Preferences.shared.isTrusted = true
        updateClickMonitor()
        updateAutoQuitMonitor()
    }

    private func updateClickMonitor() {
        guard Preferences.shared.isTrusted else {
            monitor.stop()
            return
        }
        if Preferences.shared.isEnabled || Preferences.shared.restoreAllMinimized {
            if monitor.start() {
                #if DEBUG
                log.notice("watching Dock clicks")
                #endif
            } else {
                #if DEBUG
                log.error("could not create the event tap, waiting for Accessibility access")
                #endif
                Preferences.shared.isTrusted = false
                autoQuitMonitor.stop()
                waitForAccessibility()
            }
        } else {
            monitor.stop()
            #if DEBUG
            log.notice("Dock click monitor stopped (all click actions disabled)")
            #endif
        }
    }

    private func updateAutoQuitMonitor() {
        if Preferences.shared.isTrusted && Preferences.shared.autoQuitUnpinnedApps {
            autoQuitMonitor.start()
        } else {
            autoQuitMonitor.stop()
        }
    }

    private func waitForAccessibility() {
        stopWaitingForAccessibility()

        permissionObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard Accessibility.isTrusted(prompt: false) else { return }
            self?.startMonitors()
        }

        let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard Accessibility.isTrusted(prompt: false) else { return }
            self?.startMonitors()
        }
        timer.tolerance = 0.5
        permissionTimer = timer
    }

    private func stopWaitingForAccessibility() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        if let permissionObserver {
            DistributedNotificationCenter.default().removeObserver(permissionObserver)
            self.permissionObserver = nil
        }
    }
}

private func fourCharCode(_ code: String) -> UInt32 {
    code.utf8.reduce(0) { $0 << 8 | UInt32($1) }
}
