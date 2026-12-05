import Foundation
import Testing
@testable import DiskCareCore

@Suite struct CleanupTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func daysAgo(_ days: Int) -> Date { now.addingTimeInterval(-Double(days) * 86_400) }

    private func totals(_ bytes: Int64) -> Totals {
        var totals = Totals()
        totals.bytes = bytes
        return totals
    }

    private func workspace(_ path: String, kind: WorkspaceKind = .repository, idle: Int, dirty: Int = 0, merged: String? = nil, sourceChange: Int = 0) -> WorkspaceEntry {
        WorkspaceEntry(
            path: path, kind: kind, mainRepositoryPath: kind == .worktree ? "/repo" : nil,
            totals: totals(500_000_000), artifactBytes: 400_000_000, artifactCount: 1,
            lastSourceChangeAt: daysAgo(sourceChange),
            git: GitInfo(branch: "feature", lastCommitAt: daysAgo(idle), lastHeadMoveAt: daysAgo(idle),
                         uncommittedChanges: dirty, mergedInto: merged)
        )
    }

    private func artifact(_path path: String, kind: ArtifactKind, workspace: String?, bytes: Int64 = 400_000_000) -> ArtifactEntry {
        ArtifactEntry(path: path, kind: kind, totals: totals(bytes), workspacePath: workspace, projectLastChangeAt: daysAgo(90))
    }

    private func report(workspaces: [WorkspaceEntry], artifacts: [ArtifactEntry]) -> ScanReport {
        ScanReport(roots: ["/w"], scannedAt: now, stats: ScanStats(), gitDurationSeconds: 0, artifacts: artifacts, workspaces: workspaces)
    }

    @Test func cleanWorkspaceIgnoresNoisyFileMtimes() {
        // Source files touched today, but last commit/checkout 40 days ago and tree is clean.
        let ws = workspace("/w/a", idle: 40)
        #expect(ws.idleDays(now: now) == 40)
        // Dirty tree: recent file changes count as activity.
        #expect(workspace("/w/b", idle: 40, dirty: 2).idleDays(now: now) == 0)
    }

    @Test func buildFoldersOutsideRepositoriesCanBePickedByHand() {
        let report = report(
            workspaces: [workspace("/w/app", idle: 60)],
            artifacts: [
                artifact(_path: "/w/app/node_modules", kind: .nodeModules, workspace: "/w/app"),
                artifact(_path: "/w/loose/node_modules", kind: .nodeModules, workspace: nil, bytes: 700_000_000),
                artifact(_path: "/w/tool/target", kind: .cargoTarget, workspace: nil, bytes: 0),
            ]
        )
        let loose = CleanupPlanner.looseCandidates(report, now: now)
        #expect(loose.map(\.path) == ["/w/loose/node_modules"], "only build folders without a repository, never empty ones")
        #expect(loose.first?.idleDays == 90, "idle days from the owning folder")
        #expect(CleanupPlanner.manualCandidates(report, now: now).values.joined().allSatisfy { $0.workspacePath != nil })
    }

    @Test func repositoryWithUnknownGitStateIsTreatedLikeADirtyOne() {
        var unknown = workspace("/w/big", idle: 60, sourceChange: 60)
        unknown.git = nil  // git status timed out
        let report = report(workspaces: [unknown], artifacts: [artifact(_path: "/w/big/node_modules", kind: .nodeModules, workspace: "/w/big")])
        #expect(CleanupPlanner.plan(report, criteria: CleanupCriteria(minimumIdleDays: 30), now: now).isEmpty)
        #expect(CleanupPlanner.plan(report, criteria: CleanupCriteria(minimumIdleDays: 30, includeDirty: true), now: now).count == 1)
    }

    @Test func plansOnlyIdleCleanWorkspacesByDefault() {
        let report = report(
            workspaces: [workspace("/w/old", idle: 60), workspace("/w/new", idle: 3), workspace("/w/dirty", idle: 90, dirty: 1, sourceChange: 90)],
            artifacts: [
                artifact(_path: "/w/old/node_modules", kind: .nodeModules, workspace: "/w/old"),
                artifact(_path: "/w/new/node_modules", kind: .nodeModules, workspace: "/w/new"),
                artifact(_path: "/w/dirty/.terraform", kind: .terraform, workspace: "/w/dirty"),
                artifact(_path: "/w/loose/target", kind: .cargoTarget, workspace: nil),
            ]
        )
        let plan = CleanupPlanner.plan(report, criteria: CleanupCriteria(minimumIdleDays: 30), now: now)
        #expect(Set(plan.map(\.path)) == ["/w/old/node_modules", "/w/loose/target"])

        let withDirty = CleanupPlanner.plan(report, criteria: CleanupCriteria(minimumIdleDays: 30, includeDirty: true), now: now)
        #expect(withDirty.contains { $0.path == "/w/dirty/.terraform" })

        let terraformOnly = CleanupPlanner.plan(report, criteria: CleanupCriteria(kinds: [.terraform], minimumIdleDays: 30, includeDirty: true), now: now)
        #expect(terraformOnly.map(\.path) == ["/w/dirty/.terraform"])
    }

    @Test func mergedWorktreeIsRemovedInsteadOfItsArtifacts() {
        let report = report(
            workspaces: [
                workspace("/w/wt/done", kind: .worktree, idle: 20, merged: "origin/develop"),
                workspace("/w/wt/open", kind: .worktree, idle: 20),
            ],
            artifacts: [
                artifact(_path: "/w/wt/done/.terraform", kind: .terraform, workspace: "/w/wt/done"),
                artifact(_path: "/w/wt/open/.terraform", kind: .terraform, workspace: "/w/wt/open"),
            ]
        )
        let criteria = CleanupCriteria(minimumIdleDays: 14, removeMergedWorktrees: true)
        let plan = CleanupPlanner.plan(report, criteria: criteria, now: now)
        #expect(plan.count == 2)
        #expect(plan.contains { $0.action == .removeWorktree && $0.path == "/w/wt/done" })
        #expect(plan.contains { $0.action == .deleteArtifact && $0.path == "/w/wt/open/.terraform" })

        let mergedOnly = CleanupPlanner.plan(report, criteria: CleanupCriteria(minimumIdleDays: 14, mergedOnly: true), now: now)
        #expect(mergedOnly.map(\.path) == ["/w/wt/done/.terraform"])
    }

    @Test func excludedWorkspacesAreNeverSuggested() {
        let report = report(
            workspaces: [workspace("/w/old", idle: 60), workspace("/w/wt/done", kind: .worktree, idle: 60, merged: "origin/main")],
            artifacts: [
                artifact(_path: "/w/old/node_modules", kind: .nodeModules, workspace: "/w/old"),
                artifact(_path: "/w/wt/done/node_modules", kind: .nodeModules, workspace: "/w/wt/done"),
            ]
        )
        let criteria = CleanupCriteria(minimumIdleDays: 30, removeMergedWorktrees: true, excludedWorkspaces: ["/w/old", "/w/wt/done"])
        #expect(CleanupPlanner.plan(report, criteria: criteria, now: now).isEmpty)
    }

    @Test func manualCandidatesIncludeActiveWorkspaces() {
        let report = report(
            workspaces: [
                workspace("/w/active", idle: 0),
                workspace("/w/wt/done", kind: .worktree, idle: 1, merged: "origin/main"),
                workspace("/w/wt/dirty", kind: .worktree, idle: 1, dirty: 2, merged: "origin/main"),
            ],
            artifacts: [
                artifact(_path: "/w/active/node_modules", kind: .nodeModules, workspace: "/w/active", bytes: 10),
                artifact(_path: "/w/active/.next", kind: .jsFrameworkBuild, workspace: "/w/active"),
                artifact(_path: "/w/loose/target", kind: .cargoTarget, workspace: nil),
            ]
        )
        let manual = CleanupPlanner.manualCandidates(report, now: now)
        #expect(manual["/w/active"]?.map(\.path) == ["/w/active/.next", "/w/active/node_modules"])
        #expect(manual["/w/wt/done"]?.map(\.action) == [.removeWorktree])
        #expect(manual["/w/wt/dirty"] == nil)
        #expect(manual.values.joined().contains { $0.path == "/w/loose/target" } == false)
    }

    @Test func cleanerDeletesOnlyValidatedPathsInsideRoots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-clean-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let modules = root + "/app/node_modules/pkg"
        try FileManager.default.createDirectory(atPath: modules, withIntermediateDirectories: true)
        try Data(count: 10_000).write(to: URL(fileURLWithPath: modules + "/index.js"))
        let normalizedRoot = ScanOptions.normalize(root)

        let target = CleanupCandidate(
            action: .deleteArtifact, path: normalizedRoot + "/app/node_modules", kind: .nodeModules,
            bytes: 10_000, hardlinkedBytes: 0, idleDays: 40, workspacePath: nil, mainRepositoryPath: nil, reason: "test"
        )
        let outside = CleanupCandidate(
            action: .deleteArtifact, path: "/tmp/not-a-root/node_modules", kind: .nodeModules,
            bytes: 1, hardlinkedBytes: 0, idleDays: 40, workspacePath: nil, mainRepositoryPath: nil, reason: "test"
        )
        let log = DeletionLog(path: root + "-deletions.jsonl")
        defer { try? FileManager.default.removeItem(atPath: log.path) }
        let outcomes = Cleaner.execute([target, outside], roots: [normalizedRoot], mode: .delete, log: log)

        #expect(outcomes.first { $0.candidate.path == target.path }?.succeeded == true)
        #expect(outcomes.first { $0.candidate.path == outside.path }?.error == "outside scan roots")
        #expect(!FileManager.default.fileExists(atPath: target.path))
        // No staging directory left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: normalizedRoot + "/app").isEmpty)
        // Both attempts are audited: one intent + one result per candidate.
        let records = log.records()
        #expect(records.count == 4 && records.filter { $0.result == "started" }.count == 2)
        #expect(records.filter { $0.result == "started" }.allSatisfy { $0.phase == "intent" },
                "intent records must carry phase: intent")
        #expect(records.filter { $0.result != "started" }.allSatisfy { $0.phase == "result" },
                "result records must carry phase: result")
        #expect(records.contains { $0.path == target.path && $0.result == "ok" && $0.source == "artifact" && $0.bytes == 10_000 })
        #expect(records.contains { $0.path == outside.path && $0.result == "outside scan roots" })
    }

    @Test func vendoredBuildDirectoriesAreNotArtifacts() {
        #expect(ArtifactRules.classify(directoryName: "build", parentMarkers: .gradleBuild, vendored: true) == nil)
        #expect(ArtifactRules.classify(directoryName: "node_modules", parentMarkers: [], vendored: true) == .nodeModules)
        #expect(ArtifactRules.isVendored("/x/android/third_party/OpenCV/sdk/"))
    }

    // MARK: applyingCleanup accuracy

    private func outcome(_ path: String, action: CleanupAction, bytes: Int64 = 0) -> CleanupOutcome {
        CleanupOutcome(
            candidate: CleanupCandidate(
                action: action, path: path, kind: action == .deleteArtifact ? .nodeModules : nil,
                bytes: bytes, hardlinkedBytes: 0, idleDays: 30, workspacePath: nil, mainRepositoryPath: nil, reason: "test"
            ),
            succeeded: true, error: nil
        )
    }

    private func totals(bytes: Int64, files: Int64 = 0) -> Totals {
        var t = Totals()
        t.bytes = bytes
        t.files = files
        return t
    }

    @Test func applyingCleanupDoesNotInflateOtherInHome() {
        // Scenario: workspace A (main scan) contains external worktree B (extra scan).
        // Deleting artifact X inside B must not reduce A.totals.bytes, since A never included B.
        var stats = ScanStats()
        stats.bytes = 200_000_000  // 200 MB: 100 A + 100 B (via extra scan)
        stats.files = 2000
        var report = ScanReport(
            roots: ["/w"], scannedAt: now, stats: stats, gitDurationSeconds: 0,
            artifacts: [
                ArtifactEntry(path: "/w/a/node_modules", kind: .nodeModules,
                              totals: totals(bytes: 60_000_000, files: 600), workspacePath: "/w/a", projectLastChangeAt: daysAgo(90)),
                // X is inside external worktree B
                ArtifactEntry(path: "/w/a/feature/node_modules", kind: .nodeModules,
                              totals: totals(bytes: 40_000_000, files: 400), workspacePath: "/w/a/feature", projectLastChangeAt: daysAgo(90)),
            ],
            workspaces: [
                WorkspaceEntry(path: "/w/a", kind: .repository, mainRepositoryPath: nil,
                               totals: totals(bytes: 100_000_000, files: 1000), artifactBytes: 60_000_000, artifactCount: 1,
                               lastSourceChangeAt: daysAgo(30), git: nil),
                WorkspaceEntry(path: "/w/a/feature", kind: .worktree, mainRepositoryPath: "/w/a",
                               totals: totals(bytes: 100_000_000, files: 1000), artifactBytes: 40_000_000, artifactCount: 1,
                               lastSourceChangeAt: daysAgo(30), git: nil),
            ]
        )
        // feature branch is an extra-scanned external path: its bytes come from a separate scan.
        report.externalPaths = ["/w/a/feature"]

        let cleaned = report.applyingCleanup([outcome("/w/a/feature/node_modules", action: .deleteArtifact, bytes: 40_000_000)])

        // External artifact: stats.bytes must not change (feature was not measured in the main scan).
        #expect(cleaned.stats.bytes == stats.bytes, "external artifact removal must not change stats.bytes")
        #expect(cleaned.stats.files == stats.files, "external artifact removal must not change stats.files")
        // Workspace A.totals must not change either.
        let wsA = cleaned.workspaces.first { $0.path == "/w/a" }
        #expect(wsA?.totals.bytes == 100_000_000, "external artifact removal must not reduce parent workspace totals")
        // The artifact must be gone from the list.
        #expect(cleaned.artifacts.allSatisfy { $0.path != "/w/a/feature/node_modules" })
    }

    @Test func applyingCleanupDeduplicatesNestedWorktrees() {
        // Removing worktree B (50 MB) which contains worktree C (10 MB): workspace A should only
        // lose 50 MB (B includes C), not 60 MB (double-counting C).
        var stats = ScanStats()
        stats.bytes = 200_000_000
        stats.files = 2000
        let report = ScanReport(
            roots: ["/w"], scannedAt: now, stats: stats, gitDurationSeconds: 0,
            artifacts: [],
            workspaces: [
                WorkspaceEntry(path: "/w/a", kind: .repository, mainRepositoryPath: nil,
                               totals: totals(bytes: 200_000_000, files: 2000), artifactBytes: 0, artifactCount: 0,
                               lastSourceChangeAt: daysAgo(30), git: nil),
                WorkspaceEntry(path: "/w/a/b", kind: .worktree, mainRepositoryPath: "/w/a",
                               totals: totals(bytes: 50_000_000, files: 500), artifactBytes: 0, artifactCount: 0,
                               lastSourceChangeAt: daysAgo(30), git: nil),
                WorkspaceEntry(path: "/w/a/b/c", kind: .worktree, mainRepositoryPath: "/w/a",
                               totals: totals(bytes: 10_000_000, files: 100), artifactBytes: 0, artifactCount: 0,
                               lastSourceChangeAt: daysAgo(30), git: nil),
            ]
        )

        let cleaned = report.applyingCleanup([
            outcome("/w/a/b", action: .removeWorktree, bytes: 50_000_000),
            outcome("/w/a/b/c", action: .removeWorktree, bytes: 10_000_000),
        ])

        // A loses only B (50 MB), not B + C (60 MB): C is already counted inside B.
        let wsA = cleaned.workspaces.first { $0.path == "/w/a" }
        #expect(wsA?.totals.bytes == 150_000_000, "nested worktree bytes must not be double-counted")
        #expect(cleaned.stats.bytes == 150_000_000, "stats.bytes must decrease by the top-level checkout only")
        #expect(cleaned.stats.files == 1500, "stats.files must decrease consistently")
    }

    @Test func applyingCleanupAdjustsFileCount() {
        // Removing a non-external artifact must reduce stats.files in proportion to the artifact's file count.
        var stats = ScanStats()
        stats.bytes = 100_000_000
        stats.files = 1000
        let report = ScanReport(
            roots: ["/w"], scannedAt: now, stats: stats, gitDurationSeconds: 0,
            artifacts: [
                ArtifactEntry(path: "/w/a/node_modules", kind: .nodeModules,
                              totals: totals(bytes: 60_000_000, files: 600), workspacePath: "/w/a", projectLastChangeAt: daysAgo(90)),
            ],
            workspaces: [
                WorkspaceEntry(path: "/w/a", kind: .repository, mainRepositoryPath: nil,
                               totals: totals(bytes: 100_000_000, files: 1000), artifactBytes: 60_000_000, artifactCount: 1,
                               lastSourceChangeAt: daysAgo(30), git: nil),
            ]
        )

        let cleaned = report.applyingCleanup([outcome("/w/a/node_modules", action: .deleteArtifact, bytes: 60_000_000)])

        #expect(cleaned.stats.bytes == 40_000_000)
        #expect(cleaned.stats.files == 400)
        let wsA = cleaned.workspaces.first { $0.path == "/w/a" }
        #expect(wsA?.totals.bytes == 40_000_000)
    }
}

