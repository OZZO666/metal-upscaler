import AppKit
import QuartzCore
import CoreGraphics
import Observation
import ScreenCaptureKit

struct ScreenWindowInfo: Identifiable, Hashable, Sendable {
    let id: CGWindowID
    let appName: String
    let bundleID: String
    let title: String

    var menuTitle: String { title.isEmpty ? appName : "\(appName) — \(title)" }
}

struct ScreenDisplayInfo: Identifiable, Hashable, Sendable {
    let id: CGDirectDisplayID
    let width: Int
    let height: Int
    var name: String

    var menuTitle: String { "\(name) (\(width)x\(height))" }
}

/// Lists capturable windows and displays via ScreenCaptureKit.
///
/// Refreshes on demand (⌘R), when the app becomes active and when the user
/// opens a menu (so the Pencereler list is current), at most once every
/// two seconds — no background polling while video is running. Never calls
/// ScreenCaptureKit without permission, since that would pop the system
/// prompt unexpectedly.
@MainActor
@Observable
final class ScreenCatalog {
    private(set) var windows: [ScreenWindowInfo] = []
    private(set) var displays: [ScreenDisplayInfo] = []
    private(set) var hasPermission = CGPreflightScreenCaptureAccess()
    private(set) var isLoaded = false

    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastAutoRefresh: CFTimeInterval = 0
    private static let autoRefreshInterval: CFTimeInterval = 2

    init() {
        let names = [NSApplication.didBecomeActiveNotification, NSMenu.didBeginTrackingNotification]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshIfStale() }
            }
        }
        refreshInBackground()
    }

    func refreshInBackground() {
        Task { await refresh() }
    }

    private func refreshIfStale() {
        let now = CACurrentMediaTime()
        guard now - lastAutoRefresh >= Self.autoRefreshInterval else { return }
        lastAutoRefresh = now
        refreshInBackground()
    }

    func refresh() async {
        hasPermission = CGPreflightScreenCaptureAccess()
        guard hasPermission else { return }
        guard let result = try? await Self.fetch(excludingBundleID: Bundle.main.bundleIdentifier) else { return }
        windows = result.windows
        displays = result.displays.map { display in
            var display = display
            display.name = Self.screenName(for: display.id) ?? "Display \(display.id)"
            return display
        }
        isLoaded = true
    }

    /// Shows the system prompt the first time; afterwards macOS only allows
    /// enabling it in System Settings, so we point the user there.
    func requestPermission() {
        if CGRequestScreenCaptureAccess() {
            hasPermission = true
            refreshInBackground()
        } else {
            PermissionAlert.showScreenRecordingDenied()
        }
    }

    func window(withID id: CGWindowID) -> ScreenWindowInfo? { windows.first { $0.id == id } }
    func display(withID id: CGDirectDisplayID) -> ScreenDisplayInfo? { displays.first { $0.id == id } }

    /// Finds a window again after relaunch, when window IDs have changed.
    func window(matchingBundleID bundleID: String, title: String) -> ScreenWindowInfo? {
        windows.first { $0.bundleID == bundleID && $0.title == title }
            ?? windows.first { $0.bundleID == bundleID }
    }

    static func refreshRate(for displayID: CGDirectDisplayID) -> Int {
        let screen = NSScreen.screens.first { $0.displayID == displayID }
        return min(max(screen?.maximumFramesPerSecond ?? 60, 30), 120)
    }

    private static func screenName(for id: CGDirectDisplayID) -> String? {
        NSScreen.screens.first { $0.displayID == id }?.localizedName
    }

    private nonisolated static func fetch(excludingBundleID ownBundleID: String?) async throws
        -> (windows: [ScreenWindowInfo], displays: [ScreenDisplayInfo]) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows
            .filter { window in
                guard window.windowLayer == 0, window.isOnScreen,
                      window.frame.width >= 64, window.frame.height >= 64,
                      let app = window.owningApplication else { return false }
                return app.bundleIdentifier != ownBundleID && app.processID != getpid()
            }
            .map { window in
                ScreenWindowInfo(id: window.windowID,
                                 appName: window.owningApplication?.applicationName ?? "?",
                                 bundleID: window.owningApplication?.bundleIdentifier ?? "",
                                 title: window.title ?? "")
            }
            .sorted { ($0.appName.localizedLowercase, $0.title) < ($1.appName.localizedLowercase, $1.title) }
        let displays = content.displays.map {
            ScreenDisplayInfo(id: $0.displayID, width: $0.width, height: $0.height, name: "")
        }
        return (windows, displays)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
