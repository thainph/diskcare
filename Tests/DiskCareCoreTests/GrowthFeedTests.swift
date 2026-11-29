import Foundation
import Testing
@testable import DiskCareCore

private func temporaryDatabase() -> String {
    FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-history-\(UUID().uuidString)/history.sqlite").path
}

private func removeDatabase(_ path: String) {
    try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
}

private let GB: Int64 = 1_000_000_000
private let MB: Int64 = 1_000_000
private let hour: TimeInterval = 3600
private let day: TimeInterval = 86_400

private func scan(roots: [String] = ["/w"], at date: Date, scanned: Int64? = nil, _ artifacts: [(String, ArtifactKind, Int64)]) -> ScanReport {
    func totals(_ bytes: Int64) -> Totals {
        var totals = Totals()
        totals.bytes = bytes
        return totals
    }
    var stats = ScanStats()
    stats.bytes = scanned ?? artifacts.reduce(0) { $0 + $1.2 }
    return ScanReport(
        roots: roots, scannedAt: date, stats: stats, gitDurationSeconds: 0,
        artifacts: artifacts.map { ArtifactEntry(path: $0.0, kind: $0.1, totals: totals($0.2), workspacePath: nil, projectLastChangeAt: nil) },
        workspaces: []
    )
}

private func cacheEntry(_ id: String, _ bytes: Int64, items: [CacheItem] = [], safety: CacheSafety = .regenerable) -> CacheEntry {
    CacheEntry(
        id: id, title: id.capitalized, category: .build, safety: safety, paths: ["/c/\(id)"], bytes: bytes,
        hardlinkedBytes: 0, files: 1, lastModifiedAt: nil, method: .deleteContents, command: nil, nativeCommand: nil,
        fallback: .deleteContents, note: nil, items: items
    )
}

private func caches(at date: Date, _ entries: [CacheEntry]) -> CacheReport {
    CacheReport(scannedAt: date, durationSeconds: 0, entries: entries)
}

private func caches(at date: Date, _ sizes: [(String, Int64)]) -> CacheReport {
    caches(at: date, sizes.map { cacheEntry($0.0, $0.1) })
}

private func item(_ id: String, delta: Int64, now: Int64? = nil, reason: GrowthFeedItem.Reason? = nil) -> GrowthFeedItem {
    let bytesNow = now ?? delta + GB
    return GrowthFeedItem(
        id: id, title: id, detail: "", category: .projects, bytesThen: bytesNow - delta, bytesNow: bytesNow,
        reason: reason, action: .clean, path: nil
    )
}

