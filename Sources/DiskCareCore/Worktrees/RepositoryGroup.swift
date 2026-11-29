import Foundation

/// Why a linked worktree looks finished. Several can apply at once.
public enum WorktreeStaleReason: Sendable, Codable, Hashable {
    /// HEAD is already contained in a base branch.
    case merged(into: String)
    /// A base branch holds the same changes as other commits (squash or rebase merge).
    case squashMerged(into: String)
    /// The upstream branch was deleted on the remote.
    case upstreamGone(String)
    /// No commit, checkout or (when dirty) file change for this many days.
    case idle(days: Int)
    /// The worktree directory is gone; only git's bookkeeping is left.
    case prunable

    /// English reason text (the CLI); the app words it in the interface language.
    public var text: String {
        switch self {
        case .merged(let base): "merged into \(base)"
        case .squashMerged(let base): "squash-merged into \(base)"
        case .upstreamGone(let upstream): "upstream \(upstream) gone"
        case .idle(let days): "idle \(days)d"
        case .prunable: "directory missing (prunable)"
        }
    }
}

/// Stale verdict of one worktree at an idle-days setting.
public struct WorktreeStaleness: Sendable, Codable, Equatable {
    public let reasons: [WorktreeStaleReason]
    public let isStale: Bool

    public var text: String { reasons.map(\.text).joined(separator: ", ") }
}

/// A checkout of a repository: the main one or a linked worktree.
public struct WorktreeInfo: Sendable, Codable, Identifiable, Equatable {
    public var id: String { path }
    public let path: String
    public let isMain: Bool
    public let branch: String?
    public let head: String?
    public let isDetached: Bool
    /// Lock reason ("" without one), nil when not locked.
    public let locked: String?
    public let isPrunable: Bool
    /// Measured by an extra scan because it lies outside the scan folders.
    public let isOutsideScanRoots: Bool
    public let totalBytes: Int64
    /// Build folders and dependencies (regenerable artifacts) inside it.
    public let artifactBytes: Int64
    public let artifactCount: Int
    public let lastActivityAt: Date?
    /// `git status` lines, nil when unknown (prunable, or git inspection skipped).
    public let uncommittedChanges: Int?
    public let branchState: WorktreeBranchState
    /// Why DiskCare leaves this checkout alone (not measured, never cleaned): in a folder the user excluded,
    /// or gone from a volume that may just be unmounted. Nil for normal checkouts.
    public let unavailableReason: String?
    /// Ignored files `git worktree remove` would delete and no tool rebuilds (`.env.local`, a dev database),
    /// read for finished, clean worktrees only; nil when not read. Any of them blocks whole-worktree removal.
    public let ignoredUserFiles: [String]?

    public init(
        path: String, isMain: Bool, branch: String?, head: String?, isDetached: Bool, locked: String?, isPrunable: Bool,
        isOutsideScanRoots: Bool, totalBytes: Int64, artifactBytes: Int64, artifactCount: Int, lastActivityAt: Date?,
        uncommittedChanges: Int?, branchState: WorktreeBranchState, unavailableReason: String? = nil, ignoredUserFiles: [String]? = nil
    ) {
        self.path = path
        self.isMain = isMain
        self.branch = branch
        self.head = head
        self.isDetached = isDetached
        self.locked = locked
        self.isPrunable = isPrunable
        self.isOutsideScanRoots = isOutsideScanRoots
        self.totalBytes = totalBytes
        self.artifactBytes = artifactBytes
        self.artifactCount = artifactCount
        self.lastActivityAt = lastActivityAt
        self.uncommittedChanges = uncommittedChanges
        self.branchState = branchState
        self.unavailableReason = unavailableReason
        self.ignoredUserFiles = ignoredUserFiles
    }

    public var isDirty: Bool { (uncommittedChanges ?? 0) > 0 }
    public var isLocked: Bool { locked != nil }

