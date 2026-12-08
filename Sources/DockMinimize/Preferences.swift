import AppKit
import ServiceManagement

/// Settings shared by the window and the click handler. Main thread only.
final class Preferences: ObservableObject {
    static let shared = Preferences()
    private let defaults = UserDefaults.standard

    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: "enabled") }
    }

    /// Clicking a Dock icon whose windows are all minimized brings all of them back at once.
    @Published var restoreAllMinimized: Bool {
        didSet { defaults.set(restoreAllMinimized, forKey: "restoreAllMinimized") }
    }

    /// Automatically quit regular apps with no open windows when they are not pinned in the Dock.
    @Published var autoQuitUnpinnedApps: Bool {
        didSet { defaults.set(autoQuitUnpinnedApps, forKey: "autoQuitUnpinnedApps") }
    }

    /// Bundle IDs of apps whose Dock icon keeps its normal click.
    @Published var excludedBundleIDs: [String] {
        didSet {
            excludedBundleIDSet = Set(excludedBundleIDs)
            defaults.set(excludedBundleIDs, forKey: "excludedBundleIDs")
        }
    }

    private(set) var excludedBundleIDSet: Set<String>

    @Published var isTrusted = Accessibility.isTrusted(prompt: false)
    @Published var loginItemStatus = SMAppService.mainApp.status
    @Published private(set) var loginItemError: String?

    private init() {
        defaults.register(defaults: ["enabled": true])
        isEnabled = defaults.bool(forKey: "enabled")
        restoreAllMinimized = defaults.bool(forKey: "restoreAllMinimized")
        autoQuitUnpinnedApps = defaults.bool(forKey: "autoQuitUnpinnedApps")
        let excluded = defaults.stringArray(forKey: "excludedBundleIDs") ?? []
        excludedBundleIDs = excluded
        excludedBundleIDSet = Set(excluded)
    }

    var launchesAtLogin: Bool { loginItemStatus == .enabled }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginItemError = nil
        } catch {
            loginItemError = error.localizedDescription
        }
        loginItemStatus = SMAppService.mainApp.status
    }

    /// Launch at login is on by default. Done once, so turning it off later sticks.
    func enableLaunchAtLoginOnFirstRun() {
        guard !defaults.bool(forKey: "launchAtLoginDefaultApplied") else { return }
        defaults.set(true, forKey: "launchAtLoginDefaultApplied")
        if !launchesAtLogin { setLaunchAtLogin(true) }
    }

    func isExcluded(_ app: NSRunningApplication) -> Bool {
        guard let bundleID = app.bundleIdentifier else { return false }
        return excludedBundleIDSet.contains(bundleID)
    }

    func refresh() {
        isTrusted = Accessibility.isTrusted(prompt: false)
        loginItemStatus = SMAppService.mainApp.status
    }
}
