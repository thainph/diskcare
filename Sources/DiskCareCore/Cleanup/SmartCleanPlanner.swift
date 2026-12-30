import Foundation

/// What Smart Clean may pick, from the user's settings.
public struct SmartCleanCriteria: Sendable {
    /// Build folders only when their workspace (or project) has been idle this long.
    public var idleDays: Int
    /// Build folders smaller than this are left alone.
    public var minimumBytes: Int64
    /// Also remove clean, merged, unlocked linked worktrees (`git worktree remove`, never `--force`).
    public var removeMergedWorktrees: Bool
    /// Projects the user asked never to suggest (workspace or main repository paths).
    public var ignoredProjects: Set<String>
    /// Folders the user excluded from scanning: nothing inside them is ever picked.
    public var excludedFolders: [String]

    public init(idleDays: Int = 30, minimumBytes: Int64 = 50_000_000, removeMergedWorktrees: Bool = false,
                ignoredProjects: Set<String> = [], excludedFolders: [String] = []) {
        self.idleDays = idleDays
        self.minimumBytes = minimumBytes
        self.removeMergedWorktrees = removeMergedWorktrees
        self.ignoredProjects = ignoredProjects
        self.excludedFolders = excludedFolders
    }
}

/// One Smart Clean: everything safe enough by the existing rules, in one review.
public struct SmartCleanPlan: Sendable {
    /// Safe-tier caches (`CacheReport.allSafeIDs`).
    public var cacheTargets: [CacheCleanTarget] = []
    /// Build cache, unused images, stopped containers and anonymous volumes. Never a named volume.
    public var docker: DockerCleanupPlan?
    /// Idle build folders of clean repositories and worktrees (`CleanupPlanner` rules).
    public var buildFolders: [CleanupCandidate] = []
    /// Clean, merged, unlocked linked worktrees; nil unless `removeMergedWorktrees`.
    public var worktrees: WorktreeRemovalPlan?

    public init(cacheTargets: [CacheCleanTarget] = [], docker: DockerCleanupPlan? = nil,
                buildFolders: [CleanupCandidate] = [], worktrees: WorktreeRemovalPlan? = nil) {
        self.cacheTargets = cacheTargets
        self.docker = docker
        self.buildFolders = buildFolders
        self.worktrees = worktrees
    }

    public var cacheBytes: Int64 { cacheTargets.reduce(0) { $0 + $1.bytes } }
    public var dockerBytes: Int64 { docker?.estimatedBytes ?? 0 }
    public var buildBytes: Int64 { buildFolders.reduce(0) { $0 + $1.bytes } }
    public var worktreeBytes: Int64 { worktrees?.bytes ?? 0 }
    public var bytes: Int64 { cacheBytes + dockerBytes + buildBytes + worktreeBytes }

    /// What the project cleaner runs: worktree removals first, then build folders.
    public var projectCandidates: [CleanupCandidate] { (worktrees?.candidates ?? []) + buildFolders }

    public var isEmpty: Bool { cacheTargets.isEmpty && (docker?.isEmpty ?? true) && projectCandidates.isEmpty }

    /// This plan without anything inside these folders (e.g. folders excluded after the scan).
    public func excluding(folders: [String]) -> SmartCleanPlan {
        guard !folders.isEmpty else { return self }
        var plan = self
        plan.buildFolders = buildFolders.filter { !SmartCleanPlanner.isInside($0.path, folders) }
        if let worktrees {
            let kept = worktrees.entries.filter { !SmartCleanPlanner.isInside($0.path, folders) }
            plan.worktrees = kept.isEmpty ? nil : WorktreeRemovalPlan(entries: kept)
        }
        return plan
    }
}

/// Builds one Smart Clean plan from the latest reports. Pure: nothing is read from disk, so the app, the CLI
/// and tests get the same answer. Every item still goes through the review (or the auto-clean rules) and
/// the cleaners' own re-checks right before deleting.
public enum SmartCleanPlanner {
    public static func plan(
        report: ScanReport?, caches: CacheReport?, docker: DockerReport?, criteria: SmartCleanCriteria, now: Date = Date()
    ) -> SmartCleanPlan {
        var plan = projectPlan(report, criteria: criteria, now: now)
        plan.cacheTargets = safeCacheTargets(caches)
        plan.docker = dockerPlan(docker)
        return plan
    }

