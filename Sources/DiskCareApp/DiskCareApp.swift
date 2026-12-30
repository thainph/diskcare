import AppKit
import DiskCareCore
import SwiftUI
import UserNotifications

@main
struct DiskCareApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var model = AppModel(settings: AppSettings())

    init() {
        // On case-insensitive APFS `Contents/MacOS/diskcare` is this binary, not the CLI (which lives in
        // `Contents/Resources/diskcare`): answer CLI-style flags and exit instead of starting the menu bar app.
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.contains("--version") {
            print(DiskCareVersion.current)
            exit(0)
        }
        // Anything else that is not one of the app's own flags or a system launch argument (`-NS…`, `-Apple…`,
        // `-psn_…`) was meant for the CLI (`diskcare scan …`).
        let systemPrefixes = ["-NS", "-Apple", "-psn"]
        if let first = arguments.first, !["--show", "--snapshot", "--measure"].contains(first), !systemPrefixes.contains(where: first.hasPrefix) {
            FileHandle.standardError.write(Data("This is the DiskCare app. The command-line tool is \(Bundle.main.bundlePath)/Contents/Resources/diskcare\n".utf8))
            exit(64)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
                .id(model.settings.language)
                .releasedWhenHidden()
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("DiskCare", id: MainWindow.windowID) {
            MainWindow(model: model)
                .releasedWhenClosed(MainWindow.windowID)
        }
        // The aurora runs under the title bar; the traffic lights sit on the sidebar.
        .windowStyle(.hiddenTitleBar)
        // No title bar to grab: the window moves by any empty area (header, sidebar, page background).
        .windowBackgroundDragBehavior(.enabled)
        .defaultSize(width: 1180, height: 780)
        .defaultLaunchBehavior(.suppressed)

        Window(L("Welcome to DiskCare", "Chào mừng đến với DiskCare"), id: WelcomeView.windowID) {
            WelcomeView(model: model)
                .releasedWhenClosed(WelcomeView.windowID)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)

        Window(L("DiskCare Settings", "Cài đặt DiskCare"), id: SettingsView.windowID) {
            SettingsView(settings: model.settings, onChange: { model.startSchedule() })
                .releasedWhenClosed(SettingsView.windowID)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

extension Notification.Name {
    static let showMainWindow = Notification.Name("DiskCare.showMainWindow")
    /// A notification was clicked: show the Overview.
    static let showOverview = Notification.Name("DiskCare.showOverview")
    /// The "free space went somewhere new" notification was clicked: show Everything else.
    static let showRest = Notification.Name("DiskCare.showRest")
    /// A low-space alert was clicked: show the Overview with the Smart Clean review open.
    static let showSmartClean = Notification.Name("DiskCare.showSmartClean")
}

/// Menu bar label. It is always alive, so it also hosts app-level window opening.
private struct MenuBarLabel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Warning variant when space is low or abnormal growth is waiting to be looked at.
        let abnormal = model.growth.abnormalCount(at: model.settings.growthSensitivity)
        Label(model.menuTitle, systemImage: model.isLowOnSpace || abnormal > 0 ? "externaldrive.badge.exclamationmark" : "internaldrive")
            .labelStyle(.titleAndIcon)
            .accessibilityLabel(model.freeBytes.map { L("DiskCare, \(ByteFormat.string($0)) free", "DiskCare, còn trống \(ByteFormat.string($0))") } ?? "DiskCare")
            .accessibilityValue(abnormal > 0 ? L("\(abnormal) abnormal changes", "\(abnormal) biến động bất thường") : "")
            .task {
                model.startOnce()
                if !model.settings.hasCompletedWelcome {
                    openWindow.show(WelcomeView.windowID)
                    NSApp.activate()
                }
                MeasureDebug.start(model: model)
                await SnapshotDebug.run(model: model) { openWindow.show(MainWindow.windowID) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .showMainWindow)) { _ in
                openWindow.show(MainWindow.windowID)
                NSApp.activate()
            }
            .onReceive(NotificationCenter.default.publisher(for: .showOverview)) { _ in
                model.selectedSection = .overview
                openWindow.show(MainWindow.windowID)
                NSApp.activate()
            }
            .onReceive(NotificationCenter.default.publisher(for: .showSmartClean)) { _ in
                model.selectedSection = .overview
                openWindow.show(MainWindow.windowID)
                NSApp.activate()
                model.reviewSmartClean()
            }
            .onReceive(NotificationCenter.default.publisher(for: .showRest)) { _ in
                model.selectedSection = .rest
                openWindow.show(MainWindow.windowID)
                NSApp.activate()
            }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // UserNotifications throws outside an app bundle (`swift run`, `--snapshot` from .build/debug).
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
        // Menu bar only until a window opens: then the app shows in the Dock and ⌘-Tab.
        NSApp.setActivationPolicy(.accessory)
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didDeminiaturizeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Self.updateActivationPolicy() }
            }
        }
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            let closing = note.object as? NSWindow
            // The closing window is still listed until the next run loop turn.
            DispatchQueue.main.async { MainActor.assumeIsolated { Self.updateActivationPolicy(ignoring: closing) } }
        }
        if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NotificationCenter.default.post(name: .showMainWindow, object: nil)
            }
        }
    }

    /// Opening the app again (Finder, Launchpad, Spotlight) shows the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NotificationCenter.default.post(name: .showMainWindow, object: nil)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Dock icon while a real window (main, Settings, Welcome) is open or minimized; menu bar only otherwise.
    /// The menu bar popover is an `NSPanel` and does not count.
    @MainActor
    static func updateActivationPolicy(ignoring closing: NSWindow? = nil) {
        let hasWindow = NSApp.windows.contains { window in
            window !== closing && !(window is NSPanel) && window.styleMask.contains(.titled)
                && (window.isVisible || window.isMiniaturized)
        }
        let policy: NSApplication.ActivationPolicy = hasWindow ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if hasWindow { NSApp.activate() }
    }

    /// DiskCare notifications open the Overview; "free space went somewhere new" opens Everything else; a
    /// low-space alert opens the Smart Clean review.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let request = response.notification.request
        let action = request.content.userInfo[AppModel.notificationAction] as? String
        let name: Notification.Name = request.identifier == "explain" ? .showRest
            : action == AppModel.smartCleanAction ? .showSmartClean : .showOverview
        await MainActor.run { NotificationCenter.default.post(name: name, object: nil) }
    }

    /// Still shown while DiskCare is the active app (e.g. the main window is in front).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

extension AppModel {
    /// Once per launch: schedule, space monitor and a catch-up scan when the last one is too old.
    /// Notification permission is asked by the welcome screen on first run.
    func startOnce() {
        guard !didStart else { return }
        didStart = true
        // A measured copy runs under its own bundle id: no permission prompt for it.
        if settings.hasCompletedWelcome && !MeasureDebug.isEnabled { requestNotificationPermission() }
        startSchedule()
        startSpaceMonitor()
        // Show the previous results instantly; refresh in the background only when they are stale.
        Task {
            await restoreSnapshot()
            // Measurement starts scans itself so the idle state stays idle.
            if !MeasureDebug.isEnabled { scanIfDue() }
        }
    }
}
