import Foundation
import Testing
@testable import DiskCareCore

private let GB: Int64 = 1_000_000_000

private func totals(_ bytes: Int64) -> Totals {
    var totals = Totals()
    totals.bytes = bytes
    return totals
}

/// Ids in the order a cleaner reported them, starts and finishes interleaved.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) { lock.withLock { events.append(event) } }
    var all: [String] { lock.withLock { events } }
}

@Suite struct CleanupControlTests {
    private func makeArtifacts(_ count: Int) throws -> (base: String, candidates: [CleanupCandidate]) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-progress-\(UUID().uuidString)").path
        var candidates: [CleanupCandidate] = []
        for index in 0..<count {
            let path = "\(base)/p\(index)/node_modules"
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 1_000).write(to: URL(fileURLWithPath: path + "/x.js"))
            candidates.append(CleanupCandidate(action: .deleteArtifact, path: path, kind: .nodeModules, bytes: 1_000, hardlinkedBytes: 0,
                                               idleDays: nil, workspacePath: nil, mainRepositoryPath: nil, reason: "test"))
        }
        return (base, candidates)
    }

    @Test func everyItemStartsBeforeItFinishes() throws {
        let (base, candidates) = try makeArtifacts(6)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let log = EventLog()
        let control = CleanupControl { log.append("start:" + $0) }
        let outcomes = Cleaner.execute(candidates, roots: [base], mode: .delete, log: DeletionLog(path: base + "/log"), control: control) {
            log.append("done:" + $0.candidate.path)
        }
        #expect(outcomes.count == 6 && outcomes.allSatisfy(\.succeeded))
        let events = log.all
        for candidate in candidates {
            let start = try #require(events.firstIndex(of: "start:" + candidate.path))
            let done = try #require(events.firstIndex(of: "done:" + candidate.path))
            #expect(start < done)
        }
    }

    @Test func cancellingSkipsWhatHasNotStarted() throws {
        let (base, candidates) = try makeArtifacts(40)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let started = EventLog()
        let control = CleanupControl { started.append($0) }
        // Stop as soon as the first item is done: items already running finish, the rest are skipped.
        let outcomes = Cleaner.execute(candidates, roots: [base], mode: .delete, log: DeletionLog(path: base + "/log"), control: control) { _ in
            control.cancel()
        }
        #expect(!outcomes.isEmpty && outcomes.count < candidates.count)
        #expect(outcomes.count == started.all.count, "every started item has an outcome, nothing else")
        let skipped = candidates.filter { candidate in !outcomes.contains { $0.candidate.path == candidate.path } }
        #expect(skipped.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "skipped folders are untouched")
    }

    @Test func cancelledBeforeStartDoesNothing() throws {
        let (base, candidates) = try makeArtifacts(3)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let control = CleanupControl()
        control.cancel()
        #expect(Cleaner.execute(candidates, roots: [base], mode: .delete, log: DeletionLog(path: base + "/log"), control: control).isEmpty)
        #expect(CacheCleaner.clean([], control: control).outcomes.isEmpty)
        #expect(candidates.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }
}

@Suite struct ApplyingCleanupTests {
    private func checkout(_ path: String, main: Bool, total: Int64, builds: Int64) -> WorktreeInfo {
        WorktreeInfo(path: path, isMain: main, branch: "b", head: nil, isDetached: false, locked: nil, isPrunable: false,
                     isOutsideScanRoots: false, totalBytes: total, artifactBytes: builds, artifactCount: builds > 0 ? 1 : 0,
                     lastActivityAt: nil, uncommittedChanges: 0, branchState: WorktreeBranchState())
    }

    private func outcome(_ action: CleanupAction, _ path: String, main: String? = nil, ok: Bool = true) -> CleanupOutcome {
        CleanupOutcome(candidate: CleanupCandidate(action: action, path: path, kind: nil, bytes: 0, hardlinkedBytes: 0, idleDays: nil,
                                                   workspacePath: nil, mainRepositoryPath: main, reason: ""), succeeded: ok, error: ok ? nil : "x")
    }

