import Foundation

/// Groups every scanned repository with all its worktrees, wherever they live.
///
/// Worktrees are found from each main repository's own list (`git worktree list --porcelain`), not from
/// the scan folders, so worktrees agents create elsewhere (`~/repo-x-worktrees/…`) are included: they
/// are measured with an extra scan at the same priority and merged into the report (`externalPaths`).
public enum WorktreeDiscovery {
    /// - Parameters:
    ///   - skippedPaths: what the scan skipped inside its roots (excluded folders). Checkouts there were not
    ///     measured, so they are, like checkouts outside the roots.
    ///   - unreadablePaths: never read, not even for a worktree (privacy folders without Full Disk Access
    ///     would prompt or hang; the Trash). Defaults to `defaultUnreadablePaths`.
    ///   - inspectGit: also read branch state (merged, squash-merged, upstream gone) of linked worktrees.
    public static func discover(
        _ report: ScanReport, skippedPaths: Set<String> = [], unreadablePaths: [String]? = nil,
        priority: ScanPriority = .userInitiated, progress: ScanProgress? = nil, inspectGit: Bool = true
    ) -> ScanReport {
        let lists = worktreeLists(of: report)
        guard !lists.isEmpty else {
            var result = report
            result.repositories = []
            result.externalPaths = []
            return result
        }

        // Checkouts the scan did not measure (outside the roots or in a skipped folder): measure them now.
        // Each lies wholly outside what the scan read, so nothing is measured twice.
        let skipped = Array(Set(skippedPaths.map(ScanOptions.normalize)))
        let unreadable = (unreadablePaths ?? Self.defaultUnreadablePaths()).map(ScanOptions.normalize).filter { path in
            // A protected folder the user scans on purpose is fine to measure in.
            !report.roots.contains { covered($0, by: [path]) }
        }
        // git prints real paths (/private/var/…); the scan keeps the caller's spelling (/var/…).
        let roots = report.roots + report.roots.map(resolve)
        let candidates = lists.values.flatMap { $0 }.filter { !$0.isBare && $0.prunable == nil }.map(\.path)
        let external = outermost(candidates.map(ScanOptions.normalize).filter { path in
            let scanned = covered(path, by: roots) && !covered(path, by: skipped)
            return !scanned && !covered(path, by: unreadable)
                && !roots.contains { covered($0, by: [path]) } && path != ScanOptions.normalize(NSHomeDirectory()) && path != "/"
                && FileManager.default.fileExists(atPath: path)
        })
        var merged = report
        if !external.isEmpty {
            let extra = DiskAnalyzer.analyze(
                ScanOptions(roots: external, excludedPaths: Set(skipped + unreadable), priority: priority, progress: progress),
                inspectGit: inspectGit
            )
            merged = ScanReport(
                roots: report.roots, scannedAt: report.scannedAt, stats: report.stats,
                gitDurationSeconds: report.gitDurationSeconds + extra.gitDurationSeconds,
                artifacts: (report.artifacts + extra.artifacts).sorted { $0.totals.bytes > $1.totals.bytes },
                workspaces: (report.workspaces + extra.workspaces).sorted { $0.artifactBytes > $1.artifactBytes }
            )
        }
        merged.externalPaths = external
        merged.repositories = groups(lists: lists, report: merged, external: external, priority: priority, inspectGit: inspectGit)
        return merged
    }

    /// Never read for a worktree: the Trash, and the privacy folders macOS guards without Full Disk Access.
    public static func defaultUnreadablePaths(home: String = NSHomeDirectory(), fullDiskAccess: Bool? = nil) -> [String] {
        let fullDiskAccess = fullDiskAccess ?? DiskExplorer.hasFullDiskAccess(home: home)
        return ([".Trash"] + (fullDiskAccess ? [] : HomeScanScope.privacyFolders)).map { home + "/" + $0 }
    }

    /// Worktree list of every main repository that has linked worktrees, keyed by main path.
    static func worktreeLists(of report: ScanReport) -> [String: [WorktreeListEntry]] {
        var mains = Set<String>()
        for workspace in report.workspaces {
            switch workspace.kind {
            case .repository: mains.insert(workspace.path)
            case .worktree: if let main = workspace.mainRepositoryPath { mains.insert(main) }
            }
        }
        var lists: [String: [WorktreeListEntry]] = [:]
        for main in mains where hasLinkedWorktrees(main) {
            guard let entries = WorktreeGit.list(main), entries.count > 1 else { continue }
            lists[entries[0].path] = entries
        }
        return lists
    }

