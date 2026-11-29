import Foundation
import Testing
@testable import DiskCareCore

@Suite struct WorktreeSelectionGroupsTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func worktree(_ name: String, main: Bool = false, merged: Bool = false, squash: Bool = false, gone: Bool = false,
                          idleDays: Double = 0, dirty: Int = 0, locked: Bool = false, prunable: Bool = false) -> WorktreeInfo {
        WorktreeInfo(
            path: "/r/" + name, isMain: main, branch: name, head: nil, isDetached: false, locked: locked ? "agent" : nil, isPrunable: prunable,
            isOutsideScanRoots: false, totalBytes: 100, artifactBytes: 50, artifactCount: 1,
            lastActivityAt: now.addingTimeInterval(-idleDays * 86_400), uncommittedChanges: dirty,
            branchState: WorktreeBranchState(mergedInto: merged ? "main" : nil, squashMergedInto: squash ? "main" : nil, upstreamGone: gone ? "origin/x" : nil)
        )
    }

    @Test func filtersAndSections() {
        let group = RepositoryGroup(mainPath: "/r/main", worktrees: [
            worktree("main", main: true, merged: true),
            worktree("fresh-merged", merged: true, idleDays: 0.5),
            worktree("squashed", squash: true, idleDays: 40),
            worktree("gone", gone: true),
            worktree("wip", idleDays: 50, dirty: 3),
            worktree("locked", merged: true, locked: true),
            worktree("missing", prunable: true),
            worktree("busy"),
        ])
        let pickable: Set = ["/r/fresh-merged", "/r/squashed", "/r/gone", "/r/wip", "/r/locked", "/r/missing", "/r/busy"]
        let groups = WorktreeSelectionGroups(group: group, pickable: pickable, removable: ["/r/fresh-merged", "/r/squashed", "/r/gone"],
                                             idleDays: 30, now: now)
        // Never the main checkout, never a locked worktree.
        #expect(groups.selectable == ["/r/fresh-merged", "/r/squashed", "/r/gone", "/r/wip", "/r/missing", "/r/busy"])
        // Merged regardless of the grace period; the missing one only under "missing".
        #expect(groups.filters[.merged] == ["/r/fresh-merged", "/r/squashed"])
        #expect(groups.filters[.upstreamGone] == ["/r/gone"])
        #expect(groups.filters[.idle] == ["/r/squashed", "/r/wip"])
        #expect(groups.filters[.missing] == ["/r/missing"])
        #expect(groups.filters[.removable] == ["/r/fresh-merged", "/r/squashed", "/r/gone"])
        // Sections hold every linked worktree, the locked one included.
        #expect(groups.sections[.finished] == ["/r/fresh-merged", "/r/squashed", "/r/gone", "/r/locked"])
        #expect(groups.sections[.uncommitted] == ["/r/wip"])
        #expect(groups.sections[.missing] == ["/r/missing"])
        #expect(groups.sections[.unmerged] == ["/r/busy"])
    }

    @Test func followsTheListOrder() {
        let group = RepositoryGroup(mainPath: "/r/main", worktrees: [worktree("main", main: true), worktree("a", merged: true), worktree("b", merged: true)])
        let groups = WorktreeSelectionGroups(group: group, pickable: ["/r/a", "/r/b"], removable: [], idleDays: 30, order: ["/r/b", "/r/a"], now: now)
        #expect(groups.selectable == ["/r/b", "/r/a"])
        #expect(groups.sections[.finished] == ["/r/b", "/r/a"])
    }
}
