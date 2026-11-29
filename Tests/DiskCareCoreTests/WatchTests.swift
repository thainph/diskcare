import Foundation
import Testing
@testable import DiskCareCore

/// Thread-safe accumulator for callback results.
private final class Collected<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    func append(_ item: T) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    var all: [T] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    /// Polls until `condition` holds or `timeout` elapses (FSEvents latency varies under load).
    func wait(timeout: TimeInterval, until condition: ([T]) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition(all) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition(all)
    }
}

private func makeTemporaryDirectory() throws -> String {
    // The unresolved /var/folders spelling also checks the /private/var → /var path mapping.
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-watch-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return ScanOptions.normalize(path)
}

private func write(_ path: String, bytes: Int) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(repeating: 0x61, count: bytes).write(to: URL(fileURLWithPath: path))
}

@Suite(.serialized) struct WatchTests {
    @Test func fsEventsReportsChangedDirectory() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)

        let batches = Collected<FSEventBatch>()
        let watcher = FSEventsWatcher(paths: [root], latency: 0.2) { batches.append($0) }
        #expect(watcher.start())
        defer { watcher.stop() }
        let startID = watcher.lastEventID

        // Give the stream a moment to attach before writing.
        try await Task.sleep(for: .milliseconds(300))
        try write(root + "/sub/file.bin", bytes: 4_096)

        let seen = await batches.wait(timeout: 20) { $0.contains { $0.directories.contains(root + "/sub") } }
        #expect(seen, "batches: \(batches.all.map(\.directories))")
        #expect(watcher.lastEventID > startID)
    }

    @Test func growthWatcherRemeasuresChangedArtifact() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/rust/Cargo.toml", bytes: 10)
        try write(root + "/rust/target/debug/a.bin", bytes: 100_000)
        try write(root + "/web/package.json", bytes: 10)
        try write(root + "/web/node_modules/x/index.js", bytes: 100_000)

        let report = await DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)
        let target = root + "/rust/target"
        #expect(report.artifacts.contains { $0.path == target })

        var configuration = GrowthWatcher.Configuration()
        configuration.latency = 0.2
        configuration.settleSeconds = 0.3
        configuration.windowGrowthBytes = 2_000_000
        configuration.sizeThresholdBytes = 1_000_000_000
        let measurements = Collected<GrowthWatcher.Measurement>()
        let alerts = Collected<GrowthWatcher.Alert>()
        let watcher = GrowthWatcher(
            report: report, configuration: configuration,
            onMeasure: { $0.forEach(measurements.append) }, onAlert: alerts.append
        )
        #expect(watcher.start())
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        try write(target + "/debug/big.bin", bytes: 5_000_000)

        let alerted = await alerts.wait(timeout: 20) { $0.contains { $0.measurement.path == target } }
        #expect(alerted, "measurements: \(measurements.all.map { ($0.path, $0.bytes) })")
        let alert = try #require(alerts.all.first { $0.measurement.path == target })
        #expect(alert.measurement.kind == .cargoTarget)
        #expect(alert.measurement.bytes >= 5_000_000)
        if case .fastGrowth(let bytes, _) = alert.reason { #expect(bytes >= 4_900_000) } else { Issue.record("unexpected \(alert.reason)") }
        // Untouched artifacts report no change (fseventsd may still deliver the fixture's own creation events).
        #expect(measurements.all.filter { $0.path.hasSuffix("node_modules") }.allSatisfy { $0.bytes == $0.previousBytes })
    }

    @Test func growthWatcherDiscoversNewArtifact() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/rust/Cargo.toml", bytes: 10)
        try write(root + "/rust/src/main.rs", bytes: 10)
        let report = await DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)
        #expect(report.artifacts.isEmpty)

        var configuration = GrowthWatcher.Configuration()
        configuration.latency = 0.2
        configuration.settleSeconds = 0.3
        configuration.windowGrowthBytes = 2_000_000
        let alerts = Collected<GrowthWatcher.Alert>()
        let watcher = GrowthWatcher(
            report: report, configuration: configuration, excludedPaths: [root + "/ignored"], onAlert: alerts.append
        )
        #expect(watcher.start())
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        // A fresh `target/` after the scan, plus a non-artifact change and an excluded artifact that must be ignored.
        try write(root + "/rust/target/release/deps/lib.rlib", bytes: 3_000_000)
        try write(root + "/rust/src/more.rs", bytes: 3_000_000)
        try write(root + "/ignored/package.json", bytes: 10)
        try write(root + "/ignored/node_modules/x/blob", bytes: 3_000_000)

        let alerted = await alerts.wait(timeout: 20) { !$0.isEmpty }
        #expect(alerted)
        try await Task.sleep(for: .seconds(1))
        #expect(alerts.all.map(\.measurement.path) == [root + "/rust/target"])
        #expect(alerts.all.first?.measurement.baselineBytes == 0)
        #expect(watcher.trackedCount == 1)
    }

    @Test func smallChangesInAnArtifactSkipTheFullWalk() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/rust/Cargo.toml", bytes: 10)
        try write(root + "/rust/target/debug/a.bin", bytes: 100_000)
        let report = await DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)
        let target = root + "/rust/target"

        var configuration = GrowthWatcher.Configuration()
        configuration.latency = 0.2
        configuration.settleSeconds = 0.3
        configuration.windowGrowthBytes = 2_000_000
        configuration.sizeThresholdBytes = 1_000_000_000
        let walks = Collected<String>()
        let alerts = Collected<GrowthWatcher.Alert>()
        let watcher = GrowthWatcher(report: report, configuration: configuration, measure: { path in
            walks.append(path)
            return GrowthWatcher.measure(path)
        }, onAlert: alerts.append)
        #expect(watcher.start())
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        // An incremental build rewrites a few small files: far from any threshold.
        try write(target + "/debug/incremental/a.o", bytes: 20_000)
        try write(target + "/debug/a.bin", bytes: 120_000)
        try await Task.sleep(for: .seconds(2))
        #expect(walks.all.isEmpty, "walked: \(walks.all)")

        // Then enough to alert: walked once, and the alert is about the real size.
        try write(target + "/debug/deps/big.rlib", bytes: 3_000_000)
        let alerted = await alerts.wait(timeout: 20) { !$0.isEmpty }
        #expect(alerted)
        #expect(walks.all == [target])
        #expect((alerts.all.first?.measurement.bytes ?? 0) >= 3_000_000)
    }

    @Test func foldersWithoutProjectsNeverReachTheWatcher() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/web/package.json", bytes: 10)
        try write(root + "/web/node_modules/x/index.js", bytes: 1_000)
        try write(root + "/.cache/tool/blob", bytes: 10)
        let report = await DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)

        var configuration = GrowthWatcher.Configuration()
        configuration.latency = 0.2
        let batches = Collected<FSEventBatch>()
        let watcher = GrowthWatcher(report: report, configuration: configuration, onBatch: batches.append, onAlert: { _ in })
        #expect(watcher.watchedPaths == [root + "/web"])
        #expect(watcher.start())
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        // Churn outside any project first (a tool cache, a dotfile in the root), then a project change.
        try write(root + "/.cache/tool/blob2", bytes: 100_000)
        try write(root + "/.zsh_history", bytes: 100)
        try await Task.sleep(for: .milliseconds(800))
        try write(root + "/web/node_modules/x/more.js", bytes: 1_000)

        let seen = await batches.wait(timeout: 20) { $0.contains { $0.directories.contains(root + "/web/node_modules/x") } }
        #expect(seen)
        let reported = batches.all.flatMap { $0.directories.union($0.subtreesChanged) }
        #expect(reported.allSatisfy { $0.hasPrefix(root + "/web") }, "reported: \(reported)")
    }

    @Test func replaysChangesMadeWhileStopped() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/rust/Cargo.toml", bytes: 10)
        try write(root + "/rust/target/debug/a.bin", bytes: 100_000)
        let report = await DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)
        let history = try HistoryStore(path: root + "-history.sqlite")
        defer { try? FileManager.default.removeItem(atPath: root + "-history.sqlite") }

        var configuration = GrowthWatcher.Configuration()
        configuration.latency = 0.2
        configuration.settleSeconds = 0.3
        configuration.windowGrowthBytes = 2_000_000
        let first = GrowthWatcher(report: report, configuration: configuration, history: history, onAlert: { _ in })
        #expect(first.start())
        try await Task.sleep(for: .milliseconds(300))
        first.stop()

        // The app is not running: a build fills `target/`.
        try write(root + "/rust/target/debug/big.bin", bytes: 5_000_000)
        try await Task.sleep(for: .milliseconds(500))

        let alerts = Collected<GrowthWatcher.Alert>()
        let second = GrowthWatcher(report: report, configuration: configuration, history: history, onAlert: alerts.append)
        #expect(second.start())
        defer { second.stop() }
        let alerted = await alerts.wait(timeout: 20) { $0.contains { $0.measurement.path == root + "/rust/target" } }
        #expect(alerted)
    }
}