@Suite struct GrowthFeedBuilderTests {
    @Test func reconcilesItemsWithFreeSpaceDrop() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(at: now - 8 * day, scanned: 20 * GB, [
            ("/w/a/target", .cargoTarget, 10 * GB), ("/w/b/node_modules", .nodeModules, 2 * GB),
        ]), freeBytes: nil)
        try store.record(report: scan(at: now - hour, scanned: 40 * GB, [
            ("/w/a/target", .cargoTarget, 25 * GB), ("/w/b/node_modules", .nodeModules, 1 * GB), ("/w/c/.next", .jsFrameworkBuild, 3 * GB),
        ]), freeBytes: nil)
        try store.record(caches: caches(at: now - 8 * day, [("homebrew", 1 * GB), ("cargo", 2 * GB)]))
        try store.record(caches: caches(at: now - hour, [("homebrew", 4 * GB), ("cargo", 2 * GB)]))
        // The sample next to the baseline scan (8 days ago) counts; the first one after `since` must not.
        for (offset, free) in [(9 * day, 300 * GB), (8 * day - 0.5 * hour, 100 * GB), (7 * day - hour, 200 * GB), (3 * day, 90 * GB), (0.5 * hour, 70 * GB)] {
            try store.record(sample: FreeSample(date: now - offset, availableBytes: free - 5 * GB, importantBytes: free))
        }

        let feed = try GrowthFeedBuilder.build(store, days: 7, now: now)
        #expect(feed.freeSpaceDrop == 30 * GB, "free space at the baseline scan minus the latest sample")
        #expect(feed.freeSpaceCoversBaseline)
        #expect(feed.isReconciled)
        #expect(feed.reconciliationGap == 0)
        #expect(Set(feed.items.map(\.id)) == ["artifact:/w/a/target", "artifact:/w/c/.next", "cache:homebrew", "other:home-files"])
        let byID = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.id, $0) })
        #expect(byID["artifact:/w/a/target"]?.delta == 15 * GB)
        #expect(byID["artifact:/w/c/.next"]?.reason == .new)
        #expect(byID["artifact:/w/c/.next"]?.action == .clean)
        #expect(byID["cache:homebrew"]?.delta == 3 * GB)
        // Everything else in the roots (no repository here, loose build folders count as projects): 40 - 29 now, 20 - 12 then.
        #expect(byID["other:home-files"]?.delta == 3 * GB)
        #expect(byID["other:home-files"]?.category == .otherInHome)
        #expect(byID["artifact:/w/b/node_modules"] == nil, "shrinking items are not listed")
        #expect(feed.items.first?.id == "artifact:/w/a/target")

        #expect(feed.categoryDeltas[.projects] == 17 * GB, "includes the shrunk node_modules (-1 GB)")
        #expect(feed.categoryDeltas[.otherInHome] == 3 * GB)
        #expect(feed.categoryDeltas[.caches] == 3 * GB)
        #expect(feed.unexplainedBytes == 7 * GB)
        #expect(feed.grownBytes == 24 * GB)
        #expect(feed.shrunkBytes == 1 * GB)
        #expect(feed.grownBytes - feed.shrunkBytes + feed.unexplainedBytes == feed.freeSpaceDrop)
        let visible = feed.visible(at: .verySensitive)
        #expect(visible.explainedBytes == feed.grownBytes)
    }

    @Test func remainderSplitsIntoProjectFilesAndTheRestOfHome() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        func report(at date: Date, scanned: Int64, repo: Int64, target: Int64) -> ScanReport {
            var stats = ScanStats()
            stats.bytes = scanned
            var totals = Totals(), artifactTotals = Totals()
            totals.bytes = repo
            artifactTotals.bytes = target
            return ScanReport(
                roots: ["/w"], scannedAt: date, stats: stats, gitDurationSeconds: 0,
                artifacts: [ArtifactEntry(path: "/w/app/target", kind: .cargoTarget, totals: artifactTotals, workspacePath: "/w/app", projectLastChangeAt: nil)],
                workspaces: [WorkspaceEntry(path: "/w/app", kind: .repository, mainRepositoryPath: nil, totals: totals, artifactBytes: target,
                                            artifactCount: 1, lastSourceChangeAt: nil)]
            )
        }
        try store.record(report: report(at: now - 8 * day, scanned: 50 * GB, repo: 10 * GB, target: 6 * GB), freeBytes: nil)
        try store.record(report: report(at: now - hour, scanned: 60 * GB, repo: 13 * GB, target: 7 * GB), freeBytes: nil)
        #expect(try store.scans().last?.projectBytes == 13 * GB)

        let feed = try GrowthFeedBuilder.build(store, days: 7, now: now)
        let byID = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.id, $0) })
        #expect(byID["other:project-files"]?.delta == 2 * GB, "repository source: (13 − 7) − (10 − 6)")
        #expect(byID["other:project-files"]?.category == .projects)
        #expect(byID["other:home-files"]?.delta == 7 * GB, "home outside projects: (60 − 13) − (50 − 10)")
        #expect(byID["other:home-files"]?.category == .otherInHome)
        #expect(feed.categoryDeltas[.projects] == 3 * GB && feed.categoryDeltas[.otherInHome] == 7 * GB)
    }

    @Test func preventionChecksDecideTheAction() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 1 * GB), ("/w/t/.terraform", .terraform, 1 * GB)]), freeBytes: nil)
        try store.record(report: scan(at: now - hour, [("/w/a/target", .cargoTarget, 9 * GB), ("/w/t/.terraform", .terraform, 2 * GB)]), freeBytes: nil)

        let feed = try GrowthFeedBuilder.build(store, now: now)
        let actions = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.id, $0.action) })
        #expect(actions["artifact:/w/a/target"] == .prevent(checkID: "cargo-build-cache"))
        #expect(actions["artifact:/w/t/.terraform"] == .prevent(checkID: "terraform-plugin-cache"))
        #expect(Doctor.checks.map(\.id).contains("cargo-build-cache"))
        #expect(Doctor.checks.map(\.id).contains("terraform-plugin-cache"))

        let configured = try GrowthFeedBuilder.build(store, now: now, satisfiedChecks: ["cargo-build-cache"])
        #expect(configured.items.first { $0.id == "artifact:/w/a/target" }?.action == .clean)
    }

    @Test func detectsNewAndFasterThanUsual() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        // Weekly scans before `since` (k = 4…0): target and steady grow 1 GB a week.
        for k in stride(from: 4, through: 0, by: -1) {
            let size = Int64(14 - k) * GB
            try store.record(report: scan(at: now - 7 * day - Double(k) * 7 * day - hour, [
                ("/w/a/target", .cargoTarget, size), ("/w/s/node_modules", .nodeModules, size),
            ]), freeBytes: nil)
        }
        try store.record(report: scan(at: now - hour, [
            ("/w/a/target", .cargoTarget, 20 * GB), ("/w/s/node_modules", .nodeModules, 15 * GB), ("/w/n/.venv", .pythonVenv, 3 * GB),
        ]), freeBytes: nil)

        let feed = try GrowthFeedBuilder.build(store, days: 7, now: now)
        let reasons = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.id, $0.reason) })
        #expect(reasons["artifact:/w/a/target"] == .fasterThanUsual(multiplier: 6))
        #expect(reasons["artifact:/w/s/node_modules"] == .some(nil), "growing at its usual rate")
        #expect(reasons["artifact:/w/n/.venv"] == .new)
        #expect(feed.items.first { $0.id == "artifact:/w/a/target" }?.isAbnormal(at: .balanced) == true)
    }

    @Test func noUsualRateWithoutEnoughHistory() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(at: now - 15 * day, [("/w/a/target", .cargoTarget, 10 * GB)]), freeBytes: nil)
        try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 10 * GB)]), freeBytes: nil)
        try store.record(report: scan(at: now - hour, [("/w/a/target", .cargoTarget, 20 * GB)]), freeBytes: nil)
        // Only one earlier period is measurable: not enough to call the rate unusual.
        let feed = try GrowthFeedBuilder.build(store, days: 7, now: now)
        #expect(feed.items.first?.delta == 10 * GB)
        #expect(feed.items.first?.reason == nil)
    }

    @Test func dockerObjectsGrowSeparately() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        func report(at date: Date, images: [(String, String, Int64, Int64)], imagesTotal: Int64, volumes: [(String, Int64?)], buildCache: Int64, containers: Int64) -> DockerReport {
            let imageEntries = images.map { DockerImageEntry(id: $0.0, tags: [$0.1], createdAt: nil, bytes: $0.2, sharedBytes: $0.3) }
            let volumeEntries = volumes.map {
                DockerVolumeEntry(name: $0.0, driver: "local", createdAt: nil, bytes: $0.1, refCount: 1, composeProject: nil, isAnonymous: false)
            }
            func summary(_ category: DockerCategory, _ total: Int64) -> DockerCategorySummary {
                DockerCategorySummary(category: category, totalCount: 1, activeCount: 1, totalBytes: total, reclaimableBytes: 0)
            }
            return DockerReport(
                scannedAt: date, socketPath: nil, available: true, error: nil, engine: nil,
                categories: [
                    summary(.images, imagesTotal), summary(.containers, containers),
                    summary(.volumes, volumeEntries.reduce(0) { $0 + ($1.bytes ?? 0) } + 1 * GB), summary(.buildCache, buildCache),
                ],
                unusedImages: [], stoppedContainers: [], unusedVolumeGroups: [],
                buildCache: DockerBuildCacheSummary(records: 0, inUse: 0, reclaimableBytes: 0, lastUsedAt: nil),
                images: imageEntries, volumes: volumeEntries
            )
        }
        // Images: unique 3 + 4, shared 3 → total 10. One volume without a size (1 GB in the total only).
        try store.record(docker: report(
            at: now - 8 * day, images: [("sha256:a", "app:1", 5 * GB, 2 * GB), ("sha256:b", "db:1", 5 * GB, 1 * GB)],
            imagesTotal: 10 * GB, volumes: [("pg", 1 * GB), ("cache", nil)], buildCache: 2 * GB, containers: GB / 2
        ))
        try store.record(docker: report(
            at: now - hour, images: [("sha256:a", "app:1", 5 * GB, 2 * GB), ("sha256:c", "app:2", 7 * GB, 2 * GB)],
            imagesTotal: 10 * GB, volumes: [("pg", 4 * GB), ("cache", nil)], buildCache: 6 * GB, containers: GB / 2
        ))
        try store.record(docker: .unavailable(socketPath: nil, error: "stopped", at: now - 0.5 * hour))
        #expect(try store.objectScans(.docker).count == 2, "unavailable reports are not recorded")

        let feed = try GrowthFeedBuilder.build(store, now: now)
        let deltas = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.id, $0.delta) })
        #expect(deltas["docker:image:sha256:c"] == 5 * GB)
        #expect(deltas["docker:volume:pg"] == 3 * GB)
        #expect(deltas["docker:build-cache"] == 4 * GB)
        #expect(deltas["docker:image:sha256:a"] == nil, "unchanged")
        #expect(deltas["docker:containers"] == nil)
        #expect(feed.items.first { $0.id == "docker:image:sha256:c" }?.reason == .new)
        #expect(feed.items.first { $0.id == "docker:image:sha256:c" }?.title == "app:2")
        #expect(feed.items.first { $0.id == "docker:build-cache" }?.action == .prevent(checkID: "docker-build-cache-gc"))
        #expect(feed.items.allSatisfy { $0.category == .docker })
        // Docker rows add up to the change of the Docker total (+3 volumes, +4 build cache; images stay 10).
        #expect(feed.categoryDeltas[.docker] == 7 * GB)
    }

    @Test func homeFoldersAndAppDataPerApp() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        func explanation(at date: Date, explored: Int64, _ rows: [(String, Int64)], cancelled: Bool = false) -> DiskExplanation {
            DiskExplanation(
                exploredAt: date, durationSeconds: 1, volume: nil, known: [],
                unexplained: rows.map { UnexplainedDirectory(path: $0.0, bytes: $0.1, containsProjects: false, isRemainder: false) },
                exploredBytes: explored, skippedDirectories: 0, notReadWithoutFullDiskAccess: [], outsideHome: [],
                localSnapshots: nil, cancelled: cancelled
            )
        }
        try store.record(explanation: explanation(at: now - 8 * day, explored: 50 * GB, [("/u/Movies", 10 * GB), ("/u/VMs", 20 * GB)]))
        try store.record(explanation: explanation(at: now - hour, explored: 65 * GB, [("/u/Movies", 12 * GB), ("/u/VMs", 20 * GB), ("/u/Downloads/x", 4 * GB)]))
        try store.record(explanation: explanation(at: now - 0.5 * hour, explored: 1 * GB, [], cancelled: true))
        #expect(try store.objectScans(.home).count == 2, "cancelled explorations are not recorded")

        func app(_ name: String, _ bytes: Int64) -> CacheItem {
            CacheItem(id: "app-data/\(name)", entryID: "app-data", name: name, path: "/u/Library/Application Support/\(name)",
                      bytes: bytes, hardlinkedBytes: 0, lastUsedAt: nil, isRecommended: false, reason: nil)
        }
        try store.record(caches: caches(at: now - 8 * day, [cacheEntry("app-data", 10 * GB, items: [app("Slack", 3 * GB)], safety: .userData), cacheEntry("pnpm", GB)]))
        try store.record(caches: caches(at: now - hour, [cacheEntry("app-data", 16 * GB, items: [app("Slack", 4 * GB), app("Ollama", 5 * GB)], safety: .userData), cacheEntry("pnpm", GB)]))

        let feed = try GrowthFeedBuilder.build(store, now: now)
        let byID = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.id, $0) })
        #expect(byID["home:/u/Movies"]?.delta == 2 * GB)
        #expect(byID["home:/u/Movies"]?.action == .reveal)
        #expect(byID["home:/u/Movies"]?.path == "/u/Movies")
        #expect(byID["home:/u/Downloads/x"]?.reason == .new)
        // Rest of the explored bytes: 65 - 36 now, 50 - 30 then.
        #expect(byID["other:home"]?.delta == 9 * GB)
        #expect(byID["other:home"]?.action == .explain)
        #expect(feed.categoryDeltas[.otherInHome] == 15 * GB)

        #expect(byID["app-data:Slack"]?.delta == 1 * GB)
        #expect(byID["app-data:Ollama"]?.category == .appData)
        #expect(byID["app-data:Ollama"]?.action == .reveal)
        #expect(byID["cache:app-data"] == nil, "split per app instead")
        // Smaller apps: 16 - 9 now, 10 - 3 then.
        #expect(byID["other:app-data"] == nil)
        #expect(feed.categoryDeltas[.appData] == 6 * GB)
        #expect(feed.categoryDeltas[.caches] == 0)
    }

    @Test func persistedAlertsMarkSpikes() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let now = Date()
        do {
            let store = try HistoryStore(path: path)
            try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 1 * GB)]), freeBytes: nil)
            try store.record(report: scan(at: now - hour, [("/w/a/target", .cargoTarget, 9 * GB)]), freeBytes: nil)
            func alert(at date: Date, _ reason: GrowthWatcher.AlertReason) -> GrowthWatcher.Alert {
                GrowthWatcher.Alert(
                    measurement: GrowthWatcher.Measurement(path: "/w/a/target", kind: .cargoTarget, bytes: 9 * GB, previousBytes: 6 * GB,
                                                           baselineBytes: 1 * GB, measuredAt: date),
                    reason: reason
                )
            }
            try store.recordAlert(alert(at: now - 20 * day, .fastGrowth(bytes: 50 * GB, window: hour)))
            try store.recordAlert(alert(at: now - 2 * hour, .fastGrowth(bytes: 6 * GB, window: hour)))
            try store.recordAlert(alert(at: now - 2 * hour, .crossedSize(threshold: 8 * GB)))
        }
        // Survives a restart.
        let store = try HistoryStore(path: path)
        let alerts = try store.recentAlerts(since: now - day)
        #expect(alerts.count == 2)
        #expect(alerts.first?.reason == .fastGrowth(bytes: 6 * GB, window: hour))
        #expect(alerts.last?.reason == .crossedSize(threshold: 8 * GB))
        #expect(alerts.first?.measurement.kind == .cargoTarget)

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.items.first?.reason == .spike(bytes: 6 * GB, seconds: hour), "the largest alert in the period; the old one is ignored")
    }

    @Test func noHistoryGivesAnEmptyFeed() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(caches: caches(at: now - hour, [("homebrew", 4 * GB)]))
        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.items.isEmpty)
        #expect(feed.freeSpaceDrop == 0)
        #expect(feed.unexplainedBytes == 0)
        #expect(!feed.freeSpaceCoversBaseline)
    }

    @Test func freeSpaceFallsBackToTheBaselineScan() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        // No sample near the baseline (the first is 34 h old), but the baseline scan recorded free space.
        try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 10 * GB)]), freeBytes: 60 * GB)
        try store.record(report: scan(at: now - hour, [("/w/a/target", .cargoTarget, 20 * GB)]), freeBytes: 55 * GB)
        try store.record(sample: FreeSample(date: now - 34 * hour, availableBytes: 40 * GB, importantBytes: 42 * GB))
        try store.record(sample: FreeSample(date: now - 0.5 * hour, availableBytes: 48 * GB, importantBytes: 50 * GB))

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.freeSpaceDrop == 10 * GB, "60 GB at the baseline scan, 50 GB in the latest sample")
        #expect(feed.freeSpaceCoversBaseline)
        #expect(feed.unexplainedBytes == 0)
        #expect(feed.isReconciled)
    }

    @Test func overExplanationStaysVisible() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        // Items grew 23 GB while free space rose: never hidden by the clamp on `unexplainedBytes`.
        try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 1 * GB)]), freeBytes: 50 * GB)
        try store.record(report: scan(at: now - hour, [("/w/a/target", .cargoTarget, 24 * GB)]), freeBytes: 52 * GB)

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.freeSpaceDrop == -2 * GB)
        #expect(feed.unexplainedBytes == 0)
        #expect(feed.reconciliationGap == -25 * GB)
        #expect(!feed.isReconciled)
    }

    @Test func noFreeSpaceAtTheBaselineIsReported() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 10 * GB)]), freeBytes: nil)
        try store.record(report: scan(at: now - hour, [("/w/a/target", .cargoTarget, 20 * GB)]), freeBytes: nil)
        try store.record(sample: FreeSample(date: now - 34 * hour, availableBytes: 40 * GB, importantBytes: 42 * GB))
        try store.record(sample: FreeSample(date: now - 0.5 * hour, availableBytes: 48 * GB, importantBytes: 30 * GB))

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(!feed.freeSpaceCoversBaseline, "the only samples are long after the baseline scan")
        #expect(!feed.isReconciled)
    }

    @Test func newlyScannedRootIsNotGrowth() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(roots: ["/w"], at: now - 8 * day, [("/w/a/target", .cargoTarget, 10 * GB)]), freeBytes: nil)
        try store.record(report: scan(roots: ["/w", "/x"], at: now - hour, [
            ("/w/a/target", .cargoTarget, 12 * GB), ("/x/big/node_modules", .nodeModules, 30 * GB),
        ]), freeBytes: nil)

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.items.map(\.id) == ["artifact:/w/a/target"], "/x was not scanned at the baseline")
        #expect(feed.items.allSatisfy { $0.reason != .new })
        #expect(feed.categoryDeltas[.projects] == 2 * GB)
    }

    @Test func alertsAfterTheLatestScanAreListed() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 5 * GB), ("/w/b/target", .cargoTarget, 3 * GB)]), freeBytes: nil)
        try store.record(report: scan(at: now - 3 * hour, [("/w/a/target", .cargoTarget, 5 * GB), ("/w/b/target", .cargoTarget, 4 * GB)]), freeBytes: nil)
        func alert(_ path: String, at date: Date, bytes: Int64, baseline: Int64, growth: Int64) -> GrowthWatcher.Alert {
            GrowthWatcher.Alert(
                measurement: GrowthWatcher.Measurement(path: path, kind: .cargoTarget, bytes: bytes, previousBytes: bytes - growth,
                                                       baselineBytes: baseline, measuredAt: date),
                reason: .fastGrowth(bytes: growth, window: hour)
            )
        }
        // Unchanged in the scans, then a spike: listed from the alert.
        try store.recordAlert(alert("/w/a/target", at: now - hour, bytes: 11 * GB, baseline: 5 * GB, growth: 6 * GB))
        // Grew in the scans and after: the row takes the newest size, without counting twice.
        try store.recordAlert(alert("/w/b/target", at: now - 2 * hour, bytes: 7 * GB, baseline: 4 * GB, growth: 3 * GB))
        try store.recordAlert(alert("/w/b/target", at: now - hour, bytes: 9 * GB, baseline: 4 * GB, growth: 2 * GB))
        // Created after the scan.
        try store.recordAlert(alert("/w/c/target", at: now - hour, bytes: 6 * GB, baseline: 0, growth: 6 * GB))
        // Seen by the latest scan already: only marks the row, adds nothing.
        try store.recordAlert(alert("/w/d/target", at: now - 5 * hour, bytes: 8 * GB, baseline: 0, growth: 8 * GB))

        let feed = try GrowthFeedBuilder.build(store, now: now)
        let byID = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.id, $0) })
        #expect(byID["artifact:/w/a/target"]?.delta == 6 * GB)
        #expect(byID["artifact:/w/a/target"]?.reason == .spike(bytes: 6 * GB, seconds: hour))
        #expect(byID["artifact:/w/b/target"]?.bytesThen == 3 * GB)
        #expect(byID["artifact:/w/b/target"]?.bytesNow == 9 * GB)
        #expect(byID["artifact:/w/c/target"]?.delta == 6 * GB)
        #expect(byID["artifact:/w/c/target"]?.action == .prevent(checkID: "cargo-build-cache"))
        #expect(byID["artifact:/w/d/target"] == nil)
        #expect(feed.items.filter { $0.id.hasPrefix("artifact:") }.count == 3)
        #expect(feed.categoryDeltas[.projects] == 6 * GB + 6 * GB + 6 * GB)
    }

    @Test func itemsCarryKindAndNameForLocalization() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        func volumes(_ bytes: Int64) -> [TrackedObjectSize] {
            [TrackedObjectSize(id: "volume:pg", title: "pg", path: nil, bytes: bytes),
             TrackedObjectSize(id: "image:sha256:a", title: "Image aaaa", path: nil, bytes: bytes)]
        }
        try store.record(objects: volumes(1 * GB), source: .docker, totalBytes: 2 * GB, at: now - 8 * day)
        try store.record(objects: volumes(3 * GB), source: .docker, totalBytes: 6 * GB, at: now - hour)
        try store.record(objects: [TrackedObjectSize(id: "/u/Movies", title: "Other files in Movies", path: "/u/Movies", bytes: GB)],
                         source: .home, totalBytes: GB, at: now - 8 * day)
        try store.record(objects: [TrackedObjectSize(id: "/u/Movies", title: "Other files in Movies", path: "/u/Movies", bytes: 2 * GB)],
                         source: .home, totalBytes: 2 * GB, at: now - hour)

        let feed = try GrowthFeedBuilder.build(store, now: now)
        let byID = Dictionary(uniqueKeysWithValues: feed.items.map { ($0.id, $0) })
        #expect(byID["docker:volume:pg"]?.kind == .dockerVolume)
        #expect(byID["docker:volume:pg"]?.name == "pg")
        #expect(byID["docker:image:sha256:a"]?.kind == .dockerImage)
        #expect(byID["docker:image:sha256:a"]?.name == "aaaa", "older rows stored an English prefix")
        #expect(byID["home:/u/Movies"]?.kind == .homeFolderRest)
        #expect(byID["home:/u/Movies"]?.name == "Movies")
        #expect(feed.items.allSatisfy { $0.kind != nil })
    }
}