    public func idleDays(now: Date = Date()) -> Int? {
        lastActivityAt.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) }
    }

    /// Merged, squash-merged or upstream-gone branches count once idle this long, so a worktree just
    /// branched off `main` (trivially "merged") is not called stale.
    public static let mergedGraceDays = 2

    /// Stale when prunable, idle for `idleDays`, or finished (merged, squash-merged, upstream gone) and
    /// idle for `mergedGraceDays`. The main checkout is never stale.
    public func staleness(idleDays: Int, now: Date = Date()) -> WorktreeStaleness {
        if unavailableReason != nil { return WorktreeStaleness(reasons: [], isStale: false) }
        if isPrunable { return WorktreeStaleness(reasons: [.prunable], isStale: !isMain) }
        var reasons: [WorktreeStaleReason] = []
        if let base = branchState.mergedInto { reasons.append(.merged(into: base)) }
        if let base = branchState.squashMergedInto { reasons.append(.squashMerged(into: base)) }
        if let upstream = branchState.upstreamGone { reasons.append(.upstreamGone(upstream)) }
        let finished = !reasons.isEmpty
        let idle = self.idleDays(now: now)
        if let idle, idle >= min(idleDays, Self.mergedGraceDays) { reasons.append(.idle(days: idle)) }
        guard !isMain, let idle else { return WorktreeStaleness(reasons: reasons, isStale: false) }
        return WorktreeStaleness(reasons: reasons, isStale: idle >= idleDays || (finished && idle >= Self.mergedGraceDays))
    }

    /// The branch is finished: merged, squash-merged or its upstream was deleted.
    public var isFinished: Bool {
        branchState.mergedInto != nil || branchState.squashMergedInto != nil || branchState.upstreamGone != nil
    }

    /// Why `git worktree remove` (never `--force`) of this checkout would lose something or fail; nil when a
    /// removal picked by hand is safe. The branch and its commits are kept either way, so an unmerged branch
    /// is allowed by hand; automatic suggestions also need `isFinished` (`isRemovable`).
    public var manualRemovalBlocker: WorktreeRemovalBlocker? {
        if isMain { return .mainCheckout }
        if let reason = unavailableReason { return .unavailable(reason) }
        if isPrunable { return .missing }
        if isLocked { return .locked }
        guard let changes = uncommittedChanges else { return .unknownState }
        if changes > 0 { return .uncommittedChanges(changes) }
        guard let ignored = ignoredUserFiles else { return .unknownState }
        if !ignored.isEmpty { return .ignoredUserFiles(ignored) }
        // A detached HEAD's commits would only be reachable from the removed worktree.
        if isDetached, branchState.mergedInto == nil, branchState.squashMergedInto == nil { return .detachedUnmerged }
        return nil
    }

    /// Offered automatically: safe to remove (`manualRemovalBlocker` is nil) and the branch is finished
    /// (merged, squash-merged, upstream gone). Idle-only worktrees get build cleanup suggested instead.
    public var isRemovable: Bool { manualRemovalBlocker == nil && isFinished }

    /// Finished and clean, but holding ignored files nobody can rebuild: shown with them, not offered for removal.
    public var isBlockedByIgnoredFiles: Bool {
        if case .ignoredUserFiles = manualRemovalBlocker { return true }
        return false
    }
}

/// Why a worktree cannot be removed (`WorktreeInfo.manualRemovalBlocker`).
public enum WorktreeRemovalBlocker: Sendable, Equatable {
    case mainCheckout
    case unavailable(String)
    case missing
    case locked
    /// `git status` could not be read (or ignored files were not listed).
    case unknownState
    case uncommittedChanges(Int)
    /// Ignored files git would delete with the worktree and no tool rebuilds.
    case ignoredUserFiles([String])
    case detachedUnmerged

    public var text: String {
        switch self {
        case .mainCheckout: "main checkout"
        case .unavailable(let reason): reason
        case .missing: "folder missing (prune instead)"
        case .locked: "locked"
        case .unknownState: "git state unknown"
        case .uncommittedChanges(let count): "\(count) uncommitted changes"
        case .ignoredUserFiles(let files): "ignored files: " + files.prefix(3).joined(separator: ", ") + (files.count > 3 ? "…" : "")
        case .detachedUnmerged: "detached HEAD with unmerged commits"
        }
    }
}

/// A repository and all its checkouts: the unit that grows when agents add worktrees.
public struct RepositoryGroup: Sendable, Codable, Identifiable, Equatable {
    public var id: String { mainPath }
    /// Main checkout (or bare repository) path.
    public let mainPath: String
    /// Main checkout first, then linked worktrees by path.
    public let worktrees: [WorktreeInfo]

    public init(mainPath: String, worktrees: [WorktreeInfo]) {
        self.mainPath = mainPath
        self.worktrees = worktrees
    }

    public var name: String { (mainPath as NSString).lastPathComponent }
    public var linkedWorktrees: [WorktreeInfo] { worktrees.filter { !$0.isMain } }
    public var linkedCount: Int { worktrees.count(where: { !$0.isMain }) }
    public var totalBytes: Int64 { worktrees.reduce(0) { $0 + $1.totalBytes } }
    public var artifactBytes: Int64 { worktrees.reduce(0) { $0 + $1.artifactBytes } }
    /// Build folders inside linked worktrees: what the extra checkouts duplicate.
    public var linkedArtifactBytes: Int64 { linkedWorktrees.reduce(0) { $0 + $1.artifactBytes } }
    public var lastActivityAt: Date? { worktrees.compactMap(\.lastActivityAt).max() }

    public func staleWorktrees(idleDays: Int, now: Date = Date()) -> [WorktreeInfo] {
        linkedWorktrees.filter { $0.staleness(idleDays: idleDays, now: now).isStale }
    }

    /// Build folders of stale worktrees: removable whatever their git state (regenerable).
    public func staleArtifactBytes(idleDays: Int, now: Date = Date()) -> Int64 {
        staleWorktrees(idleDays: idleDays, now: now).reduce(0) { $0 + $1.artifactBytes }
    }

    /// The checkout (main or linked) whose path contains `path`, deepest first.
    public func worktree(containing path: String) -> WorktreeInfo? {
        worktrees.filter { path == $0.path || path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
    }
}
