import Darwin
import Foundation

public enum CleanupMode: String, Sendable, Codable {
    /// Remove immediately (frees space now). Fine for regenerable artifacts.
    case delete
    /// Move to the user's Trash (space is only freed once the Trash is emptied).
    case trash
}

public struct CleanupOutcome: Sendable, Codable {
    public let candidate: CleanupCandidate
    public let succeeded: Bool
    public let error: String?
}

public enum CleanupError: Error, CustomStringConvertible {
    /// Moved aside but not fully deleted; the staging directory is left for the next cleanup.
    case partiallyRemoved(staging: String, underlying: String)
    /// The directory at the path is not the one that was checked (replaced, or now a symlink).
    case changed(String)
    /// The owning tool holds its lock (a build is running).
    case locked(String)
    /// Re-checked right before cleaning, the location no longer looks like the tool's own.
    case refused(String)

    public var description: String {
        switch self {
        case .refused(let reason): reason
        case .changed(let path): "\(path.abbreviatingHome) changed since it was checked"
        case .locked(let lockFile): "in use: \(lockFile.abbreviatingHome) is locked (build running?)"
        case .partiallyRemoved(let staging, let underlying):
            "\(underlying); partially deleted, leftover at \(staging.abbreviatingHome)"
        }
    }
}

/// Executes a cleanup plan. Every candidate is re-validated right before it is touched.
public enum Cleaner {
    public static func execute(
        _ candidates: [CleanupCandidate],
        roots: [String],
        mode: CleanupMode,
        log: DeletionLog = .standard,
        control: CleanupControl? = nil,
        progress: (@Sendable (CleanupOutcome) -> Void)? = nil
    ) -> [CleanupOutcome] {
        let artifacts = candidates.filter { $0.action == .deleteArtifact }
        let worktrees = candidates.filter { $0.action == .removeWorktree }
        let prunes = candidates.filter { $0.action == .pruneWorktrees }
        let results = LockedArray<CleanupOutcome?>(repeating: nil, count: candidates.count)
        let guardrail = DeletionGuard(roots: roots)
        // A worktree measured by its own extra scan is itself a root: check its removal against its parent.
        let worktreeRoots = roots.map { root in worktrees.contains { $0.path == root } ? (root as NSString).deletingLastPathComponent : root }
        let worktreeGuard = DeletionGuard(roots: worktreeRoots)

        // Logged before as well, so a crash mid-delete still leaves a trace.
        @Sendable func start(_ candidate: CleanupCandidate, mode: String) -> CleanupCandidate {
            log.append(DeletionRecord(
                path: candidate.path, bytes: candidate.bytes, mode: mode,
                source: candidate.action == .deleteArtifact ? "artifact" : "worktree", result: "started", phase: "intent"
            ))
            return candidate
        }

        @Sendable func finish(_ outcome: CleanupOutcome, mode: String) -> CleanupOutcome {
            let candidate = outcome.candidate
            log.append(DeletionRecord(
                path: candidate.path, bytes: candidate.bytes, mode: mode,
                source: candidate.action == .deleteArtifact ? "artifact" : "worktree", result: outcome.error ?? "ok", phase: "result"
            ))
            progress?(outcome)
            return outcome
        }

        // Artifacts are independent directories: delete in parallel.
        // A cancelled run skips what has not started yet (no outcome); started items always finish.
        DispatchQueue.concurrentPerform(iterations: artifacts.count) { index in
            guard control?.begin(artifacts[index].path) ?? true else { return }
            let candidate = start(artifacts[index], mode: mode.rawValue)
            results[index] = finish(deleteArtifact(candidate, guardrail: guardrail, mode: mode), mode: mode.rawValue)
        }
        // Worktrees of one repository share git locks: remove sequentially.
        for (offset, candidate) in worktrees.enumerated() {
            guard control?.begin(candidate.path) ?? true else { break }
            _ = start(candidate, mode: "git worktree remove")
            results[artifacts.count + offset] = finish(removeWorktree(candidate, guardrail: worktreeGuard), mode: "git worktree remove")
        }
        for (offset, candidate) in prunes.enumerated() {
            guard control?.begin(candidate.path) ?? true else { break }
            _ = start(candidate, mode: "git worktree prune")
            results[artifacts.count + worktrees.count + offset] = finish(pruneWorktrees(candidate), mode: "git worktree prune")
        }
        let outcomes = results.values.compactMap { $0 }
        let removed = outcomes.filter(\.succeeded), bytes = removed.reduce(0) { $0 + $1.candidate.bytes }
        DiskCareLog.cleanup.notice(
            "Cleanup (\(mode.rawValue, privacy: .public)): \(removed.count) of \(candidates.count) removed (\(bytes) bytes), \(outcomes.count - removed.count) failed, \(candidates.count - outcomes.count) skipped"
        )
        return outcomes
    }

