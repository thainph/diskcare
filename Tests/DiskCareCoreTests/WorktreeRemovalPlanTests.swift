import Foundation
import Testing
@testable import DiskCareCore

@Suite struct WorktreeRemovalPlanTests {
    private func worktree(_ name: String, main: Bool = false, dirty: Int = 0, locked: Bool = false, prunable: Bool = false,
                          merged: Bool = true) -> WorktreeInfo {
        WorktreeInfo(
            path: "/r/" + name, isMain: main, branch: name, head: "abc", isDetached: false, locked: locked ? "agent" : nil, isPrunable: prunable,
            isOutsideScanRoots: false, totalBytes: 1_000, artifactBytes: 400, artifactCount: 1, lastActivityAt: nil,
            uncommittedChanges: dirty, branchState: WorktreeBranchState(mergedInto: merged ? "main" : nil)
        )
    }

    private func build(_ path: String, bytes: Int64 = 400, workspace: String? = nil) -> CleanupCandidate {
        CleanupCandidate(action: .deleteArtifact, path: path, kind: .nodeModules, bytes: bytes, hardlinkedBytes: 0, idleDays: nil,
                         workspacePath: workspace, mainRepositoryPath: nil, reason: "test")
    }

    private func removal(_ path: String) -> CleanupCandidate {
        CleanupCandidate(action: .removeWorktree, path: path, kind: nil, bytes: 1_000, hardlinkedBytes: 0, idleDays: nil,
                         workspacePath: path, mainRepositoryPath: "/r/main", reason: "test")
    }

    @Test func eachPickGetsOneOutcome() {
        let main = worktree("main", main: true)
        let clean = worktree("clean"), dirty = worktree("dirty", dirty: 2), locked = worktree("locked", locked: true)
        let gone1 = worktree("gone1", prunable: true), gone2 = worktree("gone2", prunable: true)
        let group = RepositoryGroup(mainPath: "/r/main", worktrees: [main, clean, dirty, locked, gone1, gone2])
        let prune = CleanupCandidate(action: .pruneWorktrees, path: WorktreeCleanup.pruneTarget(of: "/r/main"), kind: nil, bytes: 0,
                                     hardlinkedBytes: 0, idleDays: nil, workspacePath: "/r/main", mainRepositoryPath: "/r/main", reason: "test")
        let manual: [String: WorktreeCleanup.ManualActions] = [
            clean.path: .init(artifacts: [build("/r/clean/node_modules")], removal: removal(clean.path)),
            dirty.path: .init(artifacts: [build("/r/dirty/node_modules")]),
            locked.path: .init(artifacts: [build("/r/locked/node_modules")]),
            gone1.path: .init(), gone2.path: .init(),
        ]
        let loose = build("/elsewhere/dist", bytes: 50)
        let plan = WorktreeRemovalPlan(
            worktrees: [main, clean, dirty, locked, gone1, gone2], repositories: [group], manual: manual,
            mainBuilds: [main.path: [build("/r/main/node_modules", bytes: 300)]], prunes: [prune], buildFolders: [loose]
        )
        let outcomes = Dictionary(uniqueKeysWithValues: plan.entries.map { ($0.path, $0.outcome) })
        #expect(outcomes[main.path] == .buildsOnly(.mainCheckout))
        #expect(outcomes[clean.path] == .remove)
        #expect(outcomes[dirty.path] == .buildsOnly(.uncommittedChanges(2)))
        #expect(outcomes[locked.path] == .buildsOnly(.locked))
        #expect(outcomes[gone1.path] == .forget && outcomes[gone2.path] == .forget)
        #expect(outcomes[loose.path] == .buildsOnly(.notAWorktree))

        // A removed worktree's build folders are not cleaned separately; one prune per repository.
        let actions = plan.candidates.map { "\($0.action):\($0.path)" }
        #expect(!actions.contains("deleteArtifact:/r/clean/node_modules"))
        #expect(actions.filter { $0.hasPrefix("pruneWorktrees") }.count == 1)
        #expect(Set(actions) == [
            "deleteArtifact:/r/main/node_modules", "removeWorktree:/r/clean", "deleteArtifact:/r/dirty/node_modules",
            "deleteArtifact:/r/locked/node_modules", "pruneWorktrees:\(prune.path)", "deleteArtifact:/elsewhere/dist",
        ])
        #expect(plan.removals.count == 1 && plan.forgotten.count == 2 && plan.buildsOnly.count == 4)
        #expect(plan.bytes == 300 + 1_000 + 400 + 400 + 0 + 50)
    }

    @Test func missingWorktreeWithoutPruneIsNotTouched() {
        let gone = worktree("gone", prunable: true)
        let plan = WorktreeRemovalPlan(worktrees: [gone], repositories: [RepositoryGroup(mainPath: "/r/main", worktrees: [worktree("main", main: true), gone])],
                                       manual: [:], prunes: [])
        #expect(plan.entries.first?.outcome == .buildsOnly(.unreachable))
        #expect(plan.isEmpty)
    }

    @Test func buildFolderPickedTwiceIsCleanedOnce() {
        let dirty = worktree("dirty", dirty: 1)
        let node = build("/r/dirty/node_modules")
        let plan = WorktreeRemovalPlan(worktrees: [dirty], repositories: [], manual: [dirty.path: .init(artifacts: [node])], prunes: [],
                                       buildFolders: [node])
        #expect(plan.candidates.count == 1)
        #expect(plan.entries.count == 1)
    }
}
