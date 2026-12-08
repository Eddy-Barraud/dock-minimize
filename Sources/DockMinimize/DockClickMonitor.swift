import AppKit
#if DEBUG
import os

private let log = Logger(subsystem: "io.github.sameercrestha.dockminimize", category: "dock-tap")
#endif

/// Attaches a process-targeted event tap exclusively to the Dock (`com.apple.dock`) and
/// automatically re-attaches if the Dock restarts. Clicks that DockMinimize acts on are
/// swallowed (down, drags and up), so the Dock never sees them and cannot undo the action.
final class DockClickMonitor {
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tappedDockPID: pid_t?
    private var dockExitSource: DispatchSourceProcess?
    private var dockLaunchObserver: NSObjectProtocol?
    private var reattachTimer: Timer?
    private var swallowingClick = false

    deinit {
        stop()
    }

    func stop() {
        tearDownTap()
        reattachTimer?.invalidate()
        reattachTimer = nil
        if let dockLaunchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(dockLaunchObserver)
            self.dockLaunchObserver = nil
        }
    }

    func start() -> Bool {
        if tap != nil, tappedDockPID == Self.dockPID() {
            return true
        }
        if dockLaunchObserver == nil {
            dockLaunchObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.apple.dock"
                else { return }
                self?.attachToDock()
            }
        }
        return attachToDock()
    }

    @discardableResult
    private func attachToDock() -> Bool {
        guard let pid = Self.dockPID() else { return false }
        if tap != nil, tappedDockPID == pid { return true }

        tearDownTap()

        let types: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreateForPid(
            pid: pid,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.tap = tap
        self.runLoopSource = source
        self.tappedDockPID = pid
        reattachTimer?.invalidate()
        reattachTimer = nil

        watchDockExit(pid: pid)
        #if DEBUG
        log.notice("attached event tap to Dock (pid \(pid))")
        #endif
        return true
    }

    private func watchDockExit(pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            self?.handleDockExited(pid: pid)
        }
        source.resume()
        dockExitSource = source
    }

    private func handleDockExited(pid: pid_t) {
        guard tappedDockPID == pid else { return }
        #if DEBUG
        log.notice("Dock (pid \(pid)) exited, re-attaching event tap")
        #endif
        tearDownTap()
        if !attachToDock() {
            scheduleReattach()
        }
    }

    private func scheduleReattach() {
        guard reattachTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.attachToDock()
        }
        timer.tolerance = 0.2
        reattachTimer = timer
    }

    private func tearDownTap() {
        dockExitSource?.cancel()
        dockExitSource = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        tappedDockPID = nil
        swallowingClick = false
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if Self.dockPID() != tappedDockPID {
                if !attachToDock() {
                    scheduleReattach()
                }
            } else if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }

        case .leftMouseDown:
            swallowingClick = false
            // Any modifier key gives the normal Dock click (drag to reorder, Option-click, ...).
            let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
            if (Preferences.shared.isEnabled || Preferences.shared.restoreAllMinimized),
               event.flags.intersection(modifiers).isEmpty,
               DockClickHandler.handle(at: event.location, dockPID: tappedDockPID) {
                swallowingClick = true
                return nil
            }

        case .leftMouseDragged, .leftMouseUp:
            if swallowingClick {
                if type == .leftMouseUp { swallowingClick = false }
                return nil
            }

        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    private static func dockPID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
    }
}

private func eventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<DockClickMonitor>.fromOpaque(userInfo).takeUnretainedValue()
    return monitor.handle(type, event)
}
