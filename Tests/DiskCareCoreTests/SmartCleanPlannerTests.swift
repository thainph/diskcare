import Foundation
import Testing
@testable import DiskCareCore

@Suite struct SmartCleanPlannerTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private let MB: Int64 = 1_000_000

    private func daysAgo(_ days: Int) -> Date { now.addingTimeInterval(-Double(days) * 86_400) }

    private func totals(_ bytes: Int64) -> Totals {
        var totals = Totals()
        totals.bytes = bytes
        return totals
    }

    private func workspace(_ path: String, kind: WorkspaceKind = .repository, idle: Int, dirty: Int = 0, merged: String? = nil) -> WorkspaceEntry {
        WorkspaceEntry(
            path: path, kind: kind, mainRepositoryPath: kind == .worktree ? "/repo" : nil,
            totals: totals(500 * MB), artifactBytes: 400 * MB, artifactCount: 1, lastSourceChangeAt: daysAgo(idle),
            git: GitInfo(branch: "feature", lastCommitAt: daysAgo(idle), lastHeadMoveAt: daysAgo(idle), uncommittedChanges: dirty, mergedInto: merged)
        )
    }

    private func artifact(_ path: String, workspace: String?, bytes: Int64 = 400_000_000) -> ArtifactEntry {
        ArtifactEntry(path: path, kind: .nodeModules, totals: totals(bytes), workspacePath: workspace, projectLastChangeAt: daysAgo(90))
    }

    private func checkout(_ path: String, main: Bool = false, idle: Int, dirty: Int = 0, merged: Bool = true, locked: String? = nil,
                          unavailable: String? = nil) -> WorktreeInfo {
        WorktreeInfo(
            path: path, isMain: main, branch: "f", head: "abc", isDetached: false, locked: locked, isPrunable: false,
            isOutsideScanRoots: false, totalBytes: 900 * MB, artifactBytes: 400 * MB, artifactCount: 1, lastActivityAt: daysAgo(idle),
            uncommittedChanges: dirty, branchState: WorktreeBranchState(mergedInto: merged ? "main" : nil),
            unavailableReason: unavailable, ignoredUserFiles: []
        )
    }

    private func report(workspaces: [WorkspaceEntry], artifacts: [ArtifactEntry], repositories: [RepositoryGroup]? = nil) -> ScanReport {
        var report = ScanReport(roots: ["/w"], scannedAt: now, stats: ScanStats(), gitDurationSeconds: 0, artifacts: artifacts, workspaces: workspaces)
        report.repositories = repositories
        return report
    }

    private func criteria(removeMerged: Bool = false, ignored: Set<String> = [], excluded: [String] = []) -> SmartCleanCriteria {
        SmartCleanCriteria(idleDays: 30, minimumBytes: 50 * MB, removeMergedWorktrees: removeMerged, ignoredProjects: ignored, excludedFolders: excluded)
    }

    /// A repository with a main checkout and four linked worktrees: merged + clean, merged + locked,
    /// merged + dirty, and unmerged + clean (idle 3 days, so not idle enough for its build folders).
    private func worktreeReport() -> ScanReport {
        let group = RepositoryGroup(mainPath: "/repo", worktrees: [
            checkout("/repo", main: true, idle: 1),
            checkout("/wt/merged", idle: 40),
            checkout("/wt/locked", idle: 40, locked: "agent"),
            checkout("/wt/dirty", idle: 40, dirty: 3),
            checkout("/wt/fresh", idle: 3, merged: false),
        ])
        return report(
            workspaces: [
                workspace("/repo", idle: 1),
                workspace("/wt/merged", kind: .worktree, idle: 40, merged: "main"),
                workspace("/wt/locked", kind: .worktree, idle: 40, merged: "main"),
                workspace("/wt/dirty", kind: .worktree, idle: 40, dirty: 3, merged: "main"),
                workspace("/wt/fresh", kind: .worktree, idle: 3),
            ],
            artifacts: [
                artifact("/repo/node_modules", workspace: "/repo"),
                artifact("/wt/merged/node_modules", workspace: "/wt/merged"),
                artifact("/wt/locked/node_modules", workspace: "/wt/locked"),
                artifact("/wt/dirty/node_modules", workspace: "/wt/dirty"),
                artifact("/wt/fresh/node_modules", workspace: "/wt/fresh"),
            ],
            repositories: [group]
        )
    }

    @Test func buildFoldersNeedTheIdleThresholdAndMinimumSize() {
        let report = report(
            workspaces: [workspace("/w/old", idle: 45), workspace("/w/recent", idle: 10), workspace("/w/tiny", idle: 90)],
            artifacts: [
                artifact("/w/old/node_modules", workspace: "/w/old"),
                artifact("/w/recent/node_modules", workspace: "/w/recent"),
                artifact("/w/tiny/node_modules", workspace: "/w/tiny", bytes: 5 * MB),
            ]
        )
        let plan = SmartCleanPlanner.projectPlan(report, criteria: criteria(), now: now)
        #expect(plan.buildFolders.map(\.path) == ["/w/old/node_modules"])
        #expect(plan.worktrees == nil)
        // The idle setting is honoured both ways.
        var lenient = criteria()
        lenient.idleDays = 7
        #expect(Set(SmartCleanPlanner.projectPlan(report, criteria: lenient, now: now).buildFolders.map(\.path))
            == ["/w/old/node_modules", "/w/recent/node_modules"])
    }

    @Test func workspacesWithUncommittedChangesAreLeftAlone() {
        let report = report(
            workspaces: [workspace("/w/clean", idle: 60), workspace("/w/dirty", idle: 60, dirty: 2)],
            artifacts: [artifact("/w/clean/node_modules", workspace: "/w/clean"), artifact("/w/dirty/node_modules", workspace: "/w/dirty")]
        )
        let plan = SmartCleanPlanner.projectPlan(report, criteria: criteria(), now: now)
        #expect(plan.buildFolders.map(\.path) == ["/w/clean/node_modules"])
    }

    @Test func ignoredProjectsAndExcludedFoldersAreLeftOut() {
        let report = report(
            workspaces: [workspace("/w/a", idle: 60), workspace("/w/b", idle: 60), workspace("/w/c", idle: 60)],
            artifacts: [
                artifact("/w/a/node_modules", workspace: "/w/a"),
                artifact("/w/b/node_modules", workspace: "/w/b"),
                artifact("/w/c/node_modules", workspace: "/w/c"),
            ]
        )
        let plan = SmartCleanPlanner.projectPlan(report, criteria: criteria(ignored: ["/w/a"], excluded: ["/w/b/"]), now: now)
        #expect(plan.buildFolders.map(\.path) == ["/w/c/node_modules"])
        // Excluding after the plan was built (Settings changed since the scan).
        #expect(plan.excluding(folders: ["/w/c"]).buildFolders.isEmpty)
    }

    @Test func mergedWorktreesOnlyWithTheSettingAndOnlyCleanUnlockedOnes() {
        let report = worktreeReport()
        let without = SmartCleanPlanner.projectPlan(report, criteria: criteria(), now: now)
        #expect(without.worktrees == nil)
        #expect(without.projectCandidates.allSatisfy { $0.action == .deleteArtifact })
        // Locked worktrees still lose idle build folders (code and branch stay); dirty and fresh ones do not.
        #expect(Set(without.buildFolders.map(\.path)) == ["/wt/merged/node_modules", "/wt/locked/node_modules"])

        let with = SmartCleanPlanner.projectPlan(report, criteria: criteria(removeMerged: true), now: now)
        let removals = with.worktrees?.entries ?? []
        #expect(removals.map(\.path) == ["/wt/merged"], "never locked, dirty, unmerged or the main checkout")
        #expect(removals.allSatisfy { $0.outcome == .remove && $0.candidates.allSatisfy { $0.action == .removeWorktree } })
        // The removed worktree's own build folder is not listed twice.
        #expect(with.buildFolders.map(\.path) == ["/wt/locked/node_modules"])
        #expect(with.projectCandidates.first?.action == .removeWorktree)
        #expect(with.bytes == 900 * MB + 400 * MB)
    }

    @Test func ignoredRepositoryKeepsItsWorktrees() {
        let plan = SmartCleanPlanner.projectPlan(worktreeReport(), criteria: criteria(removeMerged: true, ignored: ["/repo"]), now: now)
        #expect(plan.worktrees == nil)
        #expect(plan.buildFolders.isEmpty, "build folders of an ignored repository's worktrees stay too")
    }

    @Test func unavailableWorktreesAreNeverTouched() {
        let group = RepositoryGroup(mainPath: "/repo", worktrees: [
            checkout("/repo", main: true, idle: 1),
            checkout("/ext/wt", idle: 60, unavailable: "in an excluded folder"),
        ])
        let report = report(
            workspaces: [workspace("/ext/wt", kind: .worktree, idle: 60, merged: "main")],
            artifacts: [artifact("/ext/wt/node_modules", workspace: "/ext/wt")], repositories: [group]
        )
        let plan = SmartCleanPlanner.projectPlan(report, criteria: criteria(removeMerged: true), now: now)
        #expect(plan.isEmpty)
    }

    @Test func dockerTakesOnlyBuildCacheAndUnusedImages() throws {
        let df = try JSONDecoder().decode(SystemDFResponse.self, from: Data(DockerReportTests.legacyFixture.utf8))
        let docker = DockerReport(systemDF: df, version: nil, socketPath: "/tmp/d.sock")
        #expect(docker.unusedVolumeGroups.contains { !$0.isAnonymous }, "the fixture has unused named volumes")
        #expect(docker.unusedVolumeGroups.contains { $0.isAnonymous }, "the fixture has unused anonymous volumes")
        let plan = try #require(SmartCleanPlanner.dockerPlan(docker))
        // No volume of any kind (an anonymous one may hold a database) and no container.
        #expect(!plan.items.contains { $0.action == .removeVolume })
        #expect(!plan.items.contains { $0.action == .removeContainer })
        #expect(Set(plan.items.map(\.action)) == [.removeImage, .pruneBuildCache])
        #expect(!SmartCleanPlanner.dockerSelection.containers && !SmartCleanPlanner.dockerSelection.anonymousVolumes)
        #expect(SmartCleanPlanner.dockerSelection.volumes.isEmpty && SmartCleanPlanner.dockerSelection.projects.isEmpty)

        // The auto-clean tier: the build cache only.
        let safe = SmartCleanPlanner.safeTier(caches: nil, docker: docker)
        #expect(safe.docker?.items.map(\.action) == [.pruneBuildCache])
        #expect(safe.projectCandidates.isEmpty)
    }

    @Test func worktreeWithExcludedOrIgnoredFolderInsideIsKept() {
        let baseline = SmartCleanPlanner.projectPlan(worktreeReport(), criteria: criteria(removeMerged: true), now: now)
        #expect(baseline.worktrees?.entries.map(\.path) == ["/wt/merged"], "the fixture removes /wt/merged")

        // An excluded folder or an ignored project nested in the worktree keeps the whole worktree.
        for criteria in [criteria(removeMerged: true, excluded: ["/wt/merged/data"]),
                         criteria(removeMerged: true, ignored: ["/wt/merged/packages/app"])] {
            let plan = SmartCleanPlanner.projectPlan(worktreeReport(), criteria: criteria, now: now)
            #expect(plan.worktrees == nil)
        }
        // A sibling with a shared prefix is not "inside".
        let sibling = SmartCleanPlanner.projectPlan(worktreeReport(), criteria: criteria(removeMerged: true, excluded: ["/wt/merged-other/x"]), now: now)
        #expect(sibling.worktrees?.entries.map(\.path) == ["/wt/merged"])

        // Folders excluded after the plan was built, both directions.
        #expect(baseline.excluding(folders: ["/wt/merged/data"]).worktrees == nil)
        #expect(baseline.excluding(folders: ["/wt"]).worktrees == nil)
        #expect(baseline.excluding(folders: ["/elsewhere"]).worktrees?.entries.count == 1)
    }

    @Test func appExclusionsAreReadFromTheAppDefaults() throws {
        let suite = "dev.diskcare.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AppExclusions.read(defaults) == AppExclusions())
        defaults.set(["/w/excluded"], forKey: AppExclusions.excludedFoldersKey)
        defaults.set(["/w/ignored", "/repo"], forKey: AppExclusions.ignoredProjectsKey)
        let read = AppExclusions.read(defaults)
        #expect(read.excludedFolders == ["/w/excluded"])
        #expect(read.ignoredProjects == ["/w/ignored", "/repo"])
        #expect(AppExclusions.read(nil) == AppExclusions())
    }

    @Test func dockerWithoutSocketIsNeitherListedNorCounted() throws {
        let df = try JSONDecoder().decode(SystemDFResponse.self, from: Data(DockerReportTests.legacyFixture.utf8))
        let docker = DockerReport(systemDF: df, version: nil, socketPath: nil)
        #expect(SmartCleanPlanner.dockerPlan(docker) == nil)
        let safe = SmartCleanPlanner.safeTier(caches: nil, docker: docker)
        #expect(safe.docker == nil && safe.bytes == 0 && safe.isEmpty)
    }

    @Test func emptyReportsPlanNothing() {
        let plan = SmartCleanPlanner.plan(report: nil, caches: nil, docker: nil, criteria: criteria(removeMerged: true), now: now)
        #expect(plan.isEmpty && plan.bytes == 0)
    }
}
