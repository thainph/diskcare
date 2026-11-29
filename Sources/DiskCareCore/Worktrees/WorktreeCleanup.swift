import Foundation

/// Cleanup candidates for stale linked worktrees. Nothing here is preselected by itself; every item
/// goes through the same review and `Cleaner` (DeletionGuard, re-checks right before acting).
public enum WorktreeCleanup {
    /// Build folders of stale worktrees. Code, branch and uncommitted changes stay; the folders are
    /// regenerable, so dirty worktrees qualify too.
    public static func staleArtifactCandidates(
        _ report: ScanReport, idleDays: Int, excludedWorkspaces: Set<String> = [], now: Date = Date()
    ) -> [CleanupCandidate] {
        var candidates: [CleanupCandidate] = []
        for group in report.repositories ?? [] {
            let stale = Dictionary(uniqueKeysWithValues: group.linkedWorktrees.compactMap { worktree -> (String, WorktreeStaleness)? in
                guard !excludedWorkspaces.contains(worktree.path) else { return nil }
                let staleness = worktree.staleness(idleDays: idleDays, now: now)
                return staleness.isStale ? (worktree.path, staleness) : nil
            })
            guard !stale.isEmpty else { continue }
            for artifact in report.artifacts where artifact.kind.isRegenerable && artifact.totals.bytes > 0 {
                guard let worktree = group.worktree(containing: artifact.path), let staleness = stale[worktree.path] else { continue }
                candidates.append(CleanupCandidate(
                    action: .deleteArtifact, path: artifact.path, kind: artifact.kind,
                    bytes: artifact.totals.bytes, hardlinkedBytes: artifact.totals.hardlinkedBytes,
                    idleDays: worktree.idleDays(now: now), workspacePath: worktree.path, mainRepositoryPath: group.mainPath,
                    reason: "stale worktree: " + staleness.text
                ))
            }
        }
        return candidates.sorted { $0.bytes > $1.bytes }
    }

    /// `git worktree remove` (no `--force`) of stale worktrees with a finished branch (merged, squash-merged,
    /// upstream gone) that git removes without force: clean, unlocked, on a branch (`WorktreeInfo.isRemovable`).
    /// The branch is kept. Idle-only worktrees get build cleanup only.
    public static func removalCandidates(
        _ report: ScanReport, idleDays: Int, excludedWorkspaces: Set<String> = [], now: Date = Date()
    ) -> [CleanupCandidate] {
        (report.repositories ?? []).flatMap { group in
            group.linkedWorktrees.compactMap { worktree -> CleanupCandidate? in
                let staleness = worktree.staleness(idleDays: idleDays, now: now)
                guard staleness.isStale, worktree.isRemovable, !excludedWorkspaces.contains(worktree.path) else { return nil }
                return CleanupCandidate(
                    action: .removeWorktree, path: worktree.path, kind: nil, bytes: worktree.totalBytes, hardlinkedBytes: 0,
                    idleDays: worktree.idleDays(now: now), workspacePath: worktree.path, mainRepositoryPath: group.mainPath,
                    reason: "stale worktree, clean: " + staleness.text
                )
            }
        }
        .sorted { $0.bytes > $1.bytes }
    }

    /// What can be done to one linked worktree by hand.
    public struct ManualActions: Sendable {
        /// Its build folders (regenerable, whatever the git state).
        public var artifacts: [CleanupCandidate] = []
        /// `git worktree remove` when allowed (`WorktreeInfo.manualRemovalBlocker`), even unmerged.
        public var removal: CleanupCandidate?

        public var artifactBytes: Int64 { artifacts.reduce(0) { $0 + $1.bytes } }

        public init(artifacts: [CleanupCandidate] = [], removal: CleanupCandidate? = nil) {
            self.artifacts = artifacts
            self.removal = removal
        }
    }

    /// Every linked worktree's build folders and, where safe, its removal, keyed by worktree path. Nothing
    /// is suggested from here: the user picks worktrees, the review sheet confirms.
    public static func manualActions(_ report: ScanReport, now: Date = Date()) -> [String: ManualActions] {
        var result: [String: ManualActions] = [:]
        for group in report.repositories ?? [] {
            for worktree in group.linkedWorktrees where worktree.unavailableReason == nil {
                var actions = ManualActions()
                if worktree.manualRemovalBlocker == nil {
                    let finished = worktree.isFinished ? "branch finished" : "branch \(worktree.branch ?? "?") not merged, kept"
                    actions.removal = CleanupCandidate(
                        action: .removeWorktree, path: worktree.path, kind: nil, bytes: worktree.totalBytes, hardlinkedBytes: 0,
                        idleDays: worktree.idleDays(now: now), workspacePath: worktree.path, mainRepositoryPath: group.mainPath,
                        reason: "picked by hand, clean, " + finished
                    )
                }
                result[worktree.path] = actions
            }
            for artifact in report.artifacts where artifact.kind.isRegenerable && artifact.totals.bytes > 0 {
                guard let worktree = group.worktree(containing: artifact.path), !worktree.isMain, result[worktree.path] != nil else { continue }
                result[worktree.path]?.artifacts.append(CleanupCandidate(
                    action: .deleteArtifact, path: artifact.path, kind: artifact.kind,
                    bytes: artifact.totals.bytes, hardlinkedBytes: artifact.totals.hardlinkedBytes,
                    idleDays: worktree.idleDays(now: now), workspacePath: worktree.path, mainRepositoryPath: group.mainPath,
                    reason: "worktree build folder, picked by hand"
                ))
            }
        }
        return result
    }

    /// Forgetting worktree entries whose directory is gone, per repository. Each entry is checked again and
    /// removed on its own (`WorktreeGit.prunableEntries`); entries on unmounted drives are never included.
    /// Frees no space; picked by hand like everything else.
    public static func pruneCandidates(_ report: ScanReport) -> [CleanupCandidate] {
        (report.repositories ?? []).compactMap { group in
            let prunable = group.linkedWorktrees.filter(\.isPrunable)
            guard !prunable.isEmpty else { return nil }
            return CleanupCandidate(
                action: .pruneWorktrees, path: pruneTarget(of: group.mainPath), kind: nil, bytes: 0, hardlinkedBytes: 0,
                idleDays: nil, workspacePath: group.mainPath, mainRepositoryPath: group.mainPath,
                reason: "\(prunable.count) worktree entr\(prunable.count == 1 ? "y" : "ies") with missing directory"
            )
        }
    }

    /// Candidate path of a prune: git's bookkeeping folder, unique per repository.
    public static func pruneTarget(of mainPath: String) -> String {
        mainPath + "/.git/worktrees"
    }
}
