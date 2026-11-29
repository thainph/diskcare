import DiskCareCore
import SwiftUI

/// Stale-worktree cleanup actions for the review sheet (`WorktreeCleanup`).
struct WorktreeCandidates {
    /// Build folders of stale worktrees (code, branch and changes stay).
    var staleArtifacts: [CleanupCandidate] = []
    /// `git worktree remove` of clean stale worktrees (branch kept).
    var removals: [CleanupCandidate] = []
    /// `git worktree prune` per repository with missing worktree directories.
    var prunes: [CleanupCandidate] = []
    /// Per linked worktree: its build folders and, where nothing would be lost, its removal (picked by hand).
    var manual: [String: WorktreeCleanup.ManualActions] = [:]

    /// Everything the review sheet may be asked for; suggestions first.
    var all: [CleanupCandidate] {
        staleArtifacts + removals + prunes + manual.values.flatMap { $0.artifacts + [$0.removal].compactMap { $0 } }
    }
}

struct WorktreeKey: Equatable {
    let scannedAt: Date
    let idleDays: Int
    let ignored: Set<String>
}

extension AppModel {
    var repositories: [RepositoryGroup] { report?.repositories ?? [] }

    /// Memoized per scan and idle-days setting; ignored projects are left out.
    var worktreeCandidates: WorktreeCandidates {
        guard let report else { return WorktreeCandidates() }
        let key = WorktreeKey(scannedAt: report.scannedAt, idleDays: settings.idleDays, ignored: settings.ignoredProjects)
        if let cached = worktreeCache, cached.key == key { return cached.value }
        let value = WorktreeCandidates(
            staleArtifacts: WorktreeCleanup.staleArtifactCandidates(report, idleDays: key.idleDays, excludedWorkspaces: key.ignored),
            removals: WorktreeCleanup.removalCandidates(report, idleDays: key.idleDays, excludedWorkspaces: key.ignored),
            prunes: WorktreeCleanup.pruneCandidates(report),
            manual: WorktreeCleanup.manualActions(report)
        )
        worktreeCache = (key, value)
        return value
    }

    subscript(worktreeSelected path: String) -> Bool {
        get { worktreeSelection.contains(path) }
        set { if newValue { worktreeSelection.insert(path) } else { worktreeSelection.remove(path) } }
    }

    /// Selected worktrees that still exist in the latest scan.
    var selectedWorktrees: [WorktreeInfo] {
        repositories.flatMap(\.linkedWorktrees).filter { worktreeSelection.contains($0.path) }
    }

    /// Build folders of the selected worktrees.
    var selectedWorktreeBuilds: [CleanupCandidate] {
        selectedWorktrees.flatMap { worktreeCandidates.manual[$0.path]?.artifacts ?? [] }
    }

    /// Removals of the selected worktrees that are allowed.
    var selectedWorktreeRemovals: [CleanupCandidate] {
        selectedWorktrees.compactMap { worktreeCandidates.manual[$0.path]?.removal }
    }

    /// Selects the stale worktrees of one repository (or all) and shows them.
    func selectStaleWorktrees(in group: RepositoryGroup) {
        worktreeSelection.formUnion(group.staleWorktrees(idleDays: settings.idleDays).filter { $0.unavailableReason == nil }.map(\.path))
        expandedRepositories.insert(group.id)
    }

    /// Every stale worktree of every repository.
    func selectAllStaleWorktrees() {
        for group in repositories where !group.staleWorktrees(idleDays: settings.idleDays).isEmpty { selectStaleWorktrees(in: group) }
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
}

/// A repository without linked worktrees, with its build folders (the Projects page below the worktree repos).
struct PlainRepository: Identifiable {
    var id: String { workspace.path }
    let workspace: WorkspaceEntry
    /// Its own build folders (not those of nested repositories), largest first.
    let builds: [CleanupCandidate]

    var buildBytes: Int64 { builds.reduce(0) { $0 + $1.bytes } }
    var name: String { (workspace.path as NSString).lastPathComponent }
}

extension AppModel {
    /// Repositories that are not part of a worktree group and have build folders, largest builds first.
    var plainRepositories: [PlainRepository] {
        guard let report else { return [] }
        let grouped = Set(repositories.flatMap { $0.worktrees.map(\.path) })
        let candidates = manualCandidates
        var result = report.workspaces.filter { $0.kind == .repository && !grouped.contains($0.path) }.compactMap { workspace -> PlainRepository? in
            let builds = (candidates[workspace.path] ?? []).filter { $0.action == .deleteArtifact }
            return builds.isEmpty ? nil : PlainRepository(workspace: workspace, builds: builds)
        }
        result.sort { $0.buildBytes > $1.buildBytes }
        return result
    }

    /// Build folders outside any git repository: the "Outside repositories" card.
    var looseBuilds: [CleanupCandidate] {
        report.map { CleanupPlanner.looseCandidates($0) } ?? []
    }

    /// Every build folder the Projects page shows a checkbox for (plain repositories and loose ones).
    /// Worktree builds are picked through their worktree.
    var visibleBuilds: [CleanupCandidate] {
        plainRepositories.flatMap(\.builds) + looseBuilds
    }

    /// Build folders the cleanup plan suggests (idle repositories, leftovers): marked stale on the page.
    var idleBuildPaths: Set<String> {
        Set(plan.filter { $0.action == .deleteArtifact }.map(\.path))
    }

    /// Drops picks the page no longer shows (a repository that gained worktrees, a folder that is gone),
    /// so nothing hidden is cleaned. Called whenever the report changes.
    func pruneSelections() {
        let builds = Set(visibleBuilds.map(\.path))
        selectedPlanPaths.formIntersection(builds)
        let worktrees = Set(repositories.flatMap(\.linkedWorktrees).map(\.path).filter { worktreeCandidates.manual[$0] != nil })
        worktreeSelection.formIntersection(worktrees)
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

    /// Build folders duplicated between a repository's worktrees (`WorktreeDuplicationCheck`), memoized per scan.
    func duplication(of group: RepositoryGroup) -> WorktreeDuplicationCheck.Finding? {
        guard let report else { return nil }
        if duplicationCache?.scannedAt != report.scannedAt {
            duplicationCache = (report.scannedAt, WorktreeDuplicationCheck.findings(in: report))
        }
        return duplicationCache?.findings.first { $0.group.mainPath == group.mainPath }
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
