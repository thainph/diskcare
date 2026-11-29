import DiskCareCore
import SwiftUI

extension AppModel {
    var repositories: [RepositoryGroup] { projects.repositories }
    var worktreeCandidates: WorktreeCandidates { projects.worktreeCandidates }
    var plan: [CleanupCandidate] { projects.plan }
    var manualCandidates: [String: [CleanupCandidate]] { projects.manualCandidates }

    /// A row's checkbox. With Shift held, every row between the last one ticked and this one (same
    /// repository, list order) takes the same state.
    subscript(worktreeSelected path: String) -> Bool {
        get { worktreeSelection.contains(path) }
        set {
            defer { worktreeSelectionAnchor = path }
            if NSEvent.modifierFlags.contains(.shift), let anchor = worktreeSelectionAnchor, anchor != path,
               let card = projects.repositoryCards.first(where: { $0.selection.selectable.contains(path) }) {
                let order = card.displayOrder
                if let from = order.firstIndex(of: anchor), let to = order.firstIndex(of: path) {
                    setWorktrees(Array(order[min(from, to)...max(from, to)]), selected: newValue)
                    return
                }
            }
            if newValue { worktreeSelection.insert(path) } else { worktreeSelection.remove(path) }
        }
    }

    // MARK: Picking many worktrees

    /// Ticks or unticks these worktrees in one change (one re-render).
    func setWorktrees(_ paths: [String], selected: Bool) {
        var selection = worktreeSelection
        if selected { selection.formUnion(paths) } else { selection.subtract(paths) }
        if selection != worktreeSelection { worktreeSelection = selection }
    }

    /// A filter chip: the repository's picks become exactly this group; clicking it again unticks them.
    func selectExactly(_ paths: [String], in card: RepositoryCardData) {
        let group = Set(paths)
        var selection = worktreeSelection
        let current = selection.intersection(card.selection.selectable)
        selection.subtract(card.selection.selectable)
        if current != group { selection.formUnion(group) }
        worktreeSelection = selection
        expandedRepositories.insert(card.id)
    }

    /// The repository checkbox (and a section's): all of them, or none when all are already ticked.
    func toggleAll(_ paths: [String]) {
        setWorktrees(paths, selected: !paths.allSatisfy(worktreeSelection.contains))
    }

    /// ⌘A on the Projects page: every worktree that may be picked.
    func selectAllWorktreesOnPage() {
        setWorktrees(projects.allSelectable, selected: true)
        let builds = Set(visibleBuilds.map(\.path))
        if !builds.isSubset(of: selectedPlanPaths) { selectedPlanPaths.formUnion(builds) }
    }

    /// Everything the Projects page offers is ticked (worktrees and build folders).
    var allProjectsSelected: Bool {
        !projects.allSelectable.isEmpty || !projects.visibleBuilds.isEmpty
            ? projects.allSelectable.allSatisfy(worktreeSelection.contains) && projects.visibleBuilds.allSatisfy { selectedPlanPaths.contains($0.path) }
            : false
    }

    /// "Select quickly" menu: exactly these worktrees across the page.
    func quickSelect(_ paths: [String]) {
        let selection = Set(paths)
        if selection != worktreeSelection { worktreeSelection = selection }
        for card in projects.repositoryCards where card.selection.selectable.contains(where: selection.contains) {
            expandedRepositories.insert(card.id)
        }
    }

    /// Selected worktrees that still exist in the latest scan.
    var selectedWorktrees: [WorktreeInfo] {
        projects.linkedWorktrees.filter { worktreeSelection.contains($0.path) }
    }

    /// Build folders of the selected worktrees.
    var selectedWorktreeBuilds: [CleanupCandidate] {
        selectedWorktrees.flatMap { worktreeCandidates.manual[$0.path]?.artifacts ?? [] }
    }

    /// Removals of the selected worktrees that are allowed.
    var selectedWorktreeRemovals: [CleanupCandidate] {
        selectedWorktrees.compactMap { worktreeCandidates.manual[$0.path]?.removal }
    }

    /// "Remove worktrees + builds" of these worktrees and build folders (`WorktreeRemovalPlan`).
    func removalPlan(worktrees: [WorktreeInfo], builds: [CleanupCandidate]) -> WorktreeRemovalPlan {
        let mainBuilds = Dictionary(projects.repositoryCards.compactMap { card in card.mainRow.map { ($0.id, $0.artifacts) } },
                                    uniquingKeysWith: { first, _ in first })
        return WorktreeRemovalPlan(worktrees: worktrees, repositories: projects.repositories, manual: worktreeCandidates.manual,
                                   mainBuilds: mainBuilds, prunes: worktreeCandidates.prunes, buildFolders: builds)
    }

    /// Selects the stale worktrees of one repository (or all) and shows them.
    func selectStaleWorktrees(in group: RepositoryGroup) {
        guard let card = projectsNow().repositoryCards.first(where: { $0.id == group.id }) else { return }
        worktreeSelection.formUnion(card.staleSelectable)
        expandedRepositories.insert(group.id)
    }

    /// Every stale worktree of every repository.
    func selectAllStaleWorktrees() {
        for card in projectsNow().repositoryCards where card.hasStale {
            worktreeSelection.formUnion(card.staleSelectable)
            expandedRepositories.insert(card.id)
        }
    }

    /// Growth of everything in the repository's checkouts over the feed's period (its repository row, or
    /// its separate artifact rows when it has no group row).
    func growth(of group: RepositoryGroup) -> Int64? {
        guard let feed = growth.feed else { return nil }
        if let row = feed.items.first(where: { $0.id == "repo:" + group.mainPath }) { return row.delta }
        let inside = feed.items.filter { item in
            item.kind == .artifact && item.path.map { path in group.worktrees.contains { path.hasPrefix($0.path + "/") } } == true
        }
        return inside.reduce(0) { $0 + $1.delta }
    }

