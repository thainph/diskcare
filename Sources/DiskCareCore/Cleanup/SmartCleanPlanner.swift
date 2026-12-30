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

/// The app's own exclusions, read by the CLI so `diskcare clean --smart` leaves out what the app does.
/// The app writes these keys in its defaults domain (`AppSettings`).
public struct AppExclusions: Sendable, Equatable {
    /// The app's bundle identifier, also its defaults domain.
    public static let domain = "dev.diskcare.app"
    public static let excludedFoldersKey = "excludedFolders"
    public static let ignoredProjectsKey = "ignoredProjects"

    public var excludedFolders: [String]
    public var ignoredProjects: Set<String>

    public init(excludedFolders: [String] = [], ignoredProjects: Set<String> = []) {
        self.excludedFolders = excludedFolders
        self.ignoredProjects = ignoredProjects
    }

    /// What the app stored, empty when it never ran (or `defaults` is nil).
    public static func read(_ defaults: UserDefaults? = UserDefaults(suiteName: domain)) -> AppExclusions {
        guard let defaults else { return AppExclusions() }
        return AppExclusions(excludedFolders: defaults.stringArray(forKey: excludedFoldersKey) ?? [],
                             ignoredProjects: Set(defaults.stringArray(forKey: ignoredProjectsKey) ?? []))
    }
}

/// One Smart Clean: everything safe enough by the existing rules, in one review.
public struct SmartCleanPlan: Sendable {
    /// Safe-tier caches (`CacheReport.allSafeIDs`).
    public var cacheTargets: [CacheCleanTarget] = []
    /// Docker build cache and unused images only: never containers or volumes of any kind.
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
            // Removing a worktree deletes everything in it: also kept when an excluded folder lies within.
            let kept = worktrees.entries.filter { !SmartCleanPlanner.isInside($0.path, folders) && !SmartCleanPlanner.contains($0.path, folders) }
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
                        // Removal deletes the whole folder: nothing the user excluded or ignored may lie within.
                        && !contains(worktree.path, criteria.excludedFolders + criteria.ignoredProjects)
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

    /// What Smart Clean takes from Docker: the build cache and unused images, both pulled or rebuilt when
    /// needed. Never containers or volumes: an anonymous volume can hold a database's only copy (a postgres
    /// started without a named volume, then `compose down`), and a stopped container may be restarted. Those
    /// are picked by hand on the Docker page.
    public static let dockerSelection = DockerCleanupSelection(images: true, buildCache: true)
    static let dockerActions: Set<DockerCleanupAction> = [.pruneBuildCache, .removeImage]

    /// Nil without a Docker socket: nothing could run it, so it is neither listed nor counted.
    public static func dockerPlan(_ docker: DockerReport?) -> DockerCleanupPlan? {
        guard let docker, docker.available, docker.socketPath != nil else { return nil }
        let plan = DockerCleanupPlanner.plan(docker, selection: dockerSelection)
        // Also a guard should the planner ever add more to an images or build-cache selection.
        let items = plan.items.filter { dockerActions.contains($0.action) }
        return items.isEmpty ? nil : DockerCleanupPlan(items: items, skipped: [:])
    }

    /// The auto-clean subset: Safe caches and the Docker build cache only (the build cache only with a Docker
    /// socket to prune it through, so the planned size is what can actually be cleaned).
    public static func safeTier(caches: CacheReport?, docker: DockerReport?) -> SmartCleanPlan {
        var plan = SmartCleanPlan(cacheTargets: safeCacheTargets(caches))
        if let docker, docker.available, docker.socketPath != nil {
            let buildCache = DockerCleanupPlanner.plan(docker, selection: DockerCleanupSelection(buildCache: true))
            if !buildCache.isEmpty { plan.docker = buildCache }
        }
        return plan
    }

    /// Some folder lies strictly inside `path` (a project nested in a worktree, an excluded subfolder).
    static func contains(_ path: String, _ folders: some Sequence<String>) -> Bool {
        let base = path.hasSuffix("/") ? String(path.dropLast()) : path
        return !base.isEmpty && folders.contains { $0.hasPrefix(base + "/") }
    }

    static func isInside(_ path: String, _ folders: [String]) -> Bool {
        folders.contains { folder in
            let base = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
            return !base.isEmpty && (path == base || path.hasPrefix(base + "/"))
        }
    }
}