    /// Checks that a path is still a real directory strictly inside one of the scan roots
    /// (and not a protected location); see `DeletionGuard`.
    static func validate(_ path: String, roots: [String]) -> String? {
        DeletionGuard(roots: roots).checkRemoval(path)
    }

    private static func deleteArtifact(_ candidate: CleanupCandidate, guardrail: DeletionGuard, mode: CleanupMode) -> CleanupOutcome {
        let verdict = guardrail.approveRemoval(candidate.path)
        if let problem = verdict.problem {
            return CleanupOutcome(candidate: candidate, succeeded: false, error: problem)
        }
        do {
            switch mode {
            case .trash:
                try trash(candidate.path, expected: verdict.identity)
            case .delete where candidate.kind == .cleanupLeftover:
                try verify(candidate.path, expected: verdict.identity)
                try removeStaged(candidate.path, original: candidate.path)
            case .delete:
                try removeTree(candidate.path, expected: verdict.identity)
            }
            return CleanupOutcome(candidate: candidate, succeeded: true, error: nil)
        } catch {
            return CleanupOutcome(candidate: candidate, succeeded: false, error: "\(error)")
        }
    }

    /// Prefix of the directory a tree is renamed to while it is being deleted. One left behind
    /// (crash, permission error) is listed by the next scan as a leftover to finish.
    public static let stagingPrefix = ".diskcare-deleting-"

    /// `.diskcare-deleting-<UUID>` exactly, so a user directory that merely starts alike is never taken for one.
    public static func isStagingName(_ name: String) -> Bool {
        name.hasPrefix(stagingPrefix) && UUID(uuidString: String(name.dropFirst(stagingPrefix.count))) != nil
    }

    /// Renames the directory out of the way first (atomic for the project), then removes it
    /// with removefile(3), which is much faster than FileManager for large trees. `expected` is the
    /// identity a guard approved: the directory actually renamed must still be that one.
    static func removeTree(_ path: String, expected: DeletionGuard.FileID? = nil) throws {
        let staging = try moveAside(path, expected: expected)
        try removeStaged(staging, original: path)
    }

    /// Renames a real directory to a staging name next to it and checks it is the expected one.
    static func moveAside(_ path: String, expected: DeletionGuard.FileID?) throws -> String {
        let before = try verify(path, expected: expected)
        let staging = (path as NSString).deletingLastPathComponent + "/" + stagingPrefix + UUID().uuidString
        guard rename(path, staging) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var after = stat()
        guard lstat(staging, &after) == 0, DeletionGuard.FileID(after) == before else {
            _ = rename(staging, path)
            throw CleanupError.changed(path)
        }
        return staging
    }