@Suite struct GrowthBoundTests {
    /// The FSEvents batch for a subtree whose events were dropped.
    private func dropped(_ path: String) -> FSEventBatch {
        FSEventBatch(directories: [], subtreesChanged: [path], rootChanged: false, historyDone: false, lastEventID: 0)
    }

    @Test func droppedEventsWalkEvenWhenFreeSpaceIsOffset() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/rust/Cargo.toml", bytes: 10)
        try write(root + "/rust/target/debug/a.bin", bytes: 100_000)
        try write(root + "/elsewhere/old.iso", bytes: 4_000_000)
        let report = await DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)

        var configuration = GrowthWatcher.Configuration()
        configuration.settleSeconds = 0.05
        configuration.windowGrowthBytes = 2_000_000
        configuration.droppedEventsWalkInterval = 0.3
        let alerts = Collected<GrowthWatcher.Alert>()
        let watcher = GrowthWatcher(report: report, configuration: configuration, onAlert: alerts.append)

        // The artifact grows 3 MB while 4 MB are freed elsewhere: free space went up, the events were lost.
        try write(root + "/rust/target/debug/big.bin", bytes: 3_000_000)
        try FileManager.default.removeItem(atPath: root + "/elsewhere/old.iso")
        watcher.ingest(dropped(root))

        let alerted = await alerts.wait(timeout: 5) { !$0.isEmpty }
        #expect(alerted)
        #expect(alerts.all.first?.measurement.path == root + "/rust/target")
        #expect((alerts.all.first?.measurement.bytes ?? 0) >= 3_000_000)
    }

    @Test func droppedEventsWalkAnArtifactAtMostOncePerInterval() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/web/package.json", bytes: 10)
        try write(root + "/web/node_modules/x/index.js", bytes: 100_000)
        let report = await DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)

        var configuration = GrowthWatcher.Configuration()
        configuration.settleSeconds = 0.05
        configuration.droppedEventsWalkInterval = 1.5
        let walks = Collected<Date>()
        let watcher = GrowthWatcher(report: report, configuration: configuration, measure: { path in
            walks.append(Date())
            return GrowthWatcher.measure(path)
        }, onAlert: { _ in })

        // Right after the scan: waits for the interval since the scan, then one walk for both drops.
        watcher.ingest(dropped(root))
        watcher.ingest(dropped(root))
        _ = await walks.wait(timeout: 5) { !$0.isEmpty }
        try await Task.sleep(for: .milliseconds(200))
        #expect(walks.all.count == 1)
        #expect((walks.all.first?.timeIntervalSince(report.scannedAt) ?? 0) >= 1.4)

        // Another drop right after that walk: deferred again, not skipped.
        watcher.ingest(dropped(root))
        try await Task.sleep(for: .milliseconds(500))
        #expect(walks.all.count == 1)
        _ = await walks.wait(timeout: 5) { $0.count >= 2 }
        #expect(walks.all.count == 2)
    }

    @Test func newProjectInAFolderWithoutProjectsIsDiscovered() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/Code/web/package.json", bytes: 10)
        try write(root + "/Code/web/node_modules/x/index.js", bytes: 1_000)
        let report = await DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)

        var configuration = GrowthWatcher.Configuration()
        configuration.latency = 0.2
        configuration.discoveryLatency = 0.5
        configuration.settleSeconds = 0.3
        configuration.windowGrowthBytes = 2_000_000
        let alerts = Collected<GrowthWatcher.Alert>()
        let watcher = GrowthWatcher(report: report, configuration: configuration, onAlert: alerts.append)
        #expect(watcher.watchedPaths == [root + "/Code/web"])
        #expect(watcher.start())
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        // A first project under ~/Other, outside every watched folder.
        try write(root + "/Other/rust/Cargo.toml", bytes: 10)
        try write(root + "/Other/rust/target/release/app", bytes: 3_000_000)

        let alerted = await alerts.wait(timeout: 20) { $0.contains { $0.measurement.path == root + "/Other/rust/target" } }
        #expect(alerted, "alerts: \(alerts.all.map(\.measurement.path))")
        #expect(watcher.trackedCount == 2)
    }

    @Test func discoveryStreamLeavesWatchedFoldersToTheMainStream() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/Code/rust/Cargo.toml", bytes: 10)
        try write(root + "/Code/rust/target/debug/a.bin", bytes: 100_000)
        let report = await DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)
        var configuration = GrowthWatcher.Configuration()
        configuration.settleSeconds = 0.05
        configuration.windowGrowthBytes = 1
        let walks = Collected<String>()
        let watcher = GrowthWatcher(report: report, configuration: configuration, measure: { walks.append($0); return 0 }, onAlert: { _ in })
        #expect(watcher.watchedPaths == [root + "/Code/rust"])

        try write(root + "/Code/rust/target/debug/b.bin", bytes: 100_000)
        watcher.ingestDiscovery(FSEventBatch(directories: [root + "/Code/rust/target/debug", root + "/.cache/x"], subtreesChanged: [root],
                                             rootChanged: false, historyDone: false, lastEventID: 0))
        try await Task.sleep(for: .milliseconds(500))
        #expect(walks.all.isEmpty, "covered by the main stream")
    }

    @Test func countsOnlyTheFilesDirectlyInADirectory() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root + "/a.bin", bytes: 40_960)
        try write(root + "/sub/b.bin", bytes: 409_600)
        let bytes = GrowthWatcher.directFileBytes(root)
        #expect(bytes >= 40_960 && bytes < 409_600)
        #expect(GrowthWatcher.directFileBytes(root + "/missing") == 0)
    }
}

