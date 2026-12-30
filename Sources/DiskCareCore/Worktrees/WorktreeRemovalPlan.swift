import Foundation

/// "Remove worktrees + builds" for a selection, in one plan: each picked worktree gets exactly one outcome.
/// - removable now: `git worktree remove` (never `--force`; its build folders go with it);
/// - folder gone: `git worktree prune` of its repository (once per repository, frees nothing);
/// - anything else (uncommitted or untracked changes, locked, main checkout, unreachable, a build folder
///   outside any worktree): only its build folders are cleaned, and the reason is kept for the review.
/// Nothing is ever force-removed; `Cleaner` re-validates every candidate right before acting.
public struct WorktreeRemovalPlan: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case remove
        case forget
        case buildsOnly(BuildsOnlyReason)
    }

    /// Why a picked item keeps its folder and only loses its build folders.
    public enum BuildsOnlyReason: Sendable, Equatable {
        case uncommittedChanges(Int)
        case locked
        case mainCheckout
        /// A build folder of a repository without worktrees, or outside any repository.
        case notAWorktree
        case unreachable
        case unknownState
        case detachedUnmerged
    }

    public struct Entry: Sendable, Equatable, Identifiable {
        public var id: String { path }
        public let path: String
        public let outcome: Outcome
        /// What the cleaner runs for it (empty: nothing to do, e.g. no build folders).
        public let candidates: [CleanupCandidate]
        /// Space it frees (0 for a prune).
        public var bytes: Int64 { candidates.reduce(0) { $0 + $1.bytes } }
    }

    public let entries: [Entry]

    /// - Parameters:
    ///   - worktrees: picked checkouts (linked worktrees, or a main checkout).
    ///   - manual: `WorktreeCleanup.manualActions`: each linked worktree's build folders and allowed removal.
    ///   - mainBuilds: a main checkout's own build folders, by path.
    ///   - prunes: `WorktreeCleanup.pruneCandidates`, one per repository with missing worktrees.
    ///   - buildFolders: picked build folders outside any worktree (repositories without worktrees, loose ones).
    public init(worktrees: [WorktreeInfo], repositories: [RepositoryGroup], manual: [String: WorktreeCleanup.ManualActions],
                mainBuilds: [String: [CleanupCandidate]] = [:], prunes: [CleanupCandidate], buildFolders: [CleanupCandidate] = []) {
        var entries: [Entry] = []
        var prunedRepositories: Set<String> = []
        for worktree in worktrees {
            let actions = manual[worktree.path]
            if worktree.isMain {
                entries.append(Entry(path: worktree.path, outcome: .buildsOnly(.mainCheckout),
                                     candidates: mainBuilds[worktree.path] ?? actions?.artifacts ?? []))
            } else if worktree.isPrunable {
                let repository = repositories.first { group in group.worktrees.contains { $0.path == worktree.path } }?.mainPath
                let prune = prunes.first { $0.mainRepositoryPath != nil && $0.mainRepositoryPath == repository }
                if let prune, let repository {
                    // One prune per repository forgets all its missing worktrees.
                    let first = prunedRepositories.insert(repository).inserted
                    entries.append(Entry(path: worktree.path, outcome: .forget, candidates: first ? [prune] : []))
                } else {
                    entries.append(Entry(path: worktree.path, outcome: .buildsOnly(.unreachable), candidates: []))
                }
            } else if let removal = actions?.removal {
                entries.append(Entry(path: worktree.path, outcome: .remove, candidates: [removal]))
            } else {
                let reason: BuildsOnlyReason = switch worktree.manualRemovalBlocker {
                case .uncommittedChanges(let count): .uncommittedChanges(count)
                case .locked: .locked
                case .mainCheckout: .mainCheckout
                case .unknownState: .unknownState
                case .detachedUnmerged: .detachedUnmerged
                case .unavailable, .missing, nil: .unreachable
                }
                entries.append(Entry(path: worktree.path, outcome: .buildsOnly(reason), candidates: actions?.artifacts ?? []))
            }
        }
        var seen = Set(entries.flatMap { $0.candidates.map(\.path) })
        for build in buildFolders where seen.insert(build.path).inserted {
            entries.append(Entry(path: build.path, outcome: .buildsOnly(.notAWorktree), candidates: [build]))
        }
        self.entries = entries
    }

    /// A plan of entries already decided (a subset of another plan).
    public init(entries: [Entry]) {
        self.entries = entries
    }

    /// What the cleaner runs, without duplicates.
    public var candidates: [CleanupCandidate] {
        var seen: Set<String> = []
        return entries.flatMap(\.candidates).filter { seen.insert($0.path).inserted }
    }

    public var removals: [Entry] { entries.filter { $0.outcome == .remove } }
    public var forgotten: [Entry] { entries.filter { $0.outcome == .forget } }
    public var buildsOnly: [Entry] { entries.filter { if case .buildsOnly = $0.outcome { true } else { false } } }
    public var bytes: Int64 { candidates.reduce(0) { $0 + $1.bytes } }
    public var isEmpty: Bool { candidates.isEmpty }
}
