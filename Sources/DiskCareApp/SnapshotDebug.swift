import AppKit
import SwiftUI

/// Debug aid: `DiskCare --snapshot <dir>` renders every main-window section to PNG after the
/// first scan (no Screen Recording permission needed since the app draws its own window).
enum SnapshotDebug {
    static var directory: String? {
        guard let index = CommandLine.arguments.firstIndex(of: "--snapshot"),
              CommandLine.arguments.indices.contains(index + 1) else { return nil }
        return CommandLine.arguments[index + 1]
    }

    @MainActor
    static func run(model: AppModel, openMain: () -> Void) async {
        guard let directory else { return }
        // Popover while a scan is running (status UI). Launch only scans when results are stale.
        if !model.isScanning { model.scan(priority: .background) }
        while model.scanStatus == nil { try? await Task.sleep(for: .milliseconds(200)) }
        try? await Task.sleep(for: .seconds(2))
        let scanning = NSHostingView(rootView: MenuContent(model: model))
        scanning.frame = NSRect(origin: .zero, size: scanning.fittingSize)
        scanning.layoutSubtreeIfNeeded()
        save(view: scanning, to: "\(directory)/popover-scanning.png")

        while model.report == nil || model.isScanning || model.caches.report == nil {
            try? await Task.sleep(for: .milliseconds(500))
        }
        openMain()
        try? await Task.sleep(for: .seconds(1))
        let window = { NSApp.windows.first { $0.identifier?.rawValue.contains(MainWindow.windowID) == true } }
        // Every sidebar page.
        for section in MainSection.allCases {
            model.selectedSection = section
            try? await Task.sleep(for: .seconds(3))
            save(window: window(), to: "\(directory)/\(section.rawValue).png")
        }
        // Projects with one repository expanded and its stale worktrees ticked (selection bar shown).
        if let group = model.repositories.first(where: { !$0.staleWorktrees(idleDays: model.settings.idleDays).isEmpty }) {
            model.selectStaleWorktrees(in: group)
            model.showProjects(focus: group.id)
            try? await Task.sleep(for: .seconds(3))
            save(window: window(), to: "\(directory)/projects-selected.png")
            model.worktreeSelection.removeAll()
            model.expandedRepositories.removeAll()
        }
        // A cleanup half done and its result (simulated: nothing is deleted).
        if let group = model.repositories.first(where: { !$0.staleWorktrees(idleDays: model.settings.idleDays).isEmpty }) {
            let stale = group.staleWorktrees(idleDays: model.settings.idleDays).map(\.path)
            var items: [String: (title: String, bytes: Int64)] = [:]
            for path in stale { items[path] = ((path as NSString).lastPathComponent, 500_000_000) }
            var progress = CleanupProgress(total: items.count, items: items)
            progress.succeeded = Set(stale.prefix(1))
            progress.freedBytes = 500_000_000
            progress.running = Array(stale.dropFirst().prefix(1))
            model.cleanupProgress = progress
            model.showProjects(focus: group.id)
            try? await Task.sleep(for: .seconds(3))
            save(window: window(), to: "\(directory)/cleanup-progress.png")
            model.cleanupProgress = nil
            model.cleanupResult = CleanupResult(cleaned: items.count - 1, total: items.count, skipped: 0, freedBytes: 1_400_000_000, movedToTrash: false,
                                                failures: [(title: "perm-inline", error: "1 uncommitted changes")])
            model.selectedSection = .overview
            try? await Task.sleep(for: .seconds(2))
            save(window: window(), to: "\(directory)/cleanup-result.png")
            model.cleanupResult = nil
            model.expandedRepositories.removeAll()
        }
        let settings = NSHostingView(rootView: SettingsView(settings: model.settings, onChange: {}))
        settings.frame = NSRect(origin: .zero, size: settings.fittingSize)
        settings.layoutSubtreeIfNeeded()
        save(view: settings, to: "\(directory)/settings.png")
        // The popover, hosted offscreen at its real width.
        let host = NSHostingView(rootView: MenuContent(model: model))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        save(view: host, to: "\(directory)/popover.png")
    }

    @MainActor
    private static func largestScrollView(in view: NSView) -> NSScrollView? {
        let all = ([view as? NSScrollView].compactMap { $0 } + view.subviews.compactMap(largestScrollView))
        return all.max { $0.frame.height < $1.frame.height }
    }

    @MainActor
    private static func save(view: NSView, to path: String) {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    @MainActor
    private static func save(window: NSWindow?, to path: String) {
        guard let view = window?.contentView?.superview ?? window?.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
