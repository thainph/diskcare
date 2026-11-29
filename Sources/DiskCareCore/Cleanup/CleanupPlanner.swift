import Foundation

public struct CleanupCriteria: Sendable {
    /// nil = every regenerable kind.
    public var kinds: Set<ArtifactKind>?
    public var minimumIdleDays: Int
    public var minimumBytes: Int64
    /// Also clean workspaces with uncommitted changes (still subject to idle days).
    public var includeDirty: Bool
    /// Only clean workspaces whose HEAD is already merged into a base branch.
    public var mergedOnly: Bool
    /// Remove whole linked worktrees that are clean, merged and idle (`git worktree remove`).
    public var removeMergedWorktrees: Bool
    /// Workspaces the user chose to never have suggested.
    public var excludedWorkspaces: Set<String>

    public init(
        kinds: Set<ArtifactKind>? = nil, minimumIdleDays: Int = 30, minimumBytes: Int64 = 1_000_000,
        includeDirty: Bool = false, mergedOnly: Bool = false, removeMergedWorktrees: Bool = false,
        excludedWorkspaces: Set<String> = []
    ) {
        self.kinds = kinds
        self.minimumIdleDays = minimumIdleDays
        self.minimumBytes = minimumBytes
        self.includeDirty = includeDirty
        self.mergedOnly = mergedOnly
        self.removeMergedWorktrees = removeMergedWorktrees
        self.excludedWorkspaces = excludedWorkspaces
    }
}

public enum CleanupAction: String, Sendable, Codable {
    /// Delete a regenerable artifact directory.
    case deleteArtifact
    /// `git worktree remove` a clean, merged linked worktree (its branch is kept).
    case removeWorktree
    /// `git worktree prune` in `mainRepositoryPath`: drops entries whose worktree directory is gone.
    case pruneWorktrees
}

public struct CleanupCandidate: Sendable, Codable, Identifiable, Equatable {
    public var id: String { path }
    public let action: CleanupAction
    public let path: String
    /// Artifact kind, or nil for worktree removal.
    public let kind: ArtifactKind?
    public let bytes: Int64
    public let hardlinkedBytes: Int64
    public let idleDays: Int?
    public let workspacePath: String?
    public let mainRepositoryPath: String?
    public let reason: String
}