@Suite struct GrowthFeedShrinkTests {
    @Test func deletedArtifactShrinksToZero() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(at: now - 8 * day, scanned: 40 * GB, [("/w/a/target", .cargoTarget, 30 * GB), ("/w/b/node_modules", .nodeModules, 2 * GB)]), freeBytes: 50 * GB)
        try store.record(report: scan(at: now - hour, scanned: 13 * GB, [("/w/b/node_modules", .nodeModules, 5 * GB)]), freeBytes: 77 * GB)

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.items.map(\.id) == ["artifact:/w/b/node_modules"])
        #expect(feed.categoryDeltas[.projects] == -27 * GB, "target deleted (-30), node_modules +3, other files unchanged")
        #expect(feed.shrunkBytes == 30 * GB)
        #expect(feed.freeSpaceDrop == -27 * GB)
        #expect(feed.isReconciled)
    }

    @Test func removedRootIsNotAShrink() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(roots: ["/w", "/x"], at: now - 8 * day, [("/w/a/target", .cargoTarget, 5 * GB), ("/x/old/target", .cargoTarget, 40 * GB)]), freeBytes: 50 * GB)
        try store.record(report: scan(roots: ["/w"], at: now - hour, [("/w/a/target", .cargoTarget, 6 * GB)]), freeBytes: 49 * GB)

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.categoryDeltas[.projects] == 1 * GB, "/x is no longer scanned: its 40 GB did not go away")
        #expect(feed.shrunkBytes == 0)
        #expect(feed.isReconciled)
    }

    @Test func cleanedCacheEntryShrinks() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(caches: caches(at: now - 8 * day, [("homebrew", 6 * GB), ("pnpm", 1 * GB)]))
        try store.record(caches: caches(at: now - hour, [("pnpm", 2 * GB)]))

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.items.map(\.id) == ["cache:pnpm"])
        #expect(feed.categoryDeltas[.caches] == -5 * GB)
        #expect(feed.shrunkBytes == 6 * GB)
    }

    @Test func removedDockerImageShrinks() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        let image = TrackedObjectSize(id: "image:sha256:a", title: "app:1", path: nil, bytes: 8 * GB)
        let cache = { (bytes: Int64) in TrackedObjectSize(id: "build-cache", title: "", path: nil, bytes: bytes) }
        try store.record(objects: [image, cache(1 * GB)], source: .docker, totalBytes: 9 * GB, at: now - 8 * day)
        try store.record(objects: [cache(2 * GB)], source: .docker, totalBytes: 2 * GB, at: now - hour)

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.items.map(\.id) == ["docker:build-cache"])
        #expect(feed.categoryDeltas[.docker] == -7 * GB)
        #expect(feed.shrunkBytes == 8 * GB)
    }

    @Test func folderLeavingTheTopListIsBalancedByTheRemainder() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        let folder = TrackedObjectSize(id: "/u/Movies", title: "Movies", path: "/u/Movies", bytes: 2 * GB)
        // Same explored total; Movies just fell below the list threshold.
        try store.record(objects: [folder], source: .home, totalBytes: 30 * GB, at: now - 8 * day)
        try store.record(objects: [], source: .home, totalBytes: 30 * GB, at: now - hour)

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.categoryDeltas[.otherInHome] == 0)
    }

    @Test func sourcesWithShorterHistoryAreReported() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        // Caches were cleaned before the first cache scan: free space rose, nothing can show the shrink.
        try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 5 * GB)]), freeBytes: 50 * GB)
        try store.record(report: scan(at: now - hour, [("/w/a/target", .cargoTarget, 9 * GB)]), freeBytes: 146 * GB)
        try store.record(caches: caches(at: now - 2 * day, [("pnpm", 1 * GB)]))
        try store.record(caches: caches(at: now - hour, [("pnpm", 1 * GB)]))

        let feed = try GrowthFeedBuilder.build(store, now: now)
        #expect(feed.reconciliationGap == -100 * GB)
        #expect(Set(feed.shortHistory.keys) == [.caches])
        #expect(abs((feed.shortHistory[.caches] ?? .distantPast).timeIntervalSince(now - 2 * day)) < 0.01)
    }

    @Test func noShortHistoryWhenSourcesStartTogether() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 5 * GB)]), freeBytes: 50 * GB)
        try store.record(caches: caches(at: now - 8 * day + 60, [("pnpm", 1 * GB)]))
        try store.record(report: scan(at: now - hour, [("/w/a/target", .cargoTarget, 9 * GB)]), freeBytes: 46 * GB)
        try store.record(caches: caches(at: now - hour, [("pnpm", 1 * GB)]))
        #expect(try GrowthFeedBuilder.build(store, now: now).shortHistory.isEmpty)
    }
}

