import Foundation
import Testing
@testable import DiskCareCore

private let GB: Int64 = 1_000_000_000
private let hour: TimeInterval = 3600
private let day: TimeInterval = 86_400

/// A temporary directory with real paths (git prints `/private/var/…`, not `/var/…`).
private func temporaryDirectory() throws -> String {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-wt-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return WorktreeDiscovery.resolve(path)
}

/// Runs git with an isolated configuration (no global hooks, signing or templates).
@discardableResult
private func git(_ directory: String, _ arguments: String...) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", directory, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                         "-c", "init.defaultBranch=main"] + arguments
    process.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "HOME": NSHomeDirectory(), "LC_ALL": "C"]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "git", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: arguments.joined(separator: " ")])
    }
    return String(decoding: data, as: UTF8.self)
}

/// A path as the scanner spells it (`/var/…` for `/private/var/…`).
private func scanned(_ path: String) -> String { ScanOptions.normalize(path) }

private func write(_ path: String, _ text: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
}

/// A repository at `<base>/repo` with one commit on `main` and a Node project.
private func makeRepository(in base: String) throws -> String {
    let repo = base + "/repo"
    try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
    try git(repo, "init", "-q")
    try write(repo + "/package.json", "{}\n")
    try write(repo + "/README", "hello\n")
    try write(repo + "/.gitignore", "node_modules/\n")
    try git(repo, "add", ".")
    try git(repo, "commit", "-qm", "initial")
    return repo
}

/// A feature branch with one commit in a new worktree at `path`.
private func addWorktree(_ repo: String, at path: String, branch: String, file: String) throws {
    try git(repo, "worktree", "add", "-q", "-b", branch, path)
    try write(path + "/" + file, "\(branch)\n")
    try git(path, "add", ".")
    try git(path, "commit", "-qm", "work on \(branch)")
}

private func analyze(_ roots: [String]) -> ScanReport {
    WorktreeDiscovery.discover(DiskAnalyzer.analyze(ScanOptions(roots: roots)), unreadablePaths: [])
}

@Suite struct WorktreeListTests {
    @Test func parsesPorcelainEntries() {
        let entries = WorktreeGit.parse("""
        worktree /r/main
        HEAD abc
        branch refs/heads/main

        worktree /r/wt-a
        HEAD def
        detached
        locked agent running

        worktree /r/wt-gone
        HEAD 123
        branch refs/heads/feature/x
        prunable gitdir file points to non-existent location

        """)
        #expect(entries.map(\.path) == ["/r/main", "/r/wt-a", "/r/wt-gone"])
        #expect(entries[0].branch == "main")
        #expect(entries[1].isDetached && entries[1].locked == "agent running" && entries[1].branch == nil)
        #expect(entries[2].branch == "feature/x" && entries[2].prunable != nil)
        #expect(WorktreeGit.parse("worktree /b\nbare\n").first?.isBare == true)
    }
}

