import Foundation

/// Entry point: scans the filesystem, then enriches workspaces with git state.
public enum DiskAnalyzer {
    public static func analyze(_ options: ScanOptions, inspectGit: Bool = true) -> ScanReport {
        let priority = options.priority == .background ? "background" : "user-initiated"
        DiskCareLog.scan.info("Scan started: \(options.roots.count) roots, \(priority, privacy: .public)")
        let tree = FileSystemScanner.scan(options)
        let result = report(from: tree, inspectGit: inspectGit, priority: options.priority, progress: options.progress)
        let stats = result.stats, outcome = options.progress?.isCancelled == true ? "cancelled" : "finished"
        DiskCareLog.scan.notice(
            "Scan \(outcome, privacy: .public) in \(stats.durationSeconds, format: .fixed(precision: 1)) s + git \(result.gitDurationSeconds, format: .fixed(precision: 1)) s: \(stats.directories) dirs, \(stats.files) files, \(stats.errors) unreadable, \(result.artifacts.count) artifacts"
        )
        return result
    }

    public static func analyze(_ options: ScanOptions, inspectGit: Bool = true) async -> ScanReport {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                options.priority.applyToCurrentThread()
                continuation.resume(returning: analyze(options, inspectGit: inspectGit))
            }
        }
    }

    static func report(
        from tree: ScanTree, inspectGit: Bool, priority: ScanPriority = .userInitiated, progress: ScanProgress? = nil,
        home: String = NSHomeDirectory()
    ) -> ScanReport {
        let nodes = tree.nodes
        // A dotfiles repository at home would make the whole home folder one project (and `git status` walk
        // all of it). Hidden folders in home hold tool installs (`~/.nvm`, `~/.pyenv`, `~/.vscode`) and the
        // plugins tools clone (`~/.local/share/nvim/lazy/<plugin>`, `~/.oh-my-zsh/custom/plugins/…`): their
        // `node_modules` or `dist` is the tool itself. Inside them only worktrees count as projects (agents'
        // folders like `~/.codex/worktrees`, or any repository with linked worktrees).
        let home = ScanOptions.normalize(home)
        let toolFolders = home + "/."
        let agentFolders = Self.agentWorktreeFolders.map { home + "/" + $0 }
        let isWorkspace = { (node: DirectoryNode) in
            guard node.path != home, Self.isWorkspace(node) else { return false }
            guard node.path.hasPrefix(toolFolders) else { return true }
            return agentFolders.contains { node.path.hasPrefix($0 + "/") }
                || (node.markers.contains(.gitFile) && GitInspector.mainRepository(ofWorktree: node.path) != nil)  // not a submodule
                || WorktreeDiscovery.hasLinkedWorktrees(node.path)
        }
        // Nearest enclosing workspace for every node; parents come first, so one forward pass suffices.
        var workspaceOf = [Int32](repeating: -1, count: nodes.count)
        for node in nodes {
            let inherited = node.parent >= 0 ? workspaceOf[Int(node.parent)] : -1
            workspaceOf[Int(node.id)] = isWorkspace(node) ? node.id : inherited
        }

        var artifacts: [ArtifactEntry] = []
        var artifactBytes: [Int32: Int64] = [:]
        var artifactCount: [Int32: Int] = [:]
        for node in nodes {
            guard let kind = node.artifact, kind.isRegenerable, node.total.bytes > 0 else { continue }
            let workspace = workspaceOf[Int(node.id)]
            if workspace < 0, node.path.hasPrefix(toolFolders) { continue }
            let owner = node.parent >= 0 ? nodes[Int(node.parent)].latestSourceModification : 0
            artifacts.append(ArtifactEntry(
                path: node.path, kind: kind, totals: node.total,
                workspacePath: workspace >= 0 ? nodes[Int(workspace)].path : nil,
                projectLastChangeAt: owner > 0 ? Date(timeIntervalSince1970: TimeInterval(owner)) : nil
            ))
            // Credit the artifact to every enclosing workspace (nested repos included).
            var current = workspace
            while current >= 0 {
                artifactBytes[current, default: 0] += node.total.bytes
                artifactCount[current, default: 0] += 1
                let parent = nodes[Int(current)].parent
                current = parent >= 0 ? workspaceOf[Int(parent)] : -1
            }
        }

        var workspaces: [WorkspaceEntry] = nodes.compactMap { node in
            guard isWorkspace(node) else { return nil }
            let isWorktree = node.markers.contains(.gitFile) && !node.markers.contains(.gitDirectory)
            return WorkspaceEntry(
                path: node.path,
                kind: isWorktree ? .worktree : .repository,
                mainRepositoryPath: isWorktree ? GitInspector.mainRepository(ofWorktree: node.path) : nil,
                totals: node.total,
                artifactBytes: artifactBytes[node.id] ?? 0,
                artifactCount: artifactCount[node.id] ?? 0,
                lastSourceChangeAt: node.latestSourceModification > 0
                    ? Date(timeIntervalSince1970: TimeInterval(node.latestSourceModification)) : nil
            )
        }

        let gitClock = ContinuousClock.now
        if inspectGit {
            // `git status` walks the whole repository: only where there is something to clean.
            let inspected = gitCandidates(workspaces)
            let infos = GitInspector.inspect(inspected.map { workspaces[$0].path }, priority: priority, progress: progress)
            for (index, info) in zip(inspected, infos) { workspaces[index].git = info }
        }
        let gitDuration = (ContinuousClock.now - gitClock).seconds

        return ScanReport(
            roots: tree.roots,
            scannedAt: Date(),
            stats: tree.stats,
            gitDurationSeconds: gitDuration,
            artifacts: artifacts.sorted { $0.totals.bytes > $1.totals.bytes },
            workspaces: workspaces.sorted { $0.artifactBytes > $1.artifactBytes }
        )
    }

    /// Indices of workspaces worth `git status`: those holding artifacts, worktrees, and the main
    /// repositories of those worktrees. Scanning all of home finds many repositories with nothing to
    /// clean (`~/.oh-my-zsh`, tool checkouts).
    static func gitCandidates(_ workspaces: [WorkspaceEntry]) -> [Int] {
        let mains = Set(workspaces.compactMap(\.mainRepositoryPath).map(ScanOptions.normalize))
        return workspaces.indices.filter { index in
            let workspace = workspaces[index]
            return workspace.artifactCount > 0 || workspace.kind == .worktree || mains.contains(workspace.path)
        }
    }

    /// Hidden folders in home where coding agents keep their checkouts: repositories there are projects.
    static let agentWorktreeFolders = [".codex/worktrees", ".claude/worktrees", ".cursor/worktrees", ".devdy", ".conductor"]

    private static func isWorkspace(_ node: DirectoryNode) -> Bool {
        node.artifact == nil && !node.markers.isDisjoint(with: .anyGit)
    }
}
