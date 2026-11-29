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
        // The last results are restored in the background at launch; scan only when there are none.
        for _ in 0..<20 where model.report == nil { try? await Task.sleep(for: .milliseconds(250)) }
        if model.report == nil {
            if !model.isScanning { model.scan(priority: .background) }
            while model.scanStatus == nil { try? await Task.sleep(for: .milliseconds(200)) }
            try? await Task.sleep(for: .seconds(2))
            save(view: hosted(MenuContent(model: model)), to: "\(directory)/popover-scanning.png")
        }
        while model.report == nil || model.isScanning || model.caches.report == nil {
            try? await Task.sleep(for: .milliseconds(500))
        }
        openMain()
        try? await Task.sleep(for: .seconds(1))
        let window = { NSApp.windows.first { $0.identifier?.rawValue.contains(MainWindow.windowID) == true } }
        // The size of the design mockups.
        window()?.setContentSize(NSSize(width: 1240, height: 820))
        let language = model.settings.language
        // Every page, in both languages and both appearances.
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            for interface in [AppLanguage.english, .vietnamese] {
                model.settings.language = interface
                let prefix = "\(directory)/\(interface == .english ? "en" : "vi")-\(appearance == .aqua ? "light" : "dark")"
                try? await Task.sleep(for: .seconds(2))
                for section in MainSection.allCases {
                    model.selectedSection = section
                    try? await Task.sleep(for: .seconds(1.5))
                    save(window: window(), to: "\(prefix)-\(section.rawValue).png")
                }
                await captureProjectsFlow(model: model, window: window, prefix: prefix)
                save(view: hosted(SettingsView(settings: model.settings, onChange: {})), to: "\(prefix)-settings.png")
                save(view: hosted(MenuContent(model: model)), to: "\(prefix)-popover.png")
            }
        }
        NSApp.appearance = nil
        model.settings.language = language
        model.selectedSection = .overview
    }

    /// Projects with stale worktrees ticked (selection bar), the review sheet, a cleanup half done and its
    /// result (simulated: nothing is deleted).
    @MainActor
    private static func captureProjectsFlow(model: AppModel, window: () -> NSWindow?, prefix: String) async {
        guard let group = model.repositories.first(where: { !$0.staleWorktrees(idleDays: model.settings.idleDays).isEmpty }) else { return }
        model.expandedRepositories.insert(group.id)
        model.selectedSection = .projects
        try? await Task.sleep(for: .seconds(1.5))
        save(window: window(), to: "\(prefix)-projects-expanded.png")
        // The repository with the most worktrees, expanded, with its merged ones picked by their filter chip.
        if let card = model.projects.repositoryCards.max(by: { $0.group.linkedCount < $1.group.linkedCount }),
           let merged = card.filterChips.first(where: { $0.filter == .merged }) {
            model.expandedRepositories.insert(card.id)
            model.selectExactly(merged.paths, in: card)
            model.showProjects(focus: card.id)
            try? await Task.sleep(for: .seconds(2))
            save(window: window(), to: "\(prefix)-projects-group-selected.png")
            model.worktreeSelection.removeAll()
            model.expandedRepositories.remove(card.id)
        }
        model.selectStaleWorktrees(in: group)
        model.showProjects(focus: group.id)
        try? await Task.sleep(for: .seconds(2))
        save(window: window(), to: "\(prefix)-projects-selected.png")
        model.reviewCaches(model.caches.report?.allSafeIDs ?? [])
        try? await Task.sleep(for: .seconds(1.5))
        if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-review.png") }
        model.reviewRequest = nil
        model.worktreeSelection.removeAll()
        try? await Task.sleep(for: .seconds(1))

        let stale = group.staleWorktrees(idleDays: model.settings.idleDays).map(\.path)
        var items: [String: (title: String, bytes: Int64)] = [:]
        for path in stale { items[path] = ((path as NSString).lastPathComponent, 500_000_000) }
        var progress = CleanupProgress(total: items.count, items: items)
        progress.succeeded = Set(stale.prefix(1))
        progress.freedBytes = 500_000_000
        progress.running = Array(stale.dropFirst().prefix(1))
        model.cleanupProgress = progress
        try? await Task.sleep(for: .seconds(2))
        save(window: window(), to: "\(prefix)-cleanup-progress.png")
        model.cleanupProgress = nil
        model.cleanupResult = CleanupResult(cleaned: items.count - 1, total: items.count, skipped: 0, freedBytes: 1_400_000_000, movedToTrash: false,
                                            failures: [(title: "perm-inline", error: "1 uncommitted changes")])
        model.selectedSection = .overview
        try? await Task.sleep(for: .seconds(1.5))
        save(window: window(), to: "\(prefix)-cleanup-result.png")
        model.cleanupResult = nil
        model.expandedRepositories.removeAll()
    }

    @MainActor
    private static func hosted<V: View>(_ view: V) -> NSView {
        let host = NSHostingView(rootView: view)
        host.appearance = NSApp.appearance
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        return host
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