@Suite struct WorktreeDiscoveryTests {
    @Test func includesWorktreesOutsideTheScanRootsAndPrunableEntries() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base + "/projects")
        try addWorktree(repo, at: base + "/projects/wt-inside", branch: "inside", file: "a.txt")
        try addWorktree(repo, at: base + "/elsewhere/wt-outside", branch: "outside", file: "b.txt")
        try addWorktree(repo, at: base + "/projects/wt-deleted", branch: "deleted", file: "c.txt")
        try write(base + "/elsewhere/wt-outside/node_modules/pkg/index.js", String(repeating: "x", count: 50_000))
        try FileManager.default.removeItem(atPath: base + "/projects/wt-deleted")

        let report = analyze([base + "/projects"])
        let group = try #require(report.repositories?.first)
        #expect(group.mainPath == scanned(repo))
        #expect(group.linkedCount == 3)
        #expect(report.externalPaths == [scanned(base + "/elsewhere/wt-outside")])

        let outside = try #require(group.worktrees.first { $0.path.hasSuffix("wt-outside") })
        #expect(outside.isOutsideScanRoots && outside.branch == "outside")
        #expect(outside.artifactBytes > 0, "measured by the extra scan")
        #expect(report.artifacts.contains { $0.path == scanned(base + "/elsewhere/wt-outside/node_modules") })
        #expect(report.cleanupRoots.contains(scanned(base + "/elsewhere/wt-outside")))
        #expect(report.stats.bytes < report.stats.bytes + outside.totalBytes, "extra scans stay out of the root stats")

        let deleted = try #require(group.worktrees.first { $0.path.hasSuffix("wt-deleted") })
        #expect(deleted.isPrunable)
        #expect(deleted.staleness(idleDays: 30).isStale)
        #expect(WorktreeCleanup.pruneCandidates(report).map(\.path) == [WorktreeCleanup.pruneTarget(of: scanned(repo))])

        let main = try #require(group.worktrees.first)
        #expect(main.isMain && main.branch == "main")
        #expect(!main.staleness(idleDays: 0).isStale, "the main checkout is never stale")
    }

    @Test func worktreesInSkippedFoldersAreMeasuredOnceAndKeptOutOfHistory() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base + "/home/code")
        try addWorktree(repo, at: base + "/home/code/wt-scanned", branch: "scanned", file: "a.txt")
        try addWorktree(repo, at: base + "/home/excluded/wt-skipped", branch: "skipped", file: "b.txt")
        try addWorktree(repo, at: base + "/home/private/wt-private", branch: "private", file: "c.txt")
        for name in ["code/wt-scanned", "excluded/wt-skipped", "private/wt-private"] {
            try write("\(base)/home/\(name)/node_modules/m.js", String(repeating: "q", count: 30_000))
        }
        let skipped: Set<String> = [scanned(base + "/home/excluded"), scanned(base + "/home/private")]
        let home = DiskAnalyzer.analyze(ScanOptions(roots: [base + "/home"], excludedPaths: skipped))
        let report = WorktreeDiscovery.discover(home, skippedPaths: skipped, unreadablePaths: [base + "/home/private"])

        #expect(report.externalPaths == [scanned(base + "/home/excluded/wt-skipped")], "scanned by the home scan: not again; unreadable: never")
        #expect(report.stats == home.stats)
        #expect(report.artifacts.filter { $0.path.hasSuffix("wt-skipped/node_modules") }.count == 1)
        #expect(!report.artifacts.contains { $0.path.contains("wt-private") })
        #expect(report.artifacts.filter { $0.path.hasSuffix("wt-scanned/node_modules") }.count == 1)
        #expect(report.projectBytes == home.projectBytes, "the breakdown only counts what the scan read")
        let group = try #require(report.repositories?.first)
        #expect(group.worktrees.first { $0.path.hasSuffix("wt-private") }?.totalBytes == 0)

        let path = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-history-\(UUID().uuidString)/history.sqlite").path
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let store = try HistoryStore(path: path)
        let record = try store.record(report: report, freeBytes: nil)
        #expect(try !store.artifactSizes(scanID: record.id).keys.contains { $0.contains("wt-skipped") },
                "history compares against scanned bytes: extra scans stay out")
        #expect(try store.repositorySizes(scanID: record.id)[group.mainPath]?.worktreeCount == 3)
    }

    @Test func userExcludedWorktreesAreNeitherMeasuredNorCleanable() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base + "/home/code")
        try addWorktree(repo, at: base + "/home/private/wt", branch: "p", file: "p.txt")
        try addWorktree(repo, at: base + "/elsewhere/wt", branch: "e", file: "e.txt")
        try git(repo, "merge", "-q", "--no-edit", "p")
        try write(base + "/home/private/wt/node_modules/m.js", String(repeating: "m", count: 20_000))
        let excluded = [base + "/home/private", base + "/elsewhere"]
        let home = DiskAnalyzer.analyze(ScanOptions(roots: [base + "/home"], excludedPaths: Set(excluded.map(scanned))))
        let report = WorktreeDiscovery.discover(home, skippedPaths: Set(excluded.map(scanned)), unreadablePaths: [], userExcluded: excluded)

        #expect(report.externalPaths == [])
        #expect(!report.cleanupRoots.contains { $0.contains("private") || $0.contains("elsewhere") })
        let group = try #require(report.repositories?.first)
        #expect(group.linkedWorktrees.allSatisfy { $0.unavailableReason == "excluded" && $0.totalBytes == 0 })
        #expect(WorktreeCleanup.staleArtifactCandidates(report, idleDays: 0).isEmpty)
        #expect(WorktreeCleanup.removalCandidates(report, idleDays: 0).isEmpty)
    }

    @Test func deepestFolderDecidesWhatWasScanned() {
        let scope = WorktreeDiscovery.Scope(
            roots: ["/h", "/h/Documents/Code"], skipped: ["/h/Documents", "/h/Library"], unreadable: ["/h/Documents"], userExcluded: ["/h/code/secret"]
        )
        #expect(scope.wasScanned("/h/Documents/Code/app/wt"), "an old root inside a protected folder is still read")
        #expect(!scope.wasScanned("/h/Documents/Other/wt") && !scope.mayMeasure("/h/Documents/Other/wt"))
        #expect(!scope.wasScanned("/h/Library/x/wt") && scope.mayMeasure("/h/Library/x/wt"))
        #expect(scope.isUserExcluded("/h/code/secret/wt") && !scope.mayMeasure("/h/code/secret/wt"))
        #expect(scope.wasScanned("/h/code/app"))
    }

    @Test func nestedWorktreesAreCountedOnce() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        try addWorktree(repo, at: repo + "/.worktrees/a", branch: "a", file: "a.txt")
        try write(repo + "/.worktrees/a/node_modules/x.js", String(repeating: "y", count: 80_000))

        let report = analyze([base])
        let group = try #require(report.repositories?.first)
        let mainWorkspace = try #require(report.workspaces.first { $0.path == scanned(repo) })
        #expect(group.totalBytes == mainWorkspace.totals.bytes, "the nested worktree is inside the main checkout's total once")
        #expect(group.worktrees[0].artifactBytes == 0)
        #expect(group.worktrees[1].artifactBytes > 0)
    }
}

@Suite struct WorktreeBranchStateTests {
    @Test func detectsMergedSquashMergedAndGoneUpstream() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        let remote = base + "/remote.git"
        try git(base, "init", "-q", "--bare", remote)
        try git(repo, "remote", "add", "origin", remote)
        try git(repo, "push", "-q", "-u", "origin", "main")

        // Fast-forward merged.
        try addWorktree(repo, at: base + "/wt-merged", branch: "merged", file: "m.txt")
        try git(repo, "merge", "-q", "--ff-only", "merged")
        // Squash merged: two commits on the branch, one squashed commit on main.
        try addWorktree(repo, at: base + "/wt-squash", branch: "squash", file: "s1.txt")
        try write(base + "/wt-squash/s2.txt", "more\n")
        try git(base + "/wt-squash", "add", ".")
        try git(base + "/wt-squash", "commit", "-qm", "second")
        try git(repo, "merge", "-q", "--squash", "squash")
        try git(repo, "commit", "-qm", "squashed")
        // Upstream deleted on the remote, unmerged.
        try addWorktree(repo, at: base + "/wt-gone", branch: "gone", file: "g.txt")
        try git(base + "/wt-gone", "push", "-q", "-u", "origin", "gone")
        try git(repo, "push", "-q", "origin", "--delete", "gone")
        try git(repo, "fetch", "-q", "--prune", "origin")
        // Active and unmerged.
        try addWorktree(repo, at: base + "/wt-active", branch: "active", file: "a.txt")
        try git(repo, "push", "-q", "origin", "main")
        try git(repo, "fetch", "-q", "origin")