public enum CleanupPlanner {
    public static func plan(_ report: ScanReport, criteria: CleanupCriteria, now: Date = Date()) -> [CleanupCandidate] {
        let workspaces = Dictionary(report.workspaces.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var candidates: [CleanupCandidate] = []
        var removedWorktrees: [String] = []

        if criteria.removeMergedWorktrees {
            for workspace in report.workspaces where workspace.kind == .worktree && !criteria.excludedWorkspaces.contains(workspace.path)
                && report.mayOfferRemoval(of: workspace.path) {
                guard let git = workspace.git, git.uncommittedChanges == 0, let merged = git.mergedInto,
                      workspace.mainRepositoryPath != nil,
                      let idle = workspace.idleDays(now: now), idle >= criteria.minimumIdleDays,
                      workspace.totals.bytes >= criteria.minimumBytes else { continue }
                removedWorktrees.append(workspace.path + "/")
                candidates.append(CleanupCandidate(
                    action: .removeWorktree, path: workspace.path, kind: nil,
                    bytes: workspace.totals.bytes, hardlinkedBytes: workspace.totals.hardlinkedBytes,
                    idleDays: idle, workspacePath: workspace.path, mainRepositoryPath: workspace.mainRepositoryPath,
                    reason: "worktree clean, merged into \(merged), idle \(idle)d"
                ))
            }
        }

        for artifact in report.artifacts {
            guard artifact.kind.isRegenerable,
                  criteria.kinds?.contains(artifact.kind) ?? true,
                  artifact.totals.bytes >= criteria.minimumBytes || artifact.kind == .cleanupLeftover,
                  !(artifact.workspacePath.map(criteria.excludedWorkspaces.contains) ?? false),
                  !removedWorktrees.contains(where: { artifact.path.hasPrefix($0) }) else { continue }

            let workspace = artifact.workspacePath.flatMap { workspaces[$0] }
            // Already chosen for deletion once: finish it regardless of activity.
            if artifact.kind == .cleanupLeftover {
                candidates.append(CleanupCandidate(
                    action: .deleteArtifact, path: artifact.path, kind: artifact.kind,
                    bytes: artifact.totals.bytes, hardlinkedBytes: artifact.totals.hardlinkedBytes,
                    idleDays: nil, workspacePath: artifact.workspacePath,
                    mainRepositoryPath: workspace?.mainRepositoryPath, reason: "left over from an interrupted cleanup"
                ))
                continue
            }
            let lastActivity = workspace?.lastActivityAt ?? artifact.projectLastChangeAt
            let idle = lastActivity.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) }
            guard let idle, idle >= criteria.minimumIdleDays else { continue }

            var reasons = ["idle \(idle)d"]
            if let git = workspace?.git {
                if git.uncommittedChanges > 0 {
                    guard criteria.includeDirty else { continue }
                    reasons.append("dirty")
                }
                if let merged = git.mergedInto {
                    reasons.append("merged into \(merged)")
                } else if criteria.mergedOnly {
                    continue
                }
            } else if criteria.mergedOnly || (workspace != nil && !criteria.includeDirty) {
                // A repository whose git state could not be read (git status timed out) may hold uncommitted
                // work next to its build folders: not suggested, like a dirty one.
                continue
            }

            candidates.append(CleanupCandidate(
                action: .deleteArtifact, path: artifact.path, kind: artifact.kind,
                bytes: artifact.totals.bytes, hardlinkedBytes: artifact.totals.hardlinkedBytes,
                idleDays: idle, workspacePath: artifact.workspacePath,
                mainRepositoryPath: workspace?.mainRepositoryPath, reason: reasons.joined(separator: ", ")
            ))
        }
        return candidates.sorted { $0.bytes > $1.bytes }
    }

    /// Everything that could be cleaned in each workspace, picked by hand: every regenerable
    /// artifact whatever its size or age, plus removing a clean, merged linked worktree.
    /// The plan's suggestions are a subset; the review sheet still confirms each one.
    public static func manualCandidates(_ report: ScanReport, now: Date = Date()) -> [String: [CleanupCandidate]] {
        let workspaces = Dictionary(report.workspaces.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [String: [CleanupCandidate]] = [:]
        for artifact in report.artifacts where artifact.kind.isRegenerable && artifact.totals.bytes > 0 {
            guard let path = artifact.workspacePath, let workspace = workspaces[path] else { continue }
            result[path, default: []].append(CleanupCandidate(
                action: .deleteArtifact, path: artifact.path, kind: artifact.kind,
                bytes: artifact.totals.bytes, hardlinkedBytes: artifact.totals.hardlinkedBytes,
                idleDays: workspace.idleDays(now: now), workspacePath: path,
                mainRepositoryPath: workspace.mainRepositoryPath, reason: "picked by hand"
            ))
        }
        for workspace in report.workspaces where workspace.kind == .worktree && report.mayOfferRemoval(of: workspace.path) {
            guard let git = workspace.git, git.uncommittedChanges == 0, let merged = git.mergedInto,
                  workspace.mainRepositoryPath != nil else { continue }
            result[workspace.path, default: []].append(CleanupCandidate(
                action: .removeWorktree, path: workspace.path, kind: nil,
                bytes: workspace.totals.bytes, hardlinkedBytes: workspace.totals.hardlinkedBytes,
                idleDays: workspace.idleDays(now: now), workspacePath: workspace.path,
                mainRepositoryPath: workspace.mainRepositoryPath, reason: "worktree clean, merged into \(merged), picked by hand"
            ))
        }
        return result.mapValues { $0.sorted { $0.bytes > $1.bytes } }
    }
}

extension CleanupPlanner {
    /// Build folders outside any git repository (a loose `node_modules`, a project without git), picked by
    /// hand like the ones in repositories. Idle days come from the folder that owns each one.
    public static func looseCandidates(_ report: ScanReport, now: Date = Date()) -> [CleanupCandidate] {
        report.artifacts.filter { $0.workspacePath == nil && $0.kind.isRegenerable && $0.totals.bytes > 0 }.map { artifact in
            CleanupCandidate(
                action: .deleteArtifact, path: artifact.path, kind: artifact.kind,
                bytes: artifact.totals.bytes, hardlinkedBytes: artifact.totals.hardlinkedBytes,
                idleDays: artifact.projectLastChangeAt.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) },
                workspacePath: nil, mainRepositoryPath: nil, reason: "outside any repository, picked by hand"
            )
        }
        .sorted { $0.bytes > $1.bytes }
    }
}

extension ScanReport {
    /// Whole-worktree removal is offered only when worktree discovery found nothing against it (ignored files
    /// git would delete, a locked or excluded worktree). Reports without discovery keep the old rule.
    func mayOfferRemoval(of path: String) -> Bool {
        guard let repositories else { return true }
        guard let info = repositories.lazy.flatMap(\.worktrees).first(where: { $0.path == path }) else { return true }
        return info.isRemovable
    }
}