@Suite struct GrowthFeedVisibilityTests {
    private let feed = GrowthFeed(
        days: 7, since: Date(), freeSpaceDrop: 5 * GB,
        items: [
            item("plain", delta: 600 * MB),
            item("faster", delta: 300 * MB, reason: .fasterThanUsual(multiplier: 6)),
            item("new", delta: 3 * GB, now: 3 * GB, reason: .new),
            item("small", delta: 120 * MB),
        ],
        categoryDeltas: [.projects: 4_020 * MB], unexplainedBytes: 980 * MB
    )

    @Test func sensitivityFiltersAndOrdersAbnormalFirst() {
        let balanced = feed.visible(at: .balanced)
        #expect(balanced.shown.map(\.id) == ["new", "faster", "plain"])
        #expect(balanced.hidden.map(\.id) == ["small"])
        #expect(balanced.hiddenBytes == 120 * MB)

        #expect(feed.visible(at: .verySensitive).shown.map(\.id) == ["new", "faster", "plain", "small"])
        #expect(feed.visible(at: .low).shown.map(\.id) == ["new"], "300 MB is below half the 1 GB minimum")

        let largeOnly = feed.visible(at: .largeOnly)
        #expect(largeOnly.shown.isEmpty)
        #expect(largeOnly.hiddenBytes == feed.grownBytes)
        // Whatever the level, rows + hidden + unknown add up to the drop.
        for level in GrowthSensitivity.allCases {
            let visible = feed.visible(at: level)
            #expect(visible.explainedBytes + feed.unexplainedBytes == feed.freeSpaceDrop)
        }
    }