        let merged = WorktreeGit.branchState(base + "/wt-merged", branch: "merged")
        #expect(merged.mergedInto == "origin/main")

        let squash = WorktreeGit.branchState(base + "/wt-squash", branch: "squash")
        #expect(squash.mergedInto == nil)
        #expect(squash.squashMergedInto == "origin/main")

        let gone = WorktreeGit.branchState(base + "/wt-gone", branch: "gone")
        #expect(gone.upstreamGone == "origin/gone")
        #expect(gone.mergedInto == nil && gone.squashMergedInto == nil)

        let active = WorktreeGit.branchState(base + "/wt-active", branch: "active")
        #expect(active == WorktreeBranchState(commitsAhead: 1))

        #expect(WorktreeGit.branchState(repo, branch: "main") == WorktreeBranchState(), "base branches report nothing")
        #expect(GitInspector.run(repo, ["log", "-p"]) != nil)
        #expect(GitInspector.run(repo, ["log", "-p"], maxOutputBytes: 10) == nil, "too much output: unknown, not a partial answer")
    }
}

@Suite struct SquashMergeCacheTests {
    @Test func verdictsSurviveAndAreUsed() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        try addWorktree(repo, at: base + "/wt", branch: "s", file: "s.txt")
        try git(repo, "merge", "-q", "--squash", "s")
        try git(repo, "commit", "-qm", "squashed")
        let file = base + "/cache.json"

        let cache = SquashMergeCache(path: file)
        #expect(WorktreeGit.branchState(base + "/wt", branch: "s", squashCache: cache).squashMergedInto == "main")
        cache.save()
        let head = try git(base + "/wt", "rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        let main = try git(repo, "rev-parse", "main").trimmingCharacters(in: .whitespacesAndNewlines)
        let reloaded = SquashMergeCache(path: file)
        #expect(reloaded.verdict(head: head, base: main) == true)

        // A cached verdict is trusted without running git log -p again.
        reloaded.store(false, head: head, base: main)
        #expect(WorktreeGit.branchState(base + "/wt", branch: "s", squashCache: reloaded).squashMergedInto == nil)
    }
}

@Suite struct SquashMergeUndeterminedTests {
    @Test func undeterminedVerdictIsNotCached() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        try addWorktree(repo, at: base + "/wt", branch: "s", file: "s.txt")
        let cache = SquashMergeCache(path: nil)
        let head = try git(base + "/wt", "rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        let main = try git(repo, "rev-parse", "main").trimmingCharacters(in: .whitespacesAndNewlines)

        let timedOut = WorktreeGit.branchState(base + "/wt", branch: "s", squashCache: cache, squashCheck: { _, _ in nil })
        #expect(timedOut.squashMergedInto == nil, "unknown counts as not merged for now")
        #expect(cache.verdict(head: head, base: main) == nil, "and is asked again next scan")

        let decided = WorktreeGit.branchState(base + "/wt", branch: "s", squashCache: cache, squashCheck: { _, _ in true })
        #expect(decided.squashMergedInto == "main")
        #expect(cache.verdict(head: head, base: main) == true)
    }

    @Test func pruneNeedsTheRepositorysMount() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        var info = stat()
        _ = stat(base, &info)
        #expect(WorktreeGit.isOnMountedVolume(base + "/gone/wt", repository: base, repositoryDevice: info.st_dev))
        #expect(!WorktreeGit.isOnMountedVolume("/Volumes/Drive/wt", repository: base, repositoryDevice: info.st_dev))
        #expect(WorktreeGit.mountPoint(of: "/") == "/")
        #expect(WorktreeGit.mountPoint(of: base) != nil)
    }
}

@Suite struct WorktreeStalenessTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func worktree(idle: Int, state: WorktreeBranchState = WorktreeBranchState(), dirty: Int = 0, detached: Bool = false,
                          locked: String? = nil, ignored: [String]? = []) -> WorktreeInfo {
        WorktreeInfo(
            path: "/r/wt", isMain: false, branch: detached ? nil : "f", head: "abc", isDetached: detached, locked: locked, isPrunable: false,
            isOutsideScanRoots: false, totalBytes: 2 * GB, artifactBytes: GB, artifactCount: 1,
            lastActivityAt: now.addingTimeInterval(-Double(idle) * day), uncommittedChanges: dirty, branchState: state,
            ignoredUserFiles: ignored
        )
    }

    @Test func finishedBranchesNeedAShortGraceOthersTheIdleSetting() {
        let squashed = WorktreeBranchState(squashMergedInto: "origin/main")
        #expect(!worktree(idle: 0, state: squashed).staleness(idleDays: 30, now: now).isStale, "just branched or just merged")
        let stale = worktree(idle: 3, state: squashed).staleness(idleDays: 30, now: now)
        #expect(stale.isStale && stale.reasons == [.squashMerged(into: "origin/main"), .idle(days: 3)])
        #expect(stale.text == "squash-merged into origin/main, idle 3d")
        #expect(!worktree(idle: 10).staleness(idleDays: 30, now: now).isStale)
        #expect(worktree(idle: 31).staleness(idleDays: 30, now: now).isStale)
        #expect(worktree(idle: 5, state: WorktreeBranchState(upstreamGone: "origin/x")).staleness(idleDays: 30, now: now).isStale)
    }

    @Test func removableWhenGitRemovesItWithoutForce() {
        let merged = WorktreeBranchState(mergedInto: "main")
        #expect(worktree(idle: 40, state: merged).isRemovable)
        #expect(worktree(idle: 40, state: WorktreeBranchState(upstreamGone: "origin/f")).isRemovable)
        #expect(!worktree(idle: 400).isRemovable, "idle only: build folders are cleaned, the worktree stays")
        #expect(!worktree(idle: 40, state: merged, dirty: 2).isRemovable)
        #expect(!worktree(idle: 40, state: merged, locked: "").isRemovable)
        #expect(!worktree(idle: 40, state: WorktreeBranchState(upstreamGone: "origin/f"), detached: true).isRemovable,
                "commits only reachable from a detached HEAD")
        #expect(worktree(idle: 40, state: merged, detached: true).isRemovable)
        #expect(worktree(idle: 40, state: merged, ignored: nil).isRemovable, "ignored files are only listed")
        #expect(worktree(idle: 40, state: merged, ignored: [".env.local", "data/", ".claude/"]).isRemovable,
                "anything inside the worktree folder may go")
    }

    @Test func unavailableWorktreesAreNeverStale() {
        let excluded = WorktreeInfo(
            path: "/r/wt", isMain: false, branch: "f", head: nil, isDetached: false, locked: nil, isPrunable: false,
            isOutsideScanRoots: false, totalBytes: 0, artifactBytes: 0, artifactCount: 0, lastActivityAt: nil,
            uncommittedChanges: nil, branchState: WorktreeBranchState(mergedInto: "main"), unavailableReason: "excluded"
        )
        #expect(!excluded.staleness(idleDays: 0, now: now).isStale && !excluded.isRemovable)
    }
}