    /// The path must be a real directory (not a symlink) with the expected identity.
    @discardableResult
    static func verify(_ path: String, expected: DeletionGuard.FileID?) throws -> DeletionGuard.FileID {
        var info = stat()
        guard DeletionGuard.pathProblem(path) == nil, lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw CleanupError.changed(path)
        }
        let identity = DeletionGuard.FileID(info)
        if let expected, identity != expected { throw CleanupError.changed(path) }
        return identity
    }

    static func trash(_ path: String, expected: DeletionGuard.FileID?) throws {
        try verify(path, expected: expected)
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
    }

    /// Like `removeTree`, but first takes the tool's lock without waiting (a running build holds it)
    /// and keeps it until the directory has been renamed away; the slow delete happens after.
    static func removeTree(_ path: String, mode: CleanupMode, expected: DeletionGuard.FileID?, holdingLock lockFile: String) throws {
        let staging = try withLock(lockFile) { () -> String? in
            if mode == .trash {
                try trash(path, expected: expected)
                return nil
            }
            return try moveAside(path, expected: expected)
        }
        if let staging { try removeStaged(staging, original: path) }
    }

    /// Runs `body` holding the tool's lock (flock), taken without waiting: a running build holds it. Targets
    /// of one cleanup run in parallel and several may share a lock file (a profile's `incremental/` and its
    /// stale artifacts), so inside this process they take turns instead of refusing each other. A missing lock
    /// file means nothing builds there, unless `mustExist`: then it is refused.
    static func withLock<T>(_ lockFile: String, mustExist: Bool = false, _ body: () throws -> T) throws -> T {
        let turn = lockTurns.lock(for: lockFile)
        turn.lock()
        defer { turn.unlock() }
        let descriptor = open(lockFile, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor >= 0 {
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                throw CleanupError.locked(lockFile)
            }
        } else if errno == ENOENT, mustExist {
            throw CleanupError.refused("no lock file at \(lockFile.abbreviatingHome): cannot make sure no build runs")
        } else if errno != ENOENT {
            // A lock that exists but cannot be opened (symlink, permissions) is not proof that no build runs.
            throw CleanupError.locked(lockFile)
        }
        defer { if descriptor >= 0 { close(descriptor) } }
        return try body()
    }

    private static let lockTurns = LockTurns()

    /// One in-process lock per lock file path.
    private final class LockTurns: @unchecked Sendable {
        private var locks: [String: NSLock] = [:]
        private let guardLock = NSLock()

        func lock(for path: String) -> NSLock {
            guardLock.withLock {
                if let lock = locks[path] { return lock }
                let lock = NSLock()
                locks[path] = lock
                return lock
            }
        }
    }

    /// Removes a directory that is already out of the way (renamed, or a leftover staging dir).
    static func removeStaged(_ target: String, original: String) throws {
        do {
            if let removefile = systemRemovefile {
                guard removefile(target, nil, removefileRecursive) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else {
                try FileManager.default.removeItem(atPath: target)
            }
        } catch {
            guard target != original else { throw error }
            throw CleanupError.partiallyRemoved(staging: target, underlying: "\(error)")
        }
    }

    // removefile.h is not exported to Swift by the SDK module map, so bind the libSystem symbol directly.
    private typealias RemovefileFunction = @convention(c) (UnsafePointer<CChar>, OpaquePointer?, UInt32) -> Int32
    private static let removefileRecursive: UInt32 = 1 << 0  // REMOVEFILE_RECURSIVE
    private static let systemRemovefile: RemovefileFunction? = {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        return dlsym(defaultHandle, "removefile").map { unsafeBitCast($0, to: RemovefileFunction.self) }
    }()

    /// `git worktree remove`, never `--force`, after checking again what a removal picked by hand needs
    /// (`WorktreeInfo.manualRemovalBlocker`): a linked worktree, not locked, clean, on a branch or merged.
    /// Ignored files go with the folder (listed in the review). An unmerged branch is fine: the branch and its
    /// commits stay.
    private static func removeWorktree(_ candidate: CleanupCandidate, guardrail: DeletionGuard) -> CleanupOutcome {
        func fail(_ error: String) -> CleanupOutcome { CleanupOutcome(candidate: candidate, succeeded: false, error: error) }
        if let problem = guardrail.approveRemoval(candidate.path).problem { return fail(problem) }
        guard let repository = candidate.mainRepositoryPath else { return fail("main repository unknown") }
        if let problem = WorktreeGit.removalProblem(candidate.path, repository: repository) { return fail(problem) }
        if let error = WorktreeGit.remove(candidate.path, repository: repository) { return fail(error) }
        return CleanupOutcome(candidate: candidate, succeeded: true, error: nil)
    }

    /// Forgets the repository's worktree entries whose directory is gone, one by one, after checking each
    /// again (never entries on a volume that may just be unmounted). Not `git worktree prune`: that would
    /// also drop worktrees on an unplugged drive.
    private static func pruneWorktrees(_ candidate: CleanupCandidate) -> CleanupOutcome {
        guard let repository = candidate.mainRepositoryPath else {
            return CleanupOutcome(candidate: candidate, succeeded: false, error: "main repository unknown")
        }
        let entries = WorktreeGit.prunableEntries(repository: repository)
        guard !entries.isEmpty else {
            return CleanupOutcome(candidate: candidate, succeeded: false, error: "nothing to prune any more")
        }
        let errors = entries.compactMap { WorktreeGit.prune($0, repository: repository) }
        return CleanupOutcome(candidate: candidate, succeeded: errors.isEmpty, error: errors.first)
    }

    /// Free space on the volume containing `path`, as `df` reports it. Use this to measure what a
    /// cleanup freed: the important-usage value also counts purgeable space and moves on its own.
    public static func availableCapacity(at path: String) -> Int64? {
        VolumeSpace.available(at: path)
    }

    /// Free space for important usage (includes purgeable space) on the volume containing `path`.
    public static func importantAvailableCapacity(at path: String) -> Int64? {
        VolumeSpace.importantAvailable(at: path)
    }
}