    /// Repositories that are not part of a worktree group and have build folders, largest builds first.
    var plainRepositories: [PlainRepository] { projects.plainRepositories }

    /// Build folders outside any git repository: the "Outside repositories" card.
    var looseBuilds: [CleanupCandidate] { projects.looseBuilds }

    /// Every build folder the Projects page shows a checkbox for (plain repositories and loose ones).
    /// Worktree builds are picked through their worktree.
    var visibleBuilds: [CleanupCandidate] { projects.visibleBuilds }

    /// Visible build folders the cleanup plan suggests (idle repositories, leftovers): marked stale on the page.
    var idleBuildPaths: Set<String> { projects.idleBuildPaths }

    /// Drops picks the page no longer shows (a repository that gained worktrees, a folder that is gone),
    /// so nothing hidden is cleaned. Called whenever the projects snapshot changes.
    func pruneSelections() {
        let builds = Set(visibleBuilds.map(\.path))
        if !selectedPlanPaths.isSubset(of: builds) { selectedPlanPaths.formIntersection(builds) }
        let worktrees = Set(projects.linkedWorktrees.map(\.path).filter { worktreeCandidates.manual[$0] != nil })
        if !worktreeSelection.isSubset(of: worktrees) { worktreeSelection.formIntersection(worktrees) }
    }

    /// Feed growth of the artifacts below `path` (inside repository rows too).
    func growth(ofPath path: String) -> Int64? {
        guard let feed = growth.feed else { return nil }
        let items = feed.items.flatMap { $0.repository?.children ?? [$0] }
        return items.filter { $0.kind == .artifact && $0.path.map { $0.hasPrefix(path + "/") } == true }.reduce(0) { $0 + $1.delta }
    }

    /// Is the repository's growth row abnormal right now?
    func isGrowingAbnormally(_ group: RepositoryGroup) -> Bool {
        abnormalRows.contains { $0.id == "repo:" + group.mainPath || ($0.item?.path.map { path in group.worktree(containing: path) != nil } ?? false) }
    }

    /// Build folders duplicated between a repository's worktrees (`WorktreeDuplicationCheck`).
    func duplication(of group: RepositoryGroup) -> WorktreeDuplicationCheck.Finding? {
        projects.duplications[group.mainPath]
    }

    // MARK: Snapshot

    /// What the current projects snapshot must be built from.
    var projectsKey: ProjectsSnapshot.Key {
        ProjectsSnapshot.Key(
            revision: reportRevision, idleDays: settings.idleDays, minimumMB: settings.minimumArtifactMB,
            removeMergedWorktrees: settings.removeMergedWorktrees, ignored: settings.ignoredProjects, language: AppLanguage.resolved
        )
    }

    /// Rebuilds the projects snapshot off the main thread after the report or a setting changed; the page
    /// keeps showing the previous one meanwhile.
    func refreshProjects() {
        let key = projectsKey
        guard key != projects.key, key != pendingProjectsKey else { return }
        pendingProjectsKey = key
        let report = report
        projectsTask?.cancel()
        projectsTask = Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) { ProjectsSnapshot.build(report, key: key) }.value
            guard let self, !Task.isCancelled, key == projectsKey else { return }
            applyProjects(built)
        }
    }

    /// The snapshot for the current report and settings, built right away when the background build has
    /// not finished: for actions (reviews, selections), never for view bodies.
    @discardableResult
    func projectsNow() -> ProjectsSnapshot {
        let key = projectsKey
        if projects.key != key {
            projectsTask?.cancel()
            applyProjects(ProjectsSnapshot.build(report, key: key))
        }
        return projects
    }

    private func applyProjects(_ snapshot: ProjectsSnapshot) {
        projects = snapshot
        if let cleaned = recentlyCleaned, snapshot.key.revision >= cleaned.revision { recentlyCleaned = nil }
        pendingProjectsKey = nil
        pruneSelections()
    }
}

extension ArtifactKind {
    /// Plain-language name shown in the app (the raw value stays the CLI/JSON identifier).
    var displayName: String {
        switch self {
        case .nodeModules: L("Node packages (node_modules)", "Gói Node (node_modules)")
        case .jsFrameworkBuild: L("Framework build (.next / .nuxt)", "Build framework (.next / .nuxt)")
        case .jsToolCache: L("JS tool cache (.turbo…)", "Cache công cụ JS (.turbo…)")
        case .jsBuildOutput: L("Build output (dist / build)", "Output build (dist / build)")
        case .terraform: L("Terraform providers (.terraform)", "Provider Terraform (.terraform)")
        case .terragruntCache: L("Terragrunt cache", "Cache Terragrunt")
        case .cargoTarget: L("Rust build (target)", "Build Rust (target)")
        case .pythonVenv: L("Python virtualenv", "Virtualenv Python")
        case .pythonCache: L("Python bytecode cache", "Cache bytecode Python")
        case .composerVendor: L("PHP packages (vendor)", "Gói PHP (vendor)")
        case .cocoaPods: "CocoaPods (Pods)"
        case .gradle: L("Gradle build", "Build Gradle")
        case .dartTool: L("Dart / Flutter build", "Build Dart / Flutter")
        case .xcodeDerivedData: "Xcode DerivedData"
        case .cleanupLeftover: L("Unfinished DiskCare cleanup", "Lần dọn dở của DiskCare")
        case .gitMetadata: L("Git metadata", "Dữ liệu Git")
        }
    }
}