@Suite struct WorktreeCleanupTests {
    @Test func staleArtifactsIncludeDirtyWorktreesRemovalNeedsClean() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base + "/projects")
        try addWorktree(repo, at: base + "/projects/wt-clean", branch: "clean", file: "a.txt")
        try addWorktree(repo, at: base + "/projects/wt-dirty", branch: "dirty", file: "b.txt")
        try addWorktree(repo, at: base + "/away/wt-out", branch: "out", file: "c.txt")
        for name in ["projects/wt-clean", "projects/wt-dirty", "away/wt-out"] {
            try write("\(base)/\(name)/node_modules/m.js", String(repeating: "z", count: 40_000))
        }
        try write(base + "/projects/wt-dirty/uncommitted.txt", "wip\n")
        try write(base + "/projects/repo/node_modules/m.js", "main\n")
        // Finished branches can be removed; `dirty` stays unmerged.
        try git(repo, "merge", "-q", "--no-edit", "clean")
        try git(repo, "merge", "-q", "--no-edit", "out")

        let report = analyze([base + "/projects"])
        // idleDays 0: every linked worktree counts as stale.
        let artifacts = WorktreeCleanup.staleArtifactCandidates(report, idleDays: 0)
        #expect(Set(artifacts.map(\.path)) == Set(["projects/wt-clean", "projects/wt-dirty", "away/wt-out"].map { scanned("\(base)/\($0)/node_modules") }),
                "dirty worktrees too; never the main checkout")
        #expect(artifacts.allSatisfy { $0.action == .deleteArtifact && $0.reason.hasPrefix("stale worktree") })

        let removals = WorktreeCleanup.removalCandidates(report, idleDays: 0)
        #expect(Set(removals.map(\.path)) == [scanned(base + "/projects/wt-clean"), scanned(base + "/away/wt-out")])
        #expect(WorktreeCleanup.staleArtifactCandidates(report, idleDays: 30).isEmpty, "active worktrees are left alone")

        // Build folders go first, then the worktree outside the roots is removed through git; its branch stays.
        let outcomes = Cleaner.execute(
            artifacts + removals.filter { $0.path.hasSuffix("wt-out") }, roots: report.cleanupRoots, mode: .delete,
            log: DeletionLog(path: base + "/deletions.log")
        )
        let errors = outcomes.compactMap(\.error)
        #expect(errors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: base + "/away/wt-out"))
        #expect(FileManager.default.fileExists(atPath: base + "/projects/wt-dirty/uncommitted.txt"))
        #expect(!FileManager.default.fileExists(atPath: base + "/projects/wt-dirty/node_modules"))
        #expect(try git(repo, "branch", "--list", "out").contains("out"))
    }

    @Test func ignoredFilesAreListedAndRemovedWithTheWorktree() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        try write(repo + "/.gitignore", "node_modules/\n.env.local\ndata/\n.DS_Store\n.claude/\n")
        try git(repo, "commit", "-qam", "ignore more")
        try addWorktree(repo, at: base + "/wt-env", branch: "env", file: "e.txt")
        try addWorktree(repo, at: base + "/wt-build", branch: "build", file: "b.txt")
        try git(repo, "merge", "-q", "--no-edit", "env")
        try git(repo, "merge", "-q", "--no-edit", "build")
        for name in ["wt-env", "wt-build"] { try write("\(base)/\(name)/node_modules/x/i.js", "x") }
        try write(base + "/wt-build/.DS_Store", "")
        try write(base + "/wt-env/.env.local", "SECRET=1\n")
        try write(base + "/wt-env/data/dev.sqlite", "db")
        try write(base + "/wt-env/.claude/settings.local.json", "{}")

        #expect(WorktreeGit.ignoredUserFiles(base + "/wt-build") == [], "build folders and Finder litter are not listed")
        #expect(Set(WorktreeGit.ignoredUserFiles(base + "/wt-env") ?? []) == [".env.local", "data/", ".claude/"])

        let report = analyze([base])
        let group = try #require(report.repositories?.first)
        let env = try #require(group.worktrees.first { $0.path.hasSuffix("wt-env") })
        #expect(env.isRemovable && env.manualRemovalBlocker == nil)
        #expect(Set(env.ignoredUserFiles ?? []) == [".env.local", "data/", ".claude/"], "listed for the review sheet")
        #expect(Set(WorktreeCleanup.removalCandidates(report, idleDays: 0).map(\.path)) == [scanned(base + "/wt-build"), scanned(base + "/wt-env")])

        // The review re-reads them: a file created after the scan is listed too.
        try write(base + "/wt-env/tools/data/cache.db", "")  // matches the ignored `data/`
        #expect(Set(WorktreeGit.ignoredUserFiles(base + "/wt-env") ?? []).contains("tools/data/"))
        #expect(!(env.ignoredUserFiles ?? []).contains("tools/data/"), "the scan's list is older")

        let candidate = CleanupCandidate(action: .removeWorktree, path: scanned(base + "/wt-env"), kind: nil, bytes: 0, hardlinkedBytes: 0,
                                         idleDays: nil, workspacePath: nil, mainRepositoryPath: repo, reason: "test")
        let outcome = Cleaner.execute([candidate], roots: report.cleanupRoots, mode: .delete, log: DeletionLog(path: base + "/log")).first
        #expect(outcome?.succeeded == true, "\(outcome?.error ?? "")")
        #expect(!FileManager.default.fileExists(atPath: base + "/wt-env"))
        let branches = try git(repo, "branch", "--list", "env")
        #expect(branches.contains("env"))
    }

    @Test func manualRemovalAllowsAnyCleanWorktree() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        try write(repo + "/.gitignore", "node_modules/\n.env.local\n")
        try git(repo, "commit", "-qam", "ignore env")
        try addWorktree(repo, at: base + "/wt-wip", branch: "wip", file: "w.txt")          // clean, unmerged
        try addWorktree(repo, at: base + "/wt-dirty", branch: "dirty", file: "d.txt")
        try addWorktree(repo, at: base + "/wt-env", branch: "env", file: "e.txt")
        try addWorktree(repo, at: base + "/wt-locked", branch: "locked", file: "l.txt")
        try addWorktree(repo, at: base + "/wt-modified", branch: "modified", file: "t.txt")
        try write(base + "/wt-modified/t.txt", "edited, not committed")  // tracked change
        try write(base + "/wt-wip/node_modules/m.js", "m")
        try write(base + "/wt-dirty/edit.txt", "wip")  // untracked file
        try write(base + "/wt-env/.env.local", "SECRET=1")
        try git(repo, "worktree", "lock", base + "/wt-locked")

        let report = analyze([base])
        let group = try #require(report.repositories?.first)
        func info(_ name: String) throws -> WorktreeInfo { try #require(group.worktrees.first { $0.path.hasSuffix(name) }) }
        #expect(try info("wt-wip").manualRemovalBlocker == nil)
        #expect(try !info("wt-wip").isRemovable, "not suggested automatically: the branch is not finished")
        #expect(try info("wt-dirty").manualRemovalBlocker == .uncommittedChanges(1))
        #expect(try info("wt-env").manualRemovalBlocker == nil, "an ignored .env.local does not block")
        #expect(try info("wt-locked").manualRemovalBlocker == .locked)
        #expect(group.worktrees[0].manualRemovalBlocker == .mainCheckout)

        let actions = WorktreeCleanup.manualActions(report)
        #expect(actions[scanned(base + "/wt-wip")]?.removal != nil)
        #expect(actions[scanned(base + "/wt-wip")]?.artifacts.map(\.path) == [scanned(base + "/wt-wip/node_modules")])
        #expect(actions[scanned(base + "/wt-dirty")]?.removal == nil && actions[scanned(base + "/wt-env")]?.removal != nil)
        #expect(actions[scanned(repo)] == nil, "never the main checkout")

        // The cleaner checks again from git and refuses everything but the clean unmerged worktree.
        func candidate(_ path: String) -> CleanupCandidate {
            CleanupCandidate(action: .removeWorktree, path: scanned(path), kind: nil, bytes: 0, hardlinkedBytes: 0,
                             idleDays: nil, workspacePath: nil, mainRepositoryPath: repo, reason: "test")
        }
        let names = ["wt-wip", "wt-dirty", "wt-env", "wt-locked", "wt-modified", "repo"]
        let candidates = names.map { candidate(base + "/" + $0) }  // spelled before anything is removed
        let outcomes = Cleaner.execute(candidates, roots: [base], mode: .delete, log: DeletionLog(path: base + "/log"))
        let byName = Dictionary(uniqueKeysWithValues: outcomes.map { (($0.candidate.path as NSString).lastPathComponent, $0) })
        #expect(byName["wt-wip"]?.succeeded == true)
        #expect(byName["wt-dirty"]?.error?.contains("uncommitted") == true)
        #expect(byName["wt-env"]?.succeeded == true)
        #expect(byName["wt-locked"]?.error == "locked")
        #expect(byName["wt-modified"]?.error?.contains("uncommitted") == true)
        #expect(byName["repo"]?.error == "main checkout")
        #expect(!FileManager.default.fileExists(atPath: base + "/wt-wip"))
        #expect(!FileManager.default.fileExists(atPath: base + "/wt-env"))
        for kept in ["/wt-dirty/edit.txt", "/wt-locked/l.txt", "/wt-modified/t.txt", "/repo/README"] {
            #expect(FileManager.default.fileExists(atPath: base + kept), "\(kept)")
        }
        let branches = try git(repo, "branch", "--list", "wip")
        #expect(branches.contains("wip"), "the unmerged branch and its commits stay")
    }

    @Test func pruneLeavesWorktreesOnUnmountedVolumesAlone() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        try addWorktree(repo, at: base + "/wt-gone", branch: "gone", file: "g.txt")
        try addWorktree(repo, at: base + "/wt-drive", branch: "drive", file: "d.txt")
        try addWorktree(repo, at: base + "/wt-locked", branch: "locked", file: "l.txt")
        try git(repo, "worktree", "lock", base + "/wt-locked")
        for name in ["wt-gone", "wt-drive", "wt-locked"] { try FileManager.default.removeItem(atPath: base + "/" + name) }
        // As if wt-drive lived on an external drive that is unplugged now.
        try "/Volumes/DiskCareTestDrive/wt-drive/.git\n".write(toFile: repo + "/.git/worktrees/wt-drive/gitdir", atomically: true, encoding: .utf8)

        #expect(WorktreeGit.prunableEntries(repository: repo).map { ScanOptions.normalize($0.worktreePath) } == [scanned(base + "/wt-gone")])
        let report = analyze([base])
        let group = try #require(report.repositories?.first)
        #expect(group.worktrees.first { $0.path.contains("wt-drive") }?.unavailableReason == "unreachable")
        #expect(group.worktrees.first { $0.path.contains("wt-drive") }?.isPrunable == false)

        let outcomes = Cleaner.execute(WorktreeCleanup.pruneCandidates(report), roots: [base], mode: .delete, log: DeletionLog(path: base + "/log"))
        #expect(outcomes.count == 1 && outcomes[0].succeeded)
        #expect(FileManager.default.fileExists(atPath: repo + "/.git/worktrees/wt-drive"), "kept for when the drive is back")
        #expect(FileManager.default.fileExists(atPath: repo + "/.git/worktrees/wt-locked"))
        #expect(!FileManager.default.fileExists(atPath: repo + "/.git/worktrees/wt-gone"))
    }

    @Test func pruneDropsEntriesOfMissingDirectories() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        try addWorktree(repo, at: base + "/wt", branch: "w", file: "w.txt")
        try FileManager.default.removeItem(atPath: base + "/wt")
        let candidates = WorktreeCleanup.pruneCandidates(analyze([base]))
        #expect(candidates.count == 1)
        let outcomes = Cleaner.execute(candidates, roots: [base], mode: .delete, log: DeletionLog(path: base + "/deletions.log"))
        #expect(outcomes.first?.succeeded == true)
        #expect(WorktreeGit.list(repo)?.count == 1)
    }
}

