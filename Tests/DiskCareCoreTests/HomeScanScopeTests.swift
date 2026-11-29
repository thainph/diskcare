import Foundation
import Testing
@testable import DiskCareCore

@Suite struct HomeScanScopeTests {
    private let fm = FileManager.default

    private func makeHome() -> String {
        ScanOptions.normalize(fm.temporaryDirectory.appendingPathComponent("diskcare-home-\(UUID().uuidString)").path)
    }

    private func write(_ path: String, bytes: Int = 1_000) throws {
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: bytes).write(to: URL(fileURLWithPath: path))
    }

    @Test func excludesLibraryTrashMediaCachesAndUserFolders() {
        let home = "/Users/me"
        let scope = HomeScanScope(
            home: home, userExcluded: ["~/data/../data", "/Volumes/x"], cachePaths: [home + "/.cache", "/opt/cache", home + "/Library/Caches"],
            fullDiskAccess: false
        )
        let excluded = scope.excludedPaths
        for name in ["Library", ".Trash", "OrbStack", "Pictures", "Movies", "Music", "Desktop", "Documents", "Downloads", ".cache"] {
            #expect(excluded.contains(home + "/" + name), "\(name)")
        }
        #expect(excluded.contains(NSHomeDirectory() + "/data"), "user exclusions are normalized")
        #expect(excluded.contains("/Volumes/x"))
        #expect(!excluded.contains("/opt/cache"), "caches outside home do not matter")
        #expect(scope.roots == [home])

        let granted = HomeScanScope(home: home, cachePaths: [], fullDiskAccess: true)
        #expect(!granted.excludedPaths.contains(home + "/Downloads"), "privacy folders are read with Full Disk Access")
        #expect(granted.excludedPaths.contains(home + "/Pictures"), "media folders never")
    }

    @Test func findsProjectsAnywhereInHomeButNotInSkippedFolders() throws {
        let home = makeHome()
        defer { try? fm.removeItem(atPath: home) }
        try write(home + "/yahagi-c-worktrees/feature-a/.git")  // a linked worktree (`.git` file)
        try write(home + "/yahagi-c-worktrees/feature-a/package.json")
        try write(home + "/yahagi-c-worktrees/feature-a/node_modules/x/index.js", bytes: 50_000)
        try write(home + "/Downloads/tool-extracted/package.json")
        try write(home + "/Downloads/tool-extracted/node_modules/y/index.js", bytes: 20_000)
        try write(home + "/Library/Application Support/app/node_modules/z/index.js", bytes: 70_000)
        try write(home + "/.cache/pkg/node_modules/w/index.js", bytes: 70_000)
        try write(home + "/big-data/project/package.json")
        try write(home + "/big-data/project/node_modules/v/index.js", bytes: 70_000)
        try write(home + "/notes.txt", bytes: 3_000)

        let scope = HomeScanScope(home: home, userExcluded: [home + "/big-data"], cachePaths: [home + "/.cache/pkg"], fullDiskAccess: true)
        let tree = FileSystemScanner.scan(scope.scanOptions())
        let report = DiskAnalyzer.report(from: tree, inspectGit: false, home: home)
        #expect(Set(report.artifacts.map(\.path)) == [
            home + "/yahagi-c-worktrees/feature-a/node_modules", home + "/Downloads/tool-extracted/node_modules",
        ])
        #expect(report.workspaces.map(\.path) == [home + "/yahagi-c-worktrees/feature-a"])
        #expect(report.stats.bytes < 200_000, "Library, caches and exclusions are not read")

        let blind = HomeScanScope(home: home, cachePaths: [], fullDiskAccess: false)
        let withoutAccess = DiskAnalyzer.report(from: FileSystemScanner.scan(blind.scanOptions()), inspectGit: false, home: home)
        #expect(!withoutAccess.artifacts.contains { $0.path.hasPrefix(home + "/Downloads/") }, "no permission prompt without Full Disk Access")
    }

    @Test func pluginRepositoriesInToolFoldersAreNotProjects() throws {
        let home = makeHome()
        defer { try? fm.removeItem(atPath: home) }
        for plugin in [".local/share/nvim/lazy/telescope", ".oh-my-zsh/custom/plugins/zsh-x", ".vim/plugged/coc"] {
            try write("\(home)/\(plugin)/.git/HEAD")
            try write("\(home)/\(plugin)/package.json")
            try write("\(home)/\(plugin)/node_modules/dep/index.js", bytes: 20_000)
        }
        // A submodule plugin (`.git` file into the parent's modules): not a worktree either.
        try fm.createDirectory(atPath: home + "/.vim/pack/start/fzf", withIntermediateDirectories: true)
        try "gitdir: \(home)/.vim/.git/modules/fzf\n".write(toFile: home + "/.vim/pack/start/fzf/.git", atomically: true, encoding: .utf8)
        try write(home + "/.vim/pack/start/fzf/package.json")
        try write(home + "/.vim/pack/start/fzf/node_modules/d/i.js", bytes: 20_000)
        // An agent's worktree folder: a real project.
        try write(home + "/.codex/worktrees/abc/app/.git/HEAD")
        try write(home + "/.codex/worktrees/abc/app/package.json")
        try write(home + "/.codex/worktrees/abc/app/node_modules/dep/index.js", bytes: 20_000)
        // A linked worktree anywhere in a tool folder: also a project.
        try fm.createDirectory(atPath: home + "/.agents/wt", withIntermediateDirectories: true)
        try "gitdir: \(home)/Workspace/repo/.git/worktrees/wt\n".write(toFile: home + "/.agents/wt/.git", atomically: true, encoding: .utf8)
        try write(home + "/.agents/wt/package.json")
        try write(home + "/.agents/wt/node_modules/dep/index.js", bytes: 20_000)

        let tree = FileSystemScanner.scan(HomeScanScope(home: home, cachePaths: [], fullDiskAccess: true).scanOptions())
        let report = DiskAnalyzer.report(from: tree, inspectGit: false, home: home)
        #expect(Set(report.workspaces.map(\.path)) == [home + "/.codex/worktrees/abc/app", home + "/.agents/wt"])
        #expect(Set(report.artifacts.map(\.path)) == [home + "/.codex/worktrees/abc/app/node_modules", home + "/.agents/wt/node_modules"])
    }

    @Test func dotfilesRepositoryAtHomeIsNotAProject() throws {
        let home = makeHome()
        defer { try? fm.removeItem(atPath: home) }
        try write(home + "/.git/HEAD")
        try write(home + "/Workspace/app/.git/HEAD")
        let tree = FileSystemScanner.scan(HomeScanScope(home: home, cachePaths: [], fullDiskAccess: true).scanOptions())
        let report = DiskAnalyzer.report(from: tree, inspectGit: false, home: home)
        #expect(report.workspaces.map(\.path) == [home + "/Workspace/app"])
    }

    @Test func gitStatusOnlyWhereThereIsSomethingToClean() {
        func workspace(_ path: String, _ kind: WorkspaceKind, artifacts: Int, main: String? = nil) -> WorkspaceEntry {
            WorkspaceEntry(path: path, kind: kind, mainRepositoryPath: main, totals: Totals(), artifactBytes: Int64(artifacts) * 1_000,
                           artifactCount: artifacts, lastSourceChangeAt: nil)
        }
        let workspaces = [
            workspace("/h/.oh-my-zsh", .repository, artifacts: 0),
            workspace("/h/app", .repository, artifacts: 2),
            workspace("/h/lib", .repository, artifacts: 0),
            workspace("/h/wt/feature", .worktree, artifacts: 0, main: "/h/lib"),
        ]
        #expect(DiskAnalyzer.gitCandidates(workspaces) == [1, 2, 3])
    }

    @Test func oldRootsInPrivacyFoldersStayWhereReadable() {
        let home = "/Users/me"
        let old = ["/Users/me/Workspace", "/Users/me/Documents/Code", "/Users/me/Desktop/demo", "/Volumes/X"]
        #expect(HomeScanScope.rootsInPrivacyFolders(old, home: home) == ["/Users/me/Documents/Code", "/Users/me/Desktop/demo"])
        let scope = HomeScanScope(home: home, cachePaths: [], fullDiskAccess: false, privacyRoots: old,
                                  isReadable: { $0.hasSuffix("/Code") })
        #expect(scope.roots == [home, "/Users/me/Documents/Code"])
        #expect(scope.unreadablePrivacyRoots == ["/Users/me/Desktop/demo"])
        #expect(scope.excludedPaths.contains(home + "/Documents"), "the rest of Documents stays skipped")
        let granted = HomeScanScope(home: home, cachePaths: [], fullDiskAccess: true, privacyRoots: old, isReadable: { _ in true })
        #expect(granted.roots == [home] && granted.unreadablePrivacyRoots.isEmpty, "home covers them with Full Disk Access")
    }

    @Test func migrationKeepsOnlyRootsOutsideHome() {
        let roots = ["/Users/me/Workspace", "/Users/me/Tools/", "/Users/me", "/Volumes/Code", "/Volumes/Code", "/Users/meta"]
        #expect(HomeScanScope.rootsOutsideHome(roots, home: "/Users/me") == ["/Volumes/Code", "/Users/meta"])
    }

    @Test func projectBytesCountsOutermostWorkspacesAndLooseArtifacts() {
        func totals(_ bytes: Int64) -> Totals {
            var totals = Totals()
            totals.bytes = bytes
            return totals
        }
        func workspace(_ path: String, _ bytes: Int64) -> WorkspaceEntry {
            WorkspaceEntry(path: path, kind: .repository, mainRepositoryPath: nil, totals: totals(bytes), artifactBytes: 0, artifactCount: 0,
                           lastSourceChangeAt: nil)
        }
        var stats = ScanStats()
        stats.bytes = 1_000
        let report = ScanReport(
            roots: ["/h"], scannedAt: Date(), stats: stats, gitDurationSeconds: 0,
            artifacts: [
                ArtifactEntry(path: "/h/app/node_modules", kind: .nodeModules, totals: totals(50), workspacePath: "/h/app", projectLastChangeAt: nil),
                ArtifactEntry(path: "/h/Downloads/x/node_modules", kind: .nodeModules, totals: totals(30), workspacePath: nil, projectLastChangeAt: nil),
            ],
            workspaces: [workspace("/h/app", 200), workspace("/h/app/.wt/a", 80), workspace("/h/app-b", 100)]
        )
        #expect(report.projectBytes == 330, "nested worktree is inside /h/app; /h/app-b is not")
    }

    @Test func explorerReadsOnlyWhatAHomeScanSkipped() throws {
        let home = makeHome()
        defer { try? fm.removeItem(atPath: home) }
        try write(home + "/Workspace/app/big", bytes: 400_000)     // project scan
        try write(home + "/loose.iso", bytes: 400_000)              // project scan (file in home)
        try write(home + "/Library/Application Support/x/blob", bytes: 300_000)
        try write(home + "/Pictures/photos/raw", bytes: 200_000)
        let scope = HomeScanScope(home: home, cachePaths: [], fullDiskAccess: true)
        let explanation = DiskExplorer.explore(DiskExplorer.Options(
            home: home, scanRoots: scope.roots, scanExcluded: scope.excludedPaths, fullDiskAccess: true, minimumBytes: 100_000,
            measureOutsideHome: false, countSnapshots: false
        ))
        #expect(Set(explanation.unexplained.map(\.path)) == [home + "/Library/Application Support", home + "/Pictures/photos"])
        #expect(explanation.exploredBytes >= 500_000 && explanation.exploredBytes < 700_000, "Workspace and loose files are not counted twice")
    }

    @Test func firstHomeScanAfterFolderScansIsNotGrowth() throws {
        let directory = fm.temporaryDirectory.appendingPathComponent("diskcare-history-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: directory) }
        let store = try HistoryStore(path: directory + "/history.sqlite")
        let now = Date()
        func report(_ roots: [String], at date: Date, _ artifacts: [(String, Int64)]) -> ScanReport {
            var stats = ScanStats()
            stats.bytes = artifacts.reduce(0) { $0 + $1.1 } + 1_000_000_000
            return ScanReport(
                roots: roots, scannedAt: date, stats: stats, gitDurationSeconds: 0,
                artifacts: artifacts.map {
                    var totals = Totals()
                    totals.bytes = $0.1
                    return ArtifactEntry(path: $0.0, kind: .nodeModules, totals: totals, workspacePath: nil, projectLastChangeAt: nil)
                },
                workspaces: []
            )
        }
        let gb: Int64 = 1_000_000_000
        try store.record(report: report(["/h/Workspace", "/h/Tools"], at: now - 3 * 86_400, [("/h/Workspace/a/node_modules", 2 * gb)]), freeBytes: 100 * gb)
        try store.record(report: report(["/h"], at: now - 3_600, [
            ("/h/Workspace/a/node_modules", 2 * gb), ("/h/yahagi-c-worktrees/b/node_modules", 5 * gb), ("/h/Downloads/x/node_modules", 3 * gb),
        ]), freeBytes: 100 * gb)
        let feed = try GrowthFeedBuilder.build(store, days: 7, now: now)
        #expect(!feed.items.contains { $0.category == .projects }, "folders the old roots did not cover are not new")

        try store.record(report: report(["/h"], at: now - 60, [
            ("/h/Workspace/a/node_modules", 2 * gb), ("/h/yahagi-c-worktrees/b/node_modules", 6 * gb), ("/h/Downloads/x/node_modules", 3 * gb),
        ]), freeBytes: 99 * gb)
        let next = try GrowthFeedBuilder.build(store, days: 7, now: now)
        #expect(next.items.filter { $0.category == .projects && $0.kind == .artifact }.map(\.path) == ["/h/yahagi-c-worktrees/b/node_modules"],
                "home scans compare with each other")
    }

    @Test func forgettingExplorationsDropsOnlyThatSource() throws {
        let directory = fm.temporaryDirectory.appendingPathComponent("diskcare-history-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: directory) }
        let store = try HistoryStore(path: directory + "/history.sqlite")
        let now = Date()
        try store.record(objects: [TrackedObjectSize(id: "/h/Downloads", title: "Downloads", path: "/h/Downloads", bytes: 9)], source: .home,
                         totalBytes: 10, at: now - 60)
        try store.record(objects: [], source: .docker, totalBytes: 5, at: now - 60)
        try store.forgetObjectScans(.home)
        #expect(try store.objectScans(.home).isEmpty)
        #expect(try store.objectScans(.docker).count == 1)
    }
}