    /// `.git/worktrees` has entries: skips `git worktree list` for the many repositories without any.
    static func hasLinkedWorktrees(_ main: String) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: main + "/.git/worktrees"))
            ?? (try? FileManager.default.contentsOfDirectory(atPath: main + "/worktrees")) ?? []  // bare repository
        return !names.isEmpty
    }

    static func groups(
        lists: [String: [WorktreeListEntry]], report: ScanReport, external: [String], priority: ScanPriority, inspectGit: Bool
    ) -> [RepositoryGroup] {
        var workspaces = Dictionary(report.workspaces.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        for workspace in report.workspaces where workspaces[resolve(workspace.path)] == nil {
            workspaces[resolve(workspace.path)] = workspace
        }
        let entries = lists.sorted { $0.key < $1.key }.flatMap { main, list in list.enumerated().map { (main, $0.offset == 0, $0.element) } }

        let states = LockedArray<WorktreeBranchState>(repeating: WorktreeBranchState(), count: entries.count)
        if inspectGit {
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = priority == .background ? 1 : 4
            queue.qualityOfService = priority.qualityOfService
            for (index, entry) in entries.enumerated() where !entry.1 && entry.2.prunable == nil {
                queue.addOperation {
                    priority.applyToCurrentThread()
                    states[index] = WorktreeGit.branchState(entry.2.path, branch: entry.2.branch)
                }
            }
            queue.waitUntilAllOperationsAreFinished()
        }

        var byMain: [String: [WorktreeInfo]] = [:]
        for (index, (main, isMain, entry)) in entries.enumerated() {
            let workspace = workspaces[entry.path]
            let path = workspace?.path ?? ScanOptions.normalize(entry.path)
            byMain[main, default: []].append(WorktreeInfo(
                path: path, isMain: isMain, branch: entry.branch ?? workspace?.git?.branch.flatMap { $0 == "HEAD" ? nil : $0 },
                head: entry.head, isDetached: entry.isDetached, locked: entry.locked, isPrunable: entry.prunable != nil,
                isOutsideScanRoots: covered(path, by: external),
                totalBytes: workspace?.totals.bytes ?? 0, artifactBytes: workspace?.artifactBytes ?? 0,
                artifactCount: workspace?.artifactCount ?? 0, lastActivityAt: workspace?.lastActivityAt,
                uncommittedChanges: workspace?.git?.uncommittedChanges, branchState: states[index]
            ))
        }
        return byMain.map { main, worktrees in
            RepositoryGroup(mainPath: worktrees.first(where: \.isMain)?.path ?? main, worktrees: excludingNested(worktrees))
        }
        .sorted { $0.totalBytes != $1.totalBytes ? $0.totalBytes > $1.totalBytes : $0.mainPath < $1.mainPath }
    }

    /// Workspace totals include nested checkouts (worktrees kept inside the main repository, e.g.
    /// `.worktrees/x`): subtract each checkout from its nearest enclosing one so the group sums count it once.
    static func excludingNested(_ worktrees: [WorktreeInfo]) -> [WorktreeInfo] {
        var bytes = worktrees.map(\.totalBytes), artifacts = worktrees.map(\.artifactBytes), counts = worktrees.map(\.artifactCount)
        for (index, inner) in worktrees.enumerated() {
            let parent = worktrees.indices
                .filter { $0 != index && inner.path.hasPrefix(worktrees[$0].path + "/") }
                .max { worktrees[$0].path.count < worktrees[$1].path.count }
            guard let parent else { continue }
            bytes[parent] -= inner.totalBytes
            artifacts[parent] -= inner.artifactBytes
            counts[parent] -= inner.artifactCount
        }
        let mains = worktrees.filter(\.isMain)
        let linked = worktrees.enumerated().filter { !$0.element.isMain }.sorted { $0.element.path < $1.element.path }
        return (mains.map { worktrees.firstIndex(of: $0)! } + linked.map(\.offset)).map { index in
            let w = worktrees[index]
            return WorktreeInfo(
                path: w.path, isMain: w.isMain, branch: w.branch, head: w.head, isDetached: w.isDetached, locked: w.locked,
                isPrunable: w.isPrunable, isOutsideScanRoots: w.isOutsideScanRoots, totalBytes: max(0, bytes[index]),
                artifactBytes: max(0, artifacts[index]), artifactCount: max(0, counts[index]), lastActivityAt: w.lastActivityAt,
                uncommittedChanges: w.uncommittedChanges, branchState: w.branchState
            )
        }
    }

    /// Real path (symlinks resolved), or the path itself when it does not exist.
    static func resolve(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    static func covered(_ path: String, by roots: [String]) -> Bool {
        roots.contains { root in root == "/" || path == root || path.hasPrefix(root + "/") }
    }

    /// Drops paths inside another path of the list (one scan measures both).
    static func outermost(_ paths: [String]) -> [String] {
        let unique = Array(Set(paths)).sorted()
        return unique.filter { path in !unique.contains { $0 != path && path.hasPrefix($0 + "/") } }
    }
}

extension WorktreeDiscovery {
    /// Runs discovery on a dedicated thread at the scan's priority (blocking git and I/O stay off the pool).
    public static func discover(
        _ report: ScanReport, skippedPaths: Set<String> = [], unreadablePaths: [String]? = nil,
        priority: ScanPriority = .userInitiated, progress: ScanProgress? = nil, inspectGit: Bool = true
    ) async -> ScanReport {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                priority.applyToCurrentThread()
                continuation.resume(returning: discover(
                    report, skippedPaths: skippedPaths, unreadablePaths: unreadablePaths, priority: priority, progress: progress,
                    inspectGit: inspectGit
                ))
            }
        }
    }
}