    @Test func acknowledgedItemsReturnAfterFurtherGrowth() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path)
        let now = Date()
        try store.record(report: scan(at: now - 8 * day, [("/w/a/target", .cargoTarget, 1 * GB)]), freeBytes: nil)
        try store.record(report: scan(at: now - 2 * hour, [("/w/a/target", .cargoTarget, 3 * GB)]), freeBytes: nil)
        let id = "artifact:/w/a/target"

        let first = try GrowthFeedBuilder.build(store, now: now)
        #expect(first.visible(at: .balanced, acknowledged: try store.acknowledgements()).shown.map(\.id) == [id])
        try store.acknowledge(id: id, bytes: 3 * GB, at: now)
        #expect(try store.acknowledgements() == [id: 3 * GB])
        #expect(first.visible(at: .balanced, acknowledged: try store.acknowledgements()).dismissed.map(\.id) == [id])

        // A little more growth stays dismissed; past the list minimum it is back.
        try store.record(report: scan(at: now - hour, [("/w/a/target", .cargoTarget, 3 * GB + 200 * MB)]), freeBytes: nil)
        #expect(try GrowthFeedBuilder.build(store, now: now).visible(at: .balanced, acknowledged: try store.acknowledgements()).dismissed.map(\.id) == [id])
        try store.record(report: scan(at: now - 0.5 * hour, [("/w/a/target", .cargoTarget, 3 * GB + 600 * MB)]), freeBytes: nil)
        #expect(try GrowthFeedBuilder.build(store, now: now).visible(at: .balanced, acknowledged: try store.acknowledgements()).shown.map(\.id) == [id])

        try store.clearAcknowledgements()
        #expect(try store.acknowledgements().isEmpty)
    }

    @Test func watcherConfigurationFollowsSensitivity() {
        let configuration = GrowthWatcher.Configuration(sensitivity: .verySensitive)
        #expect(configuration.windowGrowthBytes == 1 * GB)
        #expect(configuration.sizeThresholdBytes == GrowthWatcher.Configuration().sizeThresholdBytes)
        #expect(GrowthWatcher.Configuration(sensitivity: .largeOnly).windowGrowthBytes == 20 * GB)
    }
}

