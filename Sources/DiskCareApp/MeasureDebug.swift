import AppKit
import DiskCareCore
import SwiftUI

/// Debug aid for `scripts/measure-resources.sh`: `DiskCare --measure` takes commands as distributed
/// notifications named `dev.diskcare.measure` (object = command) and answers by writing
/// `measure-state.json` into the support directory. Off unless the flag is passed; it adds no timers.
///
/// Commands: `open-window` (Overview), `close-window`, `open-popover`, `close-popover`, `scan`
/// (background priority, as automatic scans), `state`.
///
/// The real `MenuBarExtra` popover cannot be opened from code (its status item button has no action
/// and ignores synthetic clicks), so `open-popover` shows the same `MenuContent` in a panel instead.
enum MeasureDebug {
    static let isEnabled = CommandLine.arguments.contains("--measure")
    static let notification = Notification.Name("dev.diskcare.measure")

    @MainActor private static var observer: NSObjectProtocol?
    @MainActor private static var popover: NSPanel?

    @MainActor
    static func start(model: AppModel) {
        guard isEnabled, observer == nil else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: notification, object: nil, queue: .main
        ) { note in
            let command = note.object as? String ?? ""
            MainActor.assumeIsolated { handle(command, model: model) }
        }
        // Distributed notifications are held while an app is "suspended"; a menu bar app often is.
        DistributedNotificationCenter.default().suspended = false
        writeState(model: model, command: "launched")
    }

    @MainActor
    private static func handle(_ command: String, model: AppModel) {
        switch command {
        case "open-window":
            NotificationCenter.default.post(name: .showOverview, object: nil)
        case "close-window":
            mainWindow?.close()
        case "open-popover":
            openPopover(model: model)
        case "close-popover":
            popover?.close()
            popover = nil
        case "scan":
            model.scan(priority: .background)
        default:
            break
        }
        // Let the command take effect before reporting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MainActor.assumeIsolated { writeState(model: model, command: command) }
        }
    }

    @MainActor
    private static func openPopover(model: AppModel) {
        guard popover == nil else { return }
        let host = NSHostingController(rootView: MenuContent(model: model).id(model.settings.language))
        let panel = NSPanel(contentViewController: host)
        panel.styleMask = [.nonactivatingPanel, .fullSizeContentView, .borderless]
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 80, y: screen.maxY - 4))
        }
        panel.orderFrontRegardless()
        popover = panel
    }

    @MainActor
    private static var mainWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.contains(MainWindow.windowID) == true }
    }

    @MainActor
    private static func writeState(model: AppModel, command: String) {
        let state: [String: Any] = [
            "command": command,
            "time": Date().timeIntervalSince1970,
            "scanning": model.isScanning,
            "hasReport": model.report != nil,
            "windowOpen": mainWindow?.isVisible ?? false,
            "popoverOpen": popover?.isVisible ?? false,
            "windows": NSApp.windows.map { "\(type(of: $0))\($0.isVisible ? " visible" : "")" },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: .sortedKeys) else { return }
        try? data.write(to: URL(fileURLWithPath: SupportDirectory.path + "/measure-state.json"), options: .atomic)
    }
}