@Suite struct RepositoryFeedTests {
    private func temporaryDatabase() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-history-\(UUID().uuidString)/history.sqlite").path
    }

    private func checkout(_ path: String, main: Bool) -> WorktreeInfo {
        WorktreeInfo(path: path, isMain: main, branch: "b", head: nil, isDetached: false, locked: nil, isPrunable: false,
                     isOutsideScanRoots: false, totalBytes: GB, artifactBytes: GB / 2, artifactCount: 1, lastActivityAt: nil,
                     uncommittedChanges: 0, branchState: WorktreeBranchState())
    }

    private func scan(at date: Date, _ artifacts: [(String, Int64)], worktrees: [String]) -> ScanReport {
        func totals(_ bytes: Int64) -> Totals {
            var totals = Totals()
            totals.bytes = bytes
            return totals
        }
        var stats = ScanStats()
        stats.bytes = artifacts.reduce(0) { $0 + $1.1 } + 10 * GB
        var report = ScanReport(
            roots: ["/w"], scannedAt: date, stats: stats, gitDurationSeconds: 0,
            artifacts: artifacts.map { ArtifactEntry(path: $0.0, kind: .nodeModules, totals: totals($0.1), workspacePath: nil, projectLastChangeAt: nil) },
            workspaces: []
        )
        report.repositories = [RepositoryGroup(mainPath: "/w/app", worktrees: [checkout("/w/app", main: true)] + worktrees.map { checkout($0, main: false) })]
        return report
    }

    @Test func newWorktreesBecomeOneAbnormalRepositoryRowWithoutDoubleCounting() throws {
        let path = temporaryDatabase()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(at: now - 8 * day, [("/w/app/node_modules", GB), ("/w/other/node_modules", GB)], worktrees: ["/w/app/.wt/a"]), freeBytes: 100 * GB)
        // Two new worktrees, each with a node_modules below the list minimum: 3 × 0.9 GB.
        try store.record(report: scan(at: now - hour, [
            ("/w/app/node_modules", GB), ("/w/app/.wt/a/node_modules", 900_000_000), ("/w/app/.wt/b/node_modules", 900_000_000),
            ("/w/wt-c/node_modules", 900_000_000), ("/w/other/node_modules", 3 * GB),
        ], worktrees: ["/w/app/.wt/a", "/w/app/.wt/b", "/w/wt-c"]), freeBytes: 90 * GB)
        try store.record(sample: FreeSample(date: now - 8 * day, availableBytes: 100 * GB, importantBytes: 100 * GB))
        try store.record(sample: FreeSample(date: now - 0.5 * hour, availableBytes: 90 * GB, importantBytes: 90 * GB))

        let feed = try GrowthFeedBuilder.build(store, days: 7, now: now)
        let repository = try #require(feed.items.first { $0.kind == .repository })
        #expect(repository.id == "repo:/w/app")
        #expect(repository.delta == 2_700_000_000)
        #expect(repository.reason == .worktreesAdded(count: 2))
        #expect(repository.repository?.worktreesThen == 1 && repository.repository?.worktreesNow == 3)
        #expect(repository.repository?.children.count == 3)
        #expect(!feed.items.contains { $0.id.hasPrefix("artifact:/w/app/") || $0.id == "artifact:/w/wt-c/node_modules" },
                "grouped rows are not listed twice")
        #expect(feed.items.contains { $0.id == "artifact:/w/other/node_modules" })
        #expect(feed.grownBytes == 2_700_000_000 + 2 * GB, "grouping moves rows, sums stay")
        #expect(feed.isReconciled)

        #expect(repository.isAbnormal(at: .balanced), "2.7 GB of new worktrees ≥ the 2 GB new-item size")
        #expect(!repository.repository!.children.contains { $0.isAbnormal(at: .balanced) }, "no child is abnormal alone")
        let visible = feed.visible(at: .balanced)
        #expect(visible.shown.first?.id == "repo:/w/app")
    }

    @Test func liveWorktreeAlertJoinsItsRepository() throws {
        let path = temporaryDatabase()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        try addWorktree(repo, at: base + "/new-wt", branch: "n", file: "n.txt")

        let store = try HistoryStore(path: path)
        let now = Date()
        func report(at date: Date, worktrees: Int) -> ScanReport {
            var stats = ScanStats()
            stats.bytes = 5 * GB
            var report = ScanReport(roots: [base], scannedAt: date, stats: stats, gitDurationSeconds: 0, artifacts: [
                ArtifactEntry(path: repo + "/node_modules", kind: .nodeModules, totals: { var t = Totals(); t.bytes = GB; return t }(),
                              workspacePath: repo, projectLastChangeAt: nil),
            ], workspaces: [])
            report.repositories = [RepositoryGroup(mainPath: repo, worktrees: [checkout(repo, main: true)]
                + (0..<worktrees).map { checkout(base + "/old-\($0)", main: false) })]
            return report
        }
        try store.record(report: report(at: now - 8 * day, worktrees: 1), freeBytes: nil)
        try store.record(report: report(at: now - 2 * hour, worktrees: 1), freeBytes: nil)
        let event = WorktreeWatcher.Event(repository: repo, worktreePath: base + "/new-wt", worktreeCount: 2, bytes: 3 * GB, measuredAt: now - hour)
        try store.recordAlert(event.alert)
        // An artifact the growth watcher discovered inside the new worktree is part of the worktree's row.
        try store.recordAlert(GrowthWatcher.Alert(
            measurement: GrowthWatcher.Measurement(path: base + "/new-wt/node_modules", kind: .nodeModules, bytes: 2 * GB, previousBytes: 0,
                                                   baselineBytes: 0, measuredAt: now - hour),
            reason: .fastGrowth(bytes: 2 * GB, window: 3600)
        ))
        #expect(try store.recentAlerts(since: now - day).first?.reason == .worktreeAdded(count: 2))

        let feed = try GrowthFeedBuilder.build(store, days: 7, now: now)
        let repository = try #require(feed.items.first { $0.kind == .repository })
        #expect(repository.reason == .worktreesAdded(count: 1))
        #expect(repository.delta == 3 * GB)
        #expect(repository.repository?.children.map(\.kind) == [.worktree])
        #expect(feed.grownBytes == 3 * GB, "the discovered node_modules is not counted on top of the worktree")
    }
}