    @Test func removedBuildsAndWorktreesLeaveTheReport() {
        var stats = ScanStats()
        stats.bytes = 100 * GB
        var report = ScanReport(
            roots: ["/h"], scannedAt: Date(), stats: stats, gitDurationSeconds: 0,
            artifacts: [
                ArtifactEntry(path: "/h/app/node_modules", kind: .nodeModules, totals: totals(3 * GB), workspacePath: "/h/app", projectLastChangeAt: nil),
                ArtifactEntry(path: "/h/app/target", kind: .cargoTarget, totals: totals(2 * GB), workspacePath: "/h/app", projectLastChangeAt: nil),
                ArtifactEntry(path: "/h/wt/node_modules", kind: .nodeModules, totals: totals(4 * GB), workspacePath: "/h/wt", projectLastChangeAt: nil),
            ],
            workspaces: [
                WorkspaceEntry(path: "/h/app", kind: .repository, mainRepositoryPath: nil, totals: totals(10 * GB), artifactBytes: 5 * GB,
                               artifactCount: 2, lastSourceChangeAt: nil),
                WorkspaceEntry(path: "/h/wt", kind: .worktree, mainRepositoryPath: "/h/app", totals: totals(6 * GB), artifactBytes: 4 * GB,
                               artifactCount: 1, lastSourceChangeAt: nil),
            ]
        )
        report.repositories = [RepositoryGroup(mainPath: "/h/app", worktrees: [
            checkout("/h/app", main: true, total: 10 * GB, builds: 5 * GB), checkout("/h/wt", main: false, total: 6 * GB, builds: 4 * GB),
        ])]

        let cleaned = report.applyingCleanup([
            outcome(.deleteArtifact, "/h/app/node_modules"),
            outcome(.deleteArtifact, "/h/app/target", ok: false),
            outcome(.removeWorktree, "/h/wt", main: "/h/app"),
        ])
        #expect(cleaned.artifacts.map(\.path) == ["/h/app/target"], "failed ones stay")
        #expect(cleaned.workspaces.map(\.path) == ["/h/app"])
        #expect(cleaned.workspaces[0].totals.bytes == 7 * GB && cleaned.workspaces[0].artifactBytes == 2 * GB)
        #expect(cleaned.stats.bytes == 100 * GB - 3 * GB - 6 * GB)
        #expect(cleaned.repositories?.isEmpty == true, "no linked worktree left")
        #expect(cleaned.scannedAt == report.scannedAt)
        #expect(report.applyingCleanup([outcome(.deleteArtifact, "/h/app/node_modules", ok: false)]).artifacts.count == 3)
    }
}

@Suite struct CacheMergeTests {
    private func entry(_ id: String, _ bytes: Int64) -> CacheEntry {
        CacheEntry(id: id, title: id, category: .build, safety: .safe, paths: ["/c/\(id)"], bytes: bytes, hardlinkedBytes: 0, files: 1,
                   lastModifiedAt: nil, method: .deleteContents, command: nil, nativeCommand: nil, fallback: .deleteContents, note: nil, items: [])
    }

    @Test func measuredEntriesComeFromTheFreshScan() {
        let old = CacheReport(scannedAt: Date(timeIntervalSince1970: 0), durationSeconds: 1, entries: [entry("npm", GB), entry("pip", 2 * GB), entry("brew", 3 * GB)])
        let fresh = CacheReport(scannedAt: Date(), durationSeconds: 0.1, entries: [entry("npm", 10)])
        let merged = old.merging(fresh, measured: ["npm", "pip"])
        #expect(merged.entries.map(\.id) == ["brew", "npm"], "pip was emptied, brew was not measured")
        #expect(merged.entry(id: "npm")?.bytes == 10)
        #expect(merged.scannedAt == fresh.scannedAt)
    }
}
