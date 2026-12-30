import AppKit
import DiskCareCore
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
        // `--snapshot <dir> --activity-only`: only the review, activity and doctor sheets.
        let activityOnly = CommandLine.arguments.contains("--activity-only")
        // Every page, in both languages and both appearances.
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            for interface in [AppLanguage.english, .vietnamese] {
                model.settings.language = interface
                let prefix = "\(directory)/\(interface == .english ? "en" : "vi")-\(appearance == .aqua ? "light" : "dark")"
                try? await Task.sleep(for: .seconds(2))
                await captureActivity(model: model, window: window, prefix: prefix)
                if activityOnly { continue }
                for section in MainSection.allCases {
                    model.selectedSection = section
                    try? await Task.sleep(for: .seconds(1.5))
                    save(window: window(), to: "\(prefix)-\(section.rawValue).png")
                }
                // The Smart Clean review over the Overview (nothing is cleaned).
                model.selectedSection = .overview
                try? await Task.sleep(for: .seconds(1))
                model.reviewSmartClean()
                try? await Task.sleep(for: .seconds(1.5))
                if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-review-smart.png") }
                model.reviewRequest = nil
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
            // A mixed pick for "Remove worktrees + builds": removable, missing, with changes, and a loose build folder.
            let worktrees = model.projects.linkedByPath
            let removable = card.selection.filters[.removable]?.prefix(3) ?? []
            let missing = card.selection.filters[.missing]?.prefix(1) ?? []
            let dirty = card.selection.selectable.filter { (worktrees[$0]?.uncommittedChanges ?? 0) > 0 }.prefix(1)
            model.worktreeSelection = Set(removable + missing + dirty)
            if let loose = model.projects.looseBuilds.first { model.selectedPlanPaths = [loose.path] }
            try? await Task.sleep(for: .seconds(1.5))
            save(window: window(), to: "\(prefix)-projects-mixed-selected.png")
            model.reviewRemoval()
            try? await Task.sleep(for: .seconds(1.5))
            if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-review-removal.png") }
            model.reviewRequest = nil
            model.clearSelection(.projects)
            model.expandedRepositories.remove(card.id)
            // Caches with everything picked.
            model.selectedSection = .caches
            let cacheIDs = model.caches.report?.entries.filter { $0.tier != .reportOnly && $0.bytes > 0 }
                .flatMap(\.bulkSelectionIDs) ?? []
            let previous = model.caches.selection
            model.caches.selection = Set(cacheIDs)
            try? await Task.sleep(for: .seconds(1.5))
            save(window: window(), to: "\(prefix)-caches-select-all.png")
            model.caches.selection = previous
            // Docker with one named volume picked, and its review (red permanent-deletion warning).
            if let report = model.dockerReport, report.available,
               let volume = report.unusedVolumeGroups.filter({ !$0.isAnonymous }).flatMap(\.volumes).max(by: { ($0.bytes ?? 0) < ($1.bytes ?? 0) }) {
                let previousDocker = model.dockerSelection
                model.selectedSection = .docker
                model[dockerVolume: volume.name] = true
                try? await Task.sleep(for: .seconds(1.5))
                save(window: window(), to: "\(prefix)-docker-volume-selected.png")
                model.reviewDocker()
                try? await Task.sleep(for: .seconds(1.5))
                if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-review-docker.png") }
                model.reviewRequest = nil
                model.dockerSelection = previousDocker
            }
            model.selectedSection = .projects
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
        model.activity.dismissAll()
        model.expandedRepositories.removeAll()
    }

    /// Simulated, nothing runs or is deleted: (a) a review of ~200 items with several named volumes and
    /// warnings, at the smallest window height; (b) the bottom bar with a running command, stacked notices and
    /// the selection bar; (c) a details sheet; (d) the doctor sheets with a long diff and a command.
    @MainActor
    private static func captureActivity(model: AppModel, window: () -> NSWindow?, prefix: String) async {
        let home = NSHomeDirectory()
        let size = window()?.frame.size
        window()?.setContentSize(NSSize(width: 960, height: 640))
        try? await Task.sleep(for: .seconds(1))

        // (a0) The real Smart Clean review at the smallest window (opened like the menu or a notification).
        model.reviewSmartClean()
        try? await Task.sleep(for: .seconds(3))
        if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-review-smart-real.png") }
        model.reviewRequest = nil
        try? await Task.sleep(for: .seconds(1))

        // (a) Review: worktrees (their ignored files cannot be listed: a warning), build folders with long
        // names, and Docker with six named volumes.
        // Core types have no public memberwise init: built from JSON like a saved snapshot.
        func fake<T: Decodable>(_ value: [String: Any]) -> T? {
            (try? JSONSerialization.data(withJSONObject: value)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        var projects: [CleanupCandidate] = (0..<12).compactMap { index in
            fake(["action": "removeWorktree", "path": "\(home)/snapshot-fake/worktrees/feature-\(index)-a-very-long-branch-name-that-keeps-going",
                  "bytes": 900_000_000, "hardlinkedBytes": 0, "idleDays": 40, "reason": "snapshot"])
        }
        projects += (0..<180).compactMap { index in
            let workspace = "\(home)/Workspace/client-\(index % 9)-monorepo-with-an-unusually-long-folder-name"
            return fake(["action": "deleteArtifact", "path": "\(workspace)/packages/service-\(index)/node_modules", "kind": ArtifactKind.nodeModules.rawValue,
                         "bytes": 50_000_000 + index * 1_000_000, "hardlinkedBytes": 0, "idleDays": 30, "workspacePath": workspace, "reason": "snapshot"])
        }
        let volumes = (0..<6).map { index in
            DockerCleanupItem(action: .removeVolume, target: "postgres-data-\(index)", label: "project-\(index)_postgres-data-volume-with-long-name",
                              estimatedBytes: Int64(2_000_000_000 + index * 300_000_000))
        }
        let dockerItems = [DockerCleanupItem(action: .pruneBuildCache, target: DockerCleanupPlanner.buildCacheTarget, label: "Build cache",
                                             estimatedBytes: 8_000_000_000)] + volumes
        let dockerJSON = (try? JSONEncoder().encode(dockerItems)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
        var request = ReviewRequest(title: L("Clean \(projects.count + dockerItems.count) items", "Dọn \(projects.count + dockerItems.count) mục"), projects: projects,
                                    note: L("Code, branches and uncommitted changes stay. Build folders come back with the next install or build.",
                                            "Code, nhánh và thay đổi chưa commit được giữ nguyên. Thư mục build có lại ở lần cài hoặc build sau."))
        request.docker = fake(["items": dockerJSON, "skipped": [String: String]()])
        model.reviewRequest = request
        try? await Task.sleep(for: .seconds(3))
        if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-review-large.png") }
        model.reviewRequest = nil
        try? await Task.sleep(for: .seconds(1))

        // (a') A large Smart Clean review: the same projects plus the real Safe caches and Docker items without
        // named volumes, grouped by source with subtotals.
        var smart = ReviewRequest(title: L("Smart Clean · \(projects.count) items and more", "Dọn thông minh · \(projects.count) mục và hơn nữa"),
                                  projects: projects, cacheTargets: SmartCleanPlanner.safeCacheTargets(model.caches.report),
                                  note: L("Only what comes back by itself. Named Docker volumes are never included.",
                                          "Chỉ những gì tự có lại. Không bao giờ gồm volume Docker có tên."))
        let unusedImages = (0..<8).map { index in
            DockerCleanupItem(action: .removeImage, target: "sha256:\(index)", label: "registry.example.com/team/service-\(index):2026-12-0\(index)",
                              estimatedBytes: Int64(700_000_000 + index * 50_000_000))
        }
        let smartDocker = (try? JSONEncoder().encode([dockerItems[0]] + unusedImages)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
        smart.docker = fake(["items": smartDocker, "skipped": [String: String]()])
        smart.groupsBySource = true
        model.reviewRequest = smart
        try? await Task.sleep(for: .seconds(3))
        if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-review-smart-large.png") }
        model.reviewRequest = nil
        try? await Task.sleep(for: .seconds(1))

        // (b) The bottom bar: a running command, three notices (two shown above the Caches selection), then the
        // same without a selection.
        model.activity.dismissAll()
        let task = model.activity.begin(L("Running: Install sccache", "Đang chạy: Cài sccache"), detail: "/opt/homebrew/bin/brew install sccache")
        model.activity.update(task, latestLine: "==> Pouring sccache--0.10.0.arm64_sequoia.bottle.tar.gz")
        let output = (1...80).map { "npm warn deprecated package-\($0)@1.0.\($0): this line is long enough to wrap inside the details sheet without widening it" }
            .joined(separator: "\n") + "\nERR_PNPM_EACCES  EACCES: permission denied, rename '/usr/local/lib/node_modules/pnpm'"
        let failure = ActivityNotice(style: .error, title: L("Upgrade pnpm failed (exit 1)", "Nâng cấp pnpm không thành công (mã 1)"),
                                     message: "ERR_PNPM_EACCES  EACCES: permission denied, rename '/usr/local/lib/node_modules/pnpm'",
                                     details: ActivityDetails(title: L("Upgrade pnpm failed (exit 1)", "Nâng cấp pnpm không thành công (mã 1)"),
                                                              summary: "$ ~/Library/pnpm/pnpm self-update", output: output))
        model.activity.post(failure)
        model.cleanupResult = CleanupResult(cleaned: 14, total: 14, skipped: 0, freedBytes: 6_300_000_000, movedToTrash: false, failures: [],
                                            title: L("Auto-clean", "Tự động dọn"))
        var installed = ActivityNotice(style: .success, title: L("Done: Install sccache", "Đã xong: Cài sccache"),
                                       message: L("Next: turn it on for Cargo (build.rustc-wrapper).", "Bước tiếp: bật cho Cargo (build.rustc-wrapper)."))
        installed.action = ActivityNotice.Action(title: L("Turn on for Cargo", "Bật cho Cargo")) {}
        model.activity.post(installed)
        let previous = model.caches.selection
        model.caches.selection = Set(model.caches.report?.allSafeIDs ?? [])
        model.selectedSection = .caches
        try? await Task.sleep(for: .seconds(2))
        save(window: window(), to: "\(prefix)-activity-bar.png")
        model.caches.selection = []
        try? await Task.sleep(for: .seconds(1.5))
        save(window: window(), to: "\(prefix)-activity-bar-no-selection.png")
        model.caches.selection = previous

        // (c) Details of the failure.
        model.activity.showDetails(failure)
        try? await Task.sleep(for: .seconds(1.5))
        if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-activity-details.png") }
        model.activity.shownDetails = nil
        model.activity.end(task, with: nil)
        model.activity.dismissAll()
        try? await Task.sleep(for: .seconds(1))

        // (d) The doctor sheets: a config fix with a long diff, and a command.
        let original = (1...60).map { "# existing setting \($0)\nkey_\($0) = \"value-\($0)-with-a-fairly-long-string-that-runs-past-the-sheet-width\"" }
            .joined(separator: "\n") + "\n"
        let change = ConfigChange(path: home + "/.cargo/config.toml", originalContents: original,
                                  newContents: "[build]\nrustc-wrapper = \"/opt/homebrew/bin/sccache\"\n" + original.replacingOccurrences(of: "key_30 =", with: "key_30_renamed ="),
                                  followUp: ["Restart your terminal so builds pick up the wrapper."])
        model.doctor.confirmation = .fix(checkID: "cargo-build-cache", change: change)
        try? await Task.sleep(for: .seconds(1.5))
        if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-doctor-fix.png") }
        model.doctor.confirmation = nil
        try? await Task.sleep(for: .seconds(1))
        model.doctor.confirmation = .command(checkID: "cargo-build-cache",
                                             action: .run(id: "install-sccache", title: "Install sccache", executable: "/opt/homebrew/bin/brew", arguments: ["install", "sccache"]))
        try? await Task.sleep(for: .seconds(1.5))
        if let sheet = window()?.attachedSheet { save(window: sheet, to: "\(prefix)-doctor-command.png") }
        model.doctor.confirmation = nil
        try? await Task.sleep(for: .seconds(1))
        model.selectedSection = .overview
        if let size { window()?.setContentSize(NSSize(width: size.width, height: size.height - 28)) }
        window()?.setContentSize(NSSize(width: 1240, height: 820))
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