@Suite struct WorktreeWatcherTests {
    @Test func reportsANewWorktreeOnceItSettles() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        try addWorktree(repo, at: base + "/wt-1", branch: "one", file: "1.txt")

        var configuration = WorktreeWatcher.Configuration()
        configuration.settleSeconds = 0.05
        let events = LockedArray<WorktreeWatcher.Event?>(repeating: nil, count: 1)
        let sizes = LockedArray<Int64>(repeating: 0, count: 1)
        let watcher = WorktreeWatcher(repositories: [repo], configuration: configuration, measure: { _ in
            // Grows on the first measurement, then stays: settled at the second.
            let size = sizes[0] == 0 ? 4 * GB : sizes[0]
            sizes[0] = size
            return size
        }) { event in events[0] = event }
        #expect(WorktreeWatcher.linkedWorktrees(ofRepository: repo) == [base + "/wt-1"])

        try addWorktree(repo, at: base + "/wt-2", branch: "two", file: "2.txt")
        watcher.checkNow(repository: repo)
        for _ in 0..<100 where events[0] == nil { Thread.sleep(forTimeInterval: 0.02) }
        let event = try #require(events[0])
        #expect(event.worktreePath == base + "/wt-2")
        #expect(event.worktreeCount == 2)
        #expect(event.bytes == 4 * GB)
        #expect(event.alert.reason == .worktreeAdded(count: 2))
    }

    @Test func coveredRepositoriesListenToTheSharedStream() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        var configuration = WorktreeWatcher.Configuration()
        configuration.settleSeconds = 0.05
        let events = LockedArray<WorktreeWatcher.Event?>(repeating: nil, count: 1)
        let watcher = WorktreeWatcher(repositories: [repo], configuration: configuration, coveredPaths: [scanned(base)],
                                      measure: { _ in GB }) { event in events[0] = event }
        #expect(watcher.uncoveredGitDirectories.isEmpty, "no stream of its own")
        #expect(watcher.start())
        defer { watcher.stop() }

        try addWorktree(repo, at: base + "/wt-1", branch: "one", file: "1.txt")
        // What the growth watcher's stream reports for `git worktree add`, among the files it wrote.
        watcher.ingest(FSEventBatch(directories: [scanned(repo) + "/src", scanned(repo) + "/.git/worktrees/wt-1"], subtreesChanged: [],
                                    rootChanged: false, historyDone: false, lastEventID: 0))
        for _ in 0..<200 where events[0] == nil { Thread.sleep(forTimeInterval: 0.02) }
        #expect(events[0]?.worktreePath == base + "/wt-1")
    }

    @Test func findsTheRepositoriesABatchTouches() {
        let repos: Set<String> = ["/w/a", "/w/b", "/w/c", "/x/d"]
        let batch = FSEventBatch(
            directories: ["/w/a/.git", "/w/b/.git/worktrees/feature", "/w/c/.git/objects/ab", "/w/c/.github", "/w/a/src", "/w/e/.git"],
            subtreesChanged: ["/x"], rootChanged: false, historyDone: false, lastEventID: 0
        )
        #expect(WorktreeWatcher.repositoriesWithWorktreeChanges(in: batch, among: repos) == ["/w/a", "/w/b", "/x/d"],
                "objects and .github do not count; a dropped-events subtree covers the repositories below it")
    }

    @Test func sharesTheGrowthWatchersStream() async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base)
        let report = analyze([base])

        var worktreeConfiguration = WorktreeWatcher.Configuration()
        worktreeConfiguration.settleSeconds = 0.05
        let events = LockedArray<WorktreeWatcher.Event?>(repeating: nil, count: 1)
        var growthConfiguration = GrowthWatcher.Configuration()
        growthConfiguration.latency = 0.2
        let covered = GrowthWatcher.watchPaths(for: report, excludedPaths: [])
        #expect(covered == [scanned(repo)])
        let worktrees = WorktreeWatcher(repositories: [repo], configuration: worktreeConfiguration, coveredPaths: covered,
                                        measure: { _ in GB }) { event in events[0] = event }
        let growth = GrowthWatcher(report: report, configuration: growthConfiguration, onBatch: worktrees.ingest, onAlert: { _ in })
        #expect(worktrees.start() && growth.start())
        defer { growth.stop(); worktrees.stop() }
        try await Task.sleep(for: .milliseconds(300))

        try addWorktree(repo, at: base + "/wt-1", branch: "one", file: "1.txt")
        for _ in 0..<1000 where events[0] == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(events[0]?.worktreePath == base + "/wt-1")
    }
}