@Suite struct GrowthFeedCleanupTests {
    private func artifact(_ path: String, delta: Int64) -> GrowthFeedItem {
        GrowthFeedItem(id: "artifact:" + path, title: path, detail: path, category: .projects, bytesThen: 0, bytesNow: delta,
                       reason: .new, action: .clean, path: path, kind: .artifact, name: path)
    }

    @Test func cleanedRowsLeaveAndRepositoryRowsShrink() {
        let children = [artifact("/w/app/.wt/a/node_modules", delta: 1_500_000_000), artifact("/w/app/.wt/b/node_modules", delta: 900_000_000)]
        var repository = GrowthFeedItem(id: "repo:/w/app", title: "app", detail: "", category: .projects, bytesThen: 0, bytesNow: 2_400_000_000,
                                         reason: .worktreesAdded(count: 2), action: .worktrees, path: "/w/app", kind: .repository, name: "app")
        repository.repository = RepositoryGrowth(mainPath: "/w/app", worktreesThen: 0, worktreesNow: 2, children: children)
        let other = artifact("/w/other/target", delta: 3_000_000_000)
        let feed = GrowthFeed(days: 7, since: Date(), freeSpaceDrop: 5_400_000_000, items: [repository, other],
                              categoryDeltas: [.projects: 5_400_000_000], unexplainedBytes: 0)
        #expect(repository.isAbnormal(at: .balanced))

        let afterOne = feed.removing(paths: ["/w/app/.wt/a"])
        let shrunk = afterOne.items.first { $0.id == "repo:/w/app" }
        #expect(shrunk?.delta == 900_000_000 && shrunk?.repository?.children.count == 1)
        #expect(shrunk?.isAbnormal(at: .balanced) == false, "below the new-item size once the big worktree is gone")
        #expect(afterOne.categoryDeltas == feed.categoryDeltas, "display only")

        let afterAll = feed.removing(paths: ["/w/app/.wt/a/node_modules", "/w/app/.wt/b", "/w/other/target"])
        #expect(afterAll.items.isEmpty)
        #expect(feed.removing(paths: []).items.count == 2)
    }
}