@Suite struct WatchPathTests {
    private func report(roots: [String], workspaces: [String], looseArtifacts: [String] = []) -> ScanReport {
        let entries = workspaces.map {
            WorkspaceEntry(path: $0, kind: .repository, mainRepositoryPath: nil, totals: Totals(), artifactBytes: 0, artifactCount: 0, lastSourceChangeAt: nil)
        }
        let artifacts = looseArtifacts.map { ArtifactEntry(path: $0, kind: .nodeModules, totals: Totals(), workspacePath: nil, projectLastChangeAt: nil) }
        return ScanReport(roots: roots, scannedAt: Date(), stats: ScanStats(), gitDurationSeconds: 0, artifacts: artifacts, workspaces: entries)
    }

    @Test func watchesTheFoldersHoldingProjectsNotAllOfHome() {
        let home = "/Users/u"
        let report = report(roots: [home], workspaces: [
            home + "/Workspace/a", home + "/Workspace/client/b", home + "/Tools/c", home + "/solo", home + "/.oh-my-zsh",
        ], looseArtifacts: [home + "/Sites/blog/node_modules"])
        #expect(GrowthWatcher.watchPaths(for: report, excludedPaths: [home + "/Library"]) == [
            home + "/.oh-my-zsh", home + "/Sites/blog", home + "/Tools", home + "/Workspace", home + "/solo",
        ], "parents of projects, nested ones merged, the project itself when its parent is home")
    }

    @Test func excludedAndExternalProjectsAreNotWatched() {
        let home = "/Users/u"
        let report = report(roots: [home, home + "/Documents/Code"], workspaces: [
            home + "/Documents/Code/app", home + "/Documents/Other/x", home + "/Big/proj", "/Volumes/ext/repo",
        ])
        let excluded: Set<String> = [home + "/Documents", home + "/Big"]
        #expect(GrowthWatcher.watchPaths(for: report, excludedPaths: excluded) == [home + "/Documents/Code/app"],
                "a privacy root below an excluded folder still counts; its parent is a root")
    }

    @Test func withoutProjectsTheRootsAreWatched() {
        #expect(GrowthWatcher.watchPaths(for: report(roots: ["/Users/u"], workspaces: []), excludedPaths: []) == ["/Users/u"])
    }
}