@Suite struct HomeToolFolderTests {
    private let fm = FileManager.default

    private func write(_ path: String, bytes: Int = 1_000) throws {
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: bytes).write(to: URL(fileURLWithPath: path))
    }

    @Test func toolInstallsInHiddenHomeFoldersAreNotProjects() throws {
        let home = ScanOptions.normalize(fm.temporaryDirectory.appendingPathComponent("diskcare-home-\(UUID().uuidString)").path)
        defer { try? fm.removeItem(atPath: home) }
        try write(home + "/.nvm/.git/HEAD")                                                // nvm is a git checkout
        try write(home + "/.nvm/versions/node/v22/lib/node_modules/npm/index.js", bytes: 40_000)
        try write(home + "/.vscode/extensions/ext/package.json")
        try write(home + "/.vscode/extensions/ext/dist/extension.js", bytes: 40_000)
        try write(home + "/.codex/worktrees/1a/app/.git")                                  // a worktree inside a tool folder
        try write(home + "/.codex/worktrees/1a/app/package.json")
        try write(home + "/.codex/worktrees/1a/app/node_modules/x/index.js", bytes: 40_000)
        let tree = FileSystemScanner.scan(HomeScanScope(home: home, cachePaths: [], fullDiskAccess: true).scanOptions())
        let report = DiskAnalyzer.report(from: tree, inspectGit: false, home: home)
        #expect(report.artifacts.map(\.path) == [home + "/.codex/worktrees/1a/app/node_modules"])
        #expect(report.workspaces.map(\.path) == [home + "/.codex/worktrees/1a/app"])
    }
}