@Suite struct WorktreeDuplicationCheckTests {
    private func checkout(_ path: String, main: Bool = false) -> WorktreeInfo {
        WorktreeInfo(path: path, isMain: main, branch: nil, head: nil, isDetached: false, locked: nil, isPrunable: false,
                     isOutsideScanRoots: false, totalBytes: GB, artifactBytes: GB, artifactCount: 1, lastActivityAt: nil,
                     uncommittedChanges: 0, branchState: WorktreeBranchState())
    }

    private func artifact(_ path: String, _ kind: ArtifactKind, _ bytes: Int64) -> ArtifactEntry {
        var totals = Totals()
        totals.bytes = bytes
        return ArtifactEntry(path: path, kind: kind, totals: totals, workspacePath: nil, projectLastChangeAt: nil)
    }

    @Test func sameLockfileAcrossWorktreesIsDuplicated() {
        let checkouts = ["/r/app"] + (1...4).map { "/r/wt-\($0)" }
        var artifacts = checkouts.map { artifact($0 + "/node_modules", .nodeModules, GB) }
        artifacts += checkouts.prefix(3).map { artifact($0 + "/target", .cargoTarget, 3 * GB) }
        artifacts.append(artifact("/r/wt-4/web/node_modules", .nodeModules, GB))  // only once: not a duplicate
        var report = ScanReport(roots: ["/r"], scannedAt: Date(), stats: ScanStats(), gitDurationSeconds: 0, artifacts: artifacts, workspaces: [])
        report.repositories = [RepositoryGroup(mainPath: "/r/app", worktrees: [checkout("/r/app", main: true)] + checkouts.dropFirst().map { checkout($0) })]
        // wt-4 updated its dependencies: another lockfile.
        let files: [String: String] = Dictionary(uniqueKeysWithValues: checkouts.map { ($0 + "/package-lock.json", $0 == "/r/wt-4" ? "v2" : "v1") })

        let findings = WorktreeDuplicationCheck.findings(in: report) { files[$0].map { Data($0.utf8) } }
        let duplicates = findings.first?.duplicates ?? []
        #expect(duplicates.map(\.kind) == [.cargoTarget, .nodeModules])
        #expect(duplicates[0].copies == 3 && duplicates[0].duplicateBytes == 6 * GB)
        #expect(duplicates[1].copies == 4 && duplicates[1].duplicateBytes == 3 * GB && duplicates[1].lockfile == "package-lock.json")

        var fewer = report
        fewer.repositories = [RepositoryGroup(mainPath: "/r/app", worktrees: [checkout("/r/app", main: true)] + checkouts.dropFirst().prefix(3).map { checkout($0) })]
        #expect(WorktreeDuplicationCheck.findings(in: fewer) { files[$0].map { Data($0.utf8) } }.isEmpty, "3 worktrees are not flagged")
    }
}