@Suite struct WatchExclusionTests {
    @Test func changesBelongToTheDeepestRoot() {
        let roots = ["/Users/u", "/Users/u/Documents/Code"]
        #expect(GrowthWatcher.deepestRoot(containing: "/Users/u/Documents/Code/app/node_modules", in: roots) == "/Users/u/Documents/Code",
                "walking up from a privacy root must not reach the excluded ~/Documents")
        #expect(GrowthWatcher.deepestRoot(containing: "/Users/u/Workspace/app", in: roots) == "/Users/u")
        #expect(GrowthWatcher.deepestRoot(containing: "/Volumes/x", in: roots) == nil)
    }

    @Test func homeWatcherExcludesTheBusiestFoldersFirst() {
        let home = "/Users/u"
        let excluded: Set<String> = Set(["Library", ".Trash", "OrbStack", "Pictures", "Movies", "Music", ".cache", ".npm", ".cargo/registry", "Documents", "Library/Caches"]
            .map { home + "/" + $0 })
        let ordered = FSEventsWatcher.exclusions(from: GrowthWatcher.exclusionOrder(excluded), under: [home])
        #expect(ordered.count == FSEventsWatcher.maxExclusionPaths)
        #expect(Array(ordered.prefix(6)) == ["Library", ".Trash", "OrbStack", "Pictures", "Movies", "Music"].map { home + "/" + $0 })
        #expect(!ordered.contains(home + "/Library/Caches"), "nested in ~/Library already")
        #expect(FSEventsWatcher.exclusions(from: ["/elsewhere/x", home], under: [home]).isEmpty, "outside or equal to the root")
        #expect(FSEventsWatcher.exclusions(from: [home + "/Documents", home + "/Library"], under: [home, home + "/Documents/Code"])
                == [home + "/Library"], "never the parent of another watched root")
    }
}
