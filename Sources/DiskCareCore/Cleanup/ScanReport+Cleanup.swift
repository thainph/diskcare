import Foundation

extension ScanReport {
    /// The report after a cleanup, without rescanning: removed build folders and worktrees are gone, the
    /// sizes of the workspaces, repositories and scan that held them shrink by what was removed, and pruned
    /// repositories lose their missing worktrees. Failed outcomes change nothing. `scannedAt` is kept: this is
    /// still the same scan, minus what DiskCare deleted.
    public func applyingCleanup(_ outcomes: [CleanupOutcome]) -> ScanReport {
        let succeeded = outcomes.filter(\.succeeded).map(\.candidate)
        let removedWorktrees = Set(succeeded.filter { $0.action == .removeWorktree }.map(\.path))
        let prunedRepositories = Set(succeeded.filter { $0.action == .pruneWorktrees }.compactMap(\.mainRepositoryPath))
        let removedArtifactPaths = Set(succeeded.filter { $0.action == .deleteArtifact }.map(\.path))
        guard !(removedWorktrees.isEmpty && prunedRepositories.isEmpty && removedArtifactPaths.isEmpty) else { return self }

        func inside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        func inRemovedWorktree(_ path: String) -> Bool { removedWorktrees.contains { inside(path, $0) } }
        // What disappeared, as measured by this scan: build folders (outside removed worktrees) and whole worktrees.
        let removedArtifacts = artifacts.filter { removedArtifactPaths.contains($0.path) && !inRemovedWorktree($0.path) }
        let removedCheckouts = workspaces.filter { removedWorktrees.contains($0.path) }
        func removedArtifactBytes(under folder: String) -> (bytes: Int64, count: Int) {
            // Only scanned (non-external) artifacts: external ones are not in this workspace's totals.bytes.
            let inside = removedArtifacts.filter { inside($0.path, folder) && $0.path != folder && !isExternal($0.path) }
            return (inside.reduce(0) { $0 + $1.totals.bytes }, inside.count)
        }
        func removedCheckoutBytes(under folder: String) -> (bytes: Int64, artifacts: Int64, count: Int) {
            // Only non-external, top-level removed checkouts: external ones are not in this workspace's
            // totals.bytes, and nested ones are already included in their parent checkout's total.
            let nested = removedCheckouts.filter { checkout in
                checkout.path.hasPrefix(folder + "/")
                    && !isExternal(checkout.path)
                    && !removedCheckouts.contains { other in
                        other.path != checkout.path
                            && checkout.path.hasPrefix(other.path + "/")
                            && other.path.hasPrefix(folder + "/")
                    }
            }
            return (nested.reduce(0) { $0 + $1.totals.bytes }, nested.reduce(0) { $0 + $1.artifactBytes }, nested.reduce(0) { $0 + $1.artifactCount })
        }
        func gone(_ path: String) -> Bool { removedArtifactPaths.contains { inside(path, $0) } || inRemovedWorktree(path) }

        let keptWorkspaces = workspaces.filter { !gone($0.path) }.map { workspace -> WorkspaceEntry in
            let builds = removedArtifactBytes(under: workspace.path), checkouts = removedCheckoutBytes(under: workspace.path)
            guard builds.count > 0 || checkouts.bytes > 0 else { return workspace }
            var totals = workspace.totals
            totals.bytes = max(0, totals.bytes - builds.bytes - checkouts.bytes)
            return WorkspaceEntry(
                path: workspace.path, kind: workspace.kind, mainRepositoryPath: workspace.mainRepositoryPath, totals: totals,
                artifactBytes: max(0, workspace.artifactBytes - builds.bytes - checkouts.artifacts),
                artifactCount: max(0, workspace.artifactCount - builds.count - checkouts.count),
                lastSourceChangeAt: workspace.lastSourceChangeAt, git: workspace.git
            )
        }

        // Bytes and file counts the scan itself measured (extra worktree scans are not in `stats`).
        let scannedNonExternal = removedArtifacts.filter { !isExternal($0.path) }
        let scannedTopCheckouts = removedCheckouts.filter { checkout in
            !isExternal(checkout.path) && !removedCheckouts.contains { checkout.path.hasPrefix($0.path + "/") }
        }
        let scannedRemovedBytes = scannedNonExternal.reduce(0) { $0 + $1.totals.bytes }
            + scannedTopCheckouts.reduce(0) { $0 + $1.totals.bytes }
        let scannedRemovedFiles = scannedNonExternal.reduce(0) { $0 + $1.totals.files }
            + scannedTopCheckouts.reduce(0) { $0 + $1.totals.files }
        var stats = self.stats
        stats.bytes = max(0, stats.bytes - scannedRemovedBytes)
        stats.files = max(0, stats.files - scannedRemovedFiles)

        var result = ScanReport(
            roots: roots, scannedAt: scannedAt, stats: stats, gitDurationSeconds: gitDurationSeconds,
            artifacts: artifacts.filter { !gone($0.path) }, workspaces: keptWorkspaces
        )
        result.externalPaths = externalPaths?.filter { !inRemovedWorktree($0) }
        result.repositories = repositories?.compactMap { group -> RepositoryGroup? in
            let pruned = prunedRepositories.contains(group.mainPath)
            let worktrees = group.worktrees.filter { worktree in
                !removedWorktrees.contains(worktree.path) && !(pruned && worktree.isPrunable)
            }.map { worktree -> WorktreeInfo in
                // Build folders count for the deepest checkout holding them, like discovery.
                let builds = removedArtifacts.filter { group.worktree(containing: $0.path)?.path == worktree.path }
                guard !builds.isEmpty else { return worktree }
                let bytes = builds.reduce(Int64(0)) { $0 + $1.totals.bytes }
                return WorktreeInfo(
                    path: worktree.path, isMain: worktree.isMain, branch: worktree.branch, head: worktree.head,
                    isDetached: worktree.isDetached, locked: worktree.locked, isPrunable: worktree.isPrunable,
                    isOutsideScanRoots: worktree.isOutsideScanRoots, totalBytes: max(0, worktree.totalBytes - bytes),
                    artifactBytes: max(0, worktree.artifactBytes - bytes), artifactCount: max(0, worktree.artifactCount - builds.count),
                    lastActivityAt: worktree.lastActivityAt, uncommittedChanges: worktree.uncommittedChanges,
                    branchState: worktree.branchState, unavailableReason: worktree.unavailableReason, ignoredUserFiles: worktree.ignoredUserFiles
                )
            }
            guard worktrees.contains(where: { !$0.isMain }) else { return nil }
            return RepositoryGroup(mainPath: group.mainPath, worktrees: worktrees)
        }
        return result
    }
}