/// Destructive git operations are never killed on a timeout; an interrupted removal is recovered on the next pass.
@Suite struct WorktreeRemovalLifecycleTests {
    @Test func destructiveGitOperationRunsToCompletionPastTheSlowThreshold() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let clock = ContinuousClock.now
        let error = WorktreeGit.runReportingError(base, ["-c", "alias.slow=!sleep 1.5 && touch finished", "slow"], slowAfter: 0.2)
        #expect(error == nil, "not stopped: it exited on its own, successfully")
        #expect(FileManager.default.fileExists(atPath: base + "/finished"), "the operation ran to its end")
        #expect(ContinuousClock.now - clock >= .seconds(1.5))
    }

    @Test func failedDestructiveOperationReportsGitsError() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base + "/projects")
        let error = WorktreeGit.remove(base + "/nowhere", repository: repo)
        #expect(error?.isEmpty == false)
    }

    /// DiskCare died while git was removing a worktree. Either git finished deleting the folder (the entry is
    /// prunable) or it did not (no `.git` file left: removal is refused and nothing more is deleted).
    @Test func interruptedRemovalIsRecoveredOnTheNextPass() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let repo = try makeRepository(in: base + "/projects")
        try addWorktree(repo, at: base + "/projects/wt-gone", branch: "gone", file: "a.txt")
        try addWorktree(repo, at: base + "/projects/wt-half", branch: "half", file: "b.txt")

        // Folder fully deleted, admin entry left behind.
        try FileManager.default.removeItem(atPath: base + "/projects/wt-gone")
        let entries = WorktreeGit.prunableEntries(repository: repo)
        #expect(entries.map { ($0.worktreePath as NSString).lastPathComponent } == ["wt-gone"])
        for entry in entries { #expect(WorktreeGit.prune(entry, repository: repo) == nil) }
        #expect(WorktreeGit.list(repo)?.contains { $0.path.hasSuffix("wt-gone") } == false)

        // Folder partly deleted: the `.git` file went first, a file remains.
        try FileManager.default.removeItem(atPath: base + "/projects/wt-half/.git")
        #expect(WorktreeGit.removalProblem(base + "/projects/wt-half", repository: repo) == "not a git worktree")
        #expect(FileManager.default.fileExists(atPath: base + "/projects/wt-half/b.txt"), "nothing more is deleted")
        #expect(WorktreeGit.prunableEntries(repository: repo).isEmpty, "a folder that still exists is never pruned")
    }
}