    /// The build folders and worktrees part (the slow one: walks every artifact).
    public static func projectPlan(_ report: ScanReport?, criteria: SmartCleanCriteria, now: Date = Date()) -> SmartCleanPlan {
        guard let report else { return SmartCleanPlan() }
        let groups = report.repositories ?? []
        func ignored(_ path: String?, main: String?) -> Bool {
            [path, main].contains { $0.map(criteria.ignoredProjects.contains) ?? false }
        }

        var worktreePlan: WorktreeRemovalPlan?
        if criteria.removeMergedWorktrees {
            // Stale (finished and past the short grace, or idle) and removable by git without --force:
            // clean, unlocked, on a branch or merged, reachable and not in an excluded folder.
            let picked = groups.flatMap { group in
                group.linkedWorktrees.filter { worktree in
                    worktree.isRemovable && worktree.staleness(idleDays: criteria.idleDays, now: now).isStale
                        && !ignored(worktree.path, main: group.mainPath) && !isInside(worktree.path, criteria.excludedFolders)
                }
            }
            if !picked.isEmpty {
                let plan = WorktreeRemovalPlan(worktrees: picked, repositories: groups,
                                               manual: WorktreeCleanup.manualActions(report, now: now), prunes: [])
                // Only actual removals: anything else would be a build cleanup the rules below decide.
                let removals = plan.entries.filter { $0.outcome == .remove }
                if !removals.isEmpty { worktreePlan = WorktreeRemovalPlan(entries: removals) }
            }
        }
        let removedPrefixes = (worktreePlan?.entries ?? []).map { $0.path + "/" }

        // The planner's own rules: idle days, minimum size, uncommitted changes or unknown git state skip the
        // workspace, ignored projects are left out. Never whole worktrees here.
        let criteriaForBuilds = CleanupCriteria(
            minimumIdleDays: criteria.idleDays, minimumBytes: criteria.minimumBytes,
            removeMergedWorktrees: false, excludedWorkspaces: criteria.ignoredProjects
        )
        let unavailable = groups.flatMap(\.worktrees).filter { $0.unavailableReason != nil }.map(\.path)
        let builds = CleanupPlanner.plan(report, criteria: criteriaForBuilds, now: now).filter { candidate in
            guard candidate.action == .deleteArtifact else { return false }
            if removedPrefixes.contains(where: candidate.path.hasPrefix) { return false }
            if ignored(candidate.workspacePath, main: candidate.mainRepositoryPath) { return false }
            return !isInside(candidate.path, criteria.excludedFolders) && !isInside(candidate.path, unavailable)
        }
        return SmartCleanPlan(buildFolders: builds, worktrees: worktreePlan)
    }

    /// Caches re-created automatically.
    public static func safeCacheTargets(_ caches: CacheReport?) -> [CacheCleanTarget] {
        guard let caches else { return [] }
        return (try? CacheCleaner.targets(ids: caches.allSafeIDs.sorted(), in: caches)) ?? []
    }

    /// What Smart Clean takes from Docker. Named volumes may hold user data and are deleted for good:
    /// they are never part of it (only picked by hand on the Docker page).
    public static let dockerSelection = DockerCleanupSelection(images: true, buildCache: true, containers: true, anonymousVolumes: true)

    public static func dockerPlan(_ docker: DockerReport?) -> DockerCleanupPlan? {
        guard let docker, docker.available else { return nil }
        let plan = DockerCleanupPlanner.plan(docker, selection: dockerSelection)
        let items = plan.items.filter { $0.action != .removeVolume || $0.isAnonymousVolume }
        return items.isEmpty ? nil : DockerCleanupPlan(items: items, skipped: [:])
    }

    /// The auto-clean subset: Safe caches and the Docker build cache only.
    public static func safeTier(caches: CacheReport?, docker: DockerReport?) -> SmartCleanPlan {
        var plan = SmartCleanPlan(cacheTargets: safeCacheTargets(caches))
        if let docker, docker.available {
            let buildCache = DockerCleanupPlanner.plan(docker, selection: DockerCleanupSelection(buildCache: true))
            if !buildCache.isEmpty { plan.docker = buildCache }
        }
        return plan
    }

    static func isInside(_ path: String, _ folders: [String]) -> Bool {
        folders.contains { folder in
            let base = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
            return !base.isEmpty && (path == base || path.hasPrefix(base + "/"))
        }
    }
}
