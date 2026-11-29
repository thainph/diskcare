import Foundation

/// Groups of a repository's linked worktrees for picking many at once: quick filters ("merged",
/// "remote branch deleted", "untouched for N days", "folder missing", "removable now") and the sections
/// the list is split into. Only worktrees that may be picked are in the filters; never the main checkout,
/// never a locked one.
public struct WorktreeSelectionGroups: Sendable, Equatable {
    public enum Filter: String, CaseIterable, Sendable {
        /// Merged or squash-merged, whatever the grace period.
        case merged
        case upstreamGone
        /// No activity for more than the idle days.
        case idle
        /// Folder gone: forgotten with `git worktree prune`.
        case missing
        /// `git worktree remove` allowed right now.
        case removable
    }

    public enum Section: String, CaseIterable, Sendable {
        /// Merged, squash-merged or remote branch deleted.
        case finished
        case unmerged
        case uncommitted
        case missing
    }

    /// Worktrees that may be picked, in list order.
    public let selectable: [String]
    public let filters: [Filter: [String]]
    /// Every linked worktree (pickable or not), by section, in list order.
    public let sections: [Section: [String]]

    /// - Parameters:
    ///   - pickable: linked worktrees DiskCare can act on (their build folders or their removal).
    ///   - removable: those `git worktree remove` would accept now.
    ///   - order: list order (paths); others follow in the group's order.
    public init(group: RepositoryGroup, pickable: Set<String>, removable: Set<String>, idleDays: Int,
                order: [String] = [], now: Date = Date()) {
        let position = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let linked = group.linkedWorktrees.enumerated()
            .sorted { (position[$0.element.path] ?? order.count + $0.offset) < (position[$1.element.path] ?? order.count + $1.offset) }
            .map(\.element)
        let selectable = linked.filter { pickable.contains($0.path) && !$0.isLocked }
        self.selectable = selectable.map(\.path)

        var filters: [Filter: [String]] = [:]
        for worktree in selectable {
            var matches: [Filter] = []
            if worktree.isPrunable {
                matches.append(.missing)
            } else {
                let state = worktree.branchState
                if state.mergedInto != nil || state.squashMergedInto != nil { matches.append(.merged) }
                if state.upstreamGone != nil { matches.append(.upstreamGone) }
                if let idle = worktree.idleDays(now: now), idle > idleDays { matches.append(.idle) }
            }
            if removable.contains(worktree.path) { matches.append(.removable) }
            for filter in matches { filters[filter, default: []].append(worktree.path) }
        }
        self.filters = filters

        var sections: [Section: [String]] = [:]
        for worktree in linked {
            let section: Section = if worktree.isPrunable { .missing }
                else if worktree.isDirty { .uncommitted }
                else if worktree.isFinished { .finished }
                else { .unmerged }
            sections[section, default: []].append(worktree.path)
        }
        self.sections = sections
    }
}
