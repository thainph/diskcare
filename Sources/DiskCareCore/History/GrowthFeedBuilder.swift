import Foundation

/// Builds the Overview "What changed" feed from history: every artifact, cache entry, Docker object, app
/// and home folder that changed size, reconciled against the drop in free space.
///
/// Each source is compared on its own schedule (scans, cache scans, Docker scans, explorations): the
/// latest measurement against the last one at or before `since` (otherwise the oldest after it). A source
/// whose objects do not cover its whole total gets an `other:<source>` row for the rest, so the source's
/// rows always add up to its total change. Sources with fewer than two measurements contribute nothing
/// and their growth stays in `GrowthFeed.unexplainedBytes`.
///
/// The free-space drop is measured between the same two moments as the project scans (the free space
/// nearest the baseline scan, and the latest sample), so items and drop cover one window. Other sources'
/// baselines may sit a little apart from it; a source whose history starts later than the window is listed
/// in `GrowthFeed.shortHistory`, since its changes before that date cannot be attributed. Artifacts in roots the baseline scan did not cover are left
/// out: they were not measured then, so their size is not growth. Live watcher alerts after the latest
/// scan update (or add) their artifact's row, so a spike is listed even before the next scan.
///
/// Space outside every measured source (system files, other users, snapshots, privacy-protected folders)
/// is not estimated separately: measurements of the sources are taken at different times, so
/// "used − measured" would only restate the unexplained remainder. It is left there, shown as
/// "Unknown source".
public enum GrowthFeedBuilder {
    /// "Grew faster than usual" compares with the median growth of up to this many equal periods before.
    static let usualPeriods = 4
    /// …and needs at least this many of them measured.
    static let minimumUsualPeriods = 2
    /// Usual growth below this is treated as this, so "usually flat" items get a finite multiplier.
    static let usualGrowthFloor: Int64 = 10_000_000
    /// Reported as faster than usual from this multiplier; the sensitivity decides what is abnormal.
    static let fasterThanUsualMultiplier = 2.0

    /// - Parameters:
    ///   - cacheReport: latest cache scan, for cache titles, folders and whether they can be cleaned
    ///     (history keeps sizes only). Without it cache rows offer Reveal.
    ///   - satisfiedChecks: Prevention checks already passing; their items offer Clean instead.
    public static func build(
        _ store: HistoryStore, days: Int = 7, now: Date = Date(),
        cacheReport: CacheReport? = nil, satisfiedChecks: Set<String> = []
    ) throws -> GrowthFeed {
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        let period = Double(days) * 86_400
        let window = Window(since: since, now: now, period: period)

        var baselines: [GrowthCategory: Date] = [:]
        let artifacts = try artifactRows(store, window: window, satisfiedChecks: satisfiedChecks)
        let alerts = try store.recentAlerts(since: since).filter { $0.measurement.measuredAt <= now }
        var rows = applyAlerts(alerts, to: artifacts, satisfiedChecks: satisfiedChecks)
        let appData = try objectRows(store, source: .appData, window: window, baselines: &baselines)
        rows += appData ?? []
        rows += try cacheRows(store, window: window, report: cacheReport, includeAppData: appData == nil, baselines: &baselines)
        rows += try objectRows(store, source: .docker, window: window, satisfiedChecks: satisfiedChecks, baselines: &baselines) ?? []
        rows += try objectRows(store, source: .home, window: window, baselines: &baselines) ?? []

        let spikes = spikesByPath(alerts)
        var items: [GrowthFeedItem] = []
        var categoryDeltas: [GrowthCategory: Int64] = [:]
        for row in rows {
            categoryDeltas[row.category, default: 0] += row.comparison.delta
            guard row.comparison.delta > 0 else { continue }
            items.append(row.item(spike: row.alertPath.flatMap { spikes[$0] }))
        }
        items = try groupRepositories(items, store: store, artifacts: artifacts)
        // The project scans set the window; without them, the oldest baseline of the other sources.
        let free = try freeSpace(
            store, window: window, baseline: artifacts.baseline?.scannedAt ?? baselines.values.min(), baselineFree: artifacts.baseline?.freeBytes
        )
        let explained = categoryDeltas.values.reduce(0, +)
        var feed = GrowthFeed(
            days: days, since: since, freeSpaceDrop: free.drop, items: items, categoryDeltas: categoryDeltas,
            unexplainedBytes: free.drop - explained
        )
        feed.freeSpaceCoversBaseline = free.coversBaseline
        if let start = artifacts.baseline?.scannedAt ?? baselines.values.min() {
            feed.shortHistory = baselines.filter { $0.value > start.addingTimeInterval(baselineSampleTolerance) }
        }
        return feed
    }

    /// The Prevention check that stops this kind of artifact from coming back, if any.
    public static func preventionCheckID(for kind: ArtifactKind) -> String? {
        switch kind {
        case .cargoTarget: "cargo-build-cache"
        case .terraform, .terragruntCache: "terraform-plugin-cache"
        default: nil
        }
    }

    /// Prevention check for the Docker build cache.
    static let dockerBuildCacheCheckID = "docker-build-cache-gc"

    // MARK: Comparison

    struct Window {
        let since: Date
        let now: Date
        let period: TimeInterval
    }

    struct Comparison {
        let id: String
        let bytesThen: Int64
        let bytesNow: Int64
        let isNew: Bool
        /// Median growth per period before this one; nil without enough history.
        let usualGrowth: Int64?

        var delta: Int64 { bytesNow - bytesThen }

        var fasterThanUsual: Double? {
            guard let usualGrowth, delta > 0 else { return nil }
            let multiplier = Double(delta) / Double(max(usualGrowth, GrowthFeedBuilder.usualGrowthFloor))
            return multiplier >= GrowthFeedBuilder.fasterThanUsualMultiplier ? multiplier : nil
        }
    }

    /// Compares the latest measurement at or before `now` with the baseline for `since`, plus the growth
    /// of each id over the equal periods before it. Loads only the measurements it needs.
    /// - Parameters:
    ///   - requiresBoth: ids that are only comparable when present on both sides (remainders).
    ///   - isMeasured: whether the measurement at an index could have seen an id (absent then means 0
    ///     bytes); ids the baseline did not measure are left out, and so are periods that did not.
    /// - Returns: nil without a baseline older than the latest measurement.
    static func compare(
        dates: [Date], window: Window, requiresBoth: Set<String> = [],
        isMeasured: (Int, String) -> Bool = { _, _ in true }, load: (Int) throws -> [String: Int64]
    ) throws -> (comparisons: [Comparison], baseline: Int, latest: Int)? {
        guard let latest = dates.lastIndex(where: { $0 <= window.now }) else { return nil }
        let earlier = dates.indices.filter { $0 < latest && dates[$0] < dates[latest] }
        guard let baseline = earlier.last(where: { dates[$0] <= window.since }) ?? earlier.first else { return nil }

        var cache: [Int: [String: Int64]] = [:]
        func sizes(_ index: Int) throws -> [String: Int64] {
            if let sizes = cache[index] { return sizes }
            let sizes = try load(index)
            cache[index] = sizes
            return sizes
        }
        // Measurement for each earlier period boundary: the last one at or before it, if close enough.
        func measurement(at boundary: Date) -> Int? {
            earlier.last { dates[$0] <= boundary && dates[$0] > boundary.addingTimeInterval(-window.period / 2) }
        }
        var periods: [(start: Int, end: Int)] = []
        if dates[baseline] <= window.since {
            var end = baseline
            for k in 1...usualPeriods {
                guard let start = measurement(at: window.since.addingTimeInterval(-Double(k) * window.period)), start < end else { break }
                periods.append((start, end))
                end = start
            }
        }

        let then = try sizes(baseline), now = try sizes(latest)
        var comparisons: [Comparison] = []
        for id in Set(then.keys).union(now.keys) {
            if requiresBoth.contains(id), then[id] == nil || now[id] == nil { continue }
            guard isMeasured(baseline, id) else { continue }
            var growths: [Int64] = []
            for (start, end) in periods where isMeasured(start, id) && isMeasured(end, id) {
                let before = try sizes(start)[id], after = try sizes(end)[id]
                if requiresBoth.contains(id), before == nil || after == nil { continue }
                growths.append((after ?? 0) - (before ?? 0))
            }
            comparisons.append(Comparison(
                id: id, bytesThen: then[id] ?? 0, bytesNow: now[id] ?? 0, isNew: then[id] == nil,
                usualGrowth: growths.count >= minimumUsualPeriods ? median(growths) : nil
            ))
        }
        return (comparisons, baseline, latest)
    }

    static func median(_ values: [Int64]) -> Int64 {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }

    // MARK: Sources

    struct Row {
        var comparison: Comparison
        let title: String
        let detail: String
        let category: GrowthCategory
        let action: GrowthFeedItem.Action
        let path: String?
        var kind: GrowthFeedItem.Kind? = nil
        var name: String? = nil
        /// Path the live watcher reports alerts for.
        var alertPath: String? = nil

        func item(spike: GrowthFeedItem.Reason?) -> GrowthFeedItem {
            let reason: GrowthFeedItem.Reason? = if let spike {
                spike
            } else if comparison.isNew {
                .new
            } else {
                comparison.fasterThanUsual.map { .fasterThanUsual(multiplier: $0) }
            }
            return GrowthFeedItem(
                id: comparison.id, title: title, detail: detail, category: category, bytesThen: comparison.bytesThen,
                bytesNow: comparison.bytesNow, reason: reason, action: action, path: path, kind: kind, name: name
            )
        }
    }

    /// Everything in the scan but artifacts, for scans recorded before `project_bytes` (one remainder).
    private static let otherProjectsID = "other:projects"
    /// The scan's remainder split like the space breakdown: files in projects (source, not build folders)…
    static let otherProjectFilesID = "other:project-files"
    /// …and the rest of the scanned home folder.
    static let otherHomeFilesID = "other:home-files"
    private static let remainderIDs: Set<String> = [otherProjectsID, otherProjectFilesID, otherHomeFilesID]

    struct ArtifactRows {
        var rows: [Row] = []
        var baseline: ScanRecord?
        var latest: ScanRecord?
    }

    /// Artifacts under the latest scan's roots (not workspace totals: they contain the artifacts), plus
    /// everything else in those roots when the compared scans covered the same roots. Only artifacts the
    /// baseline scan covered are compared: a newly added root is not growth.
    static func artifactRows(_ store: HistoryStore, window: Window, satisfiedChecks: Set<String>) throws -> ArtifactRows {
        let all = try store.scans()
        guard let latest = all.last(where: { $0.scannedAt <= window.now }) else { return ArtifactRows() }
        let scans = all.filter { scan in
            scan.id == latest.id || (scan.scannedAt < latest.scannedAt && latest.roots.contains { scan.covers($0) })
        }
        let roots = Set(latest.roots)
        var kinds: [String: ArtifactKind] = [:]
        guard let result = try compare(
            dates: scans.map(\.scannedAt), window: window, requiresBoth: remainderIDs,
            isMeasured: { index, id in remainderIDs.contains(id) || scans[index].covers(String(id.dropFirst("artifact:".count))) },
            load: { index in
                let scan = scans[index]
                var sizes: [String: Int64] = [:]
                for (path, size) in try store.artifactSizes(scanID: scan.id) where latest.covers(path) {
                    sizes["artifact:" + path] = size.bytes
                    kinds[path] = kinds[path] ?? size.kind
                }
                if Set(scan.roots) == roots {
                    let artifacts = sizes.values.reduce(0, +)
                    if let projectBytes = scan.projectBytes {
                        // Artifacts lie in projects (or count as projects when loose), like the breakdown.
                        sizes[otherProjectFilesID] = projectBytes - artifacts
                        sizes[otherHomeFilesID] = scan.scannedBytes - projectBytes
                    } else {
                        sizes[otherProjectsID] = scan.scannedBytes - artifacts
                    }
                }
                return sizes
            }
        ) else { return ArtifactRows(latest: latest) }

        let rows = result.comparisons.map { comparison in
            let rootsText = latest.roots.map(\.abbreviatingHome).joined(separator: ", ")
            let rootPath = latest.roots.count == 1 ? latest.roots[0] : nil
            // Scans from before `project_bytes` have one remainder: project folders, or all of home since the home scan.
            let legacyIsHome = latest.roots == [ScanOptions.normalize(NSHomeDirectory())]
            switch comparison.id {
            case otherProjectFilesID,
                 otherProjectsID where !legacyIsHome:
                return Row(comparison: comparison, title: "Other files in projects", detail: "Source and data, not build folders",
                           category: .projects, action: .reveal, path: rootPath, kind: .otherProjectFiles)
            case otherHomeFilesID, otherProjectsID:
                return Row(comparison: comparison, title: "Other files in your home folder", detail: rootsText,
                           category: .otherInHome, action: .explain, path: rootPath, kind: .otherScannedFiles)
            default: break
            }
            let path = String(comparison.id.dropFirst("artifact:".count))
            return artifactRow(comparison, path: path, kind: kinds[path], satisfiedChecks: satisfiedChecks)
        }
        return ArtifactRows(rows: rows, baseline: scans[result.baseline], latest: latest)
    }

    static func artifactRow(_ comparison: Comparison, path: String, kind: ArtifactKind?, satisfiedChecks: Set<String>) -> Row {
        let action: GrowthFeedItem.Action = if let check = kind.flatMap(preventionCheckID), !satisfiedChecks.contains(check) {
            .prevent(checkID: check)
        } else {
            kind?.isRegenerable == false ? .reveal : .clean
        }
        let url = URL(fileURLWithPath: path)
        let name = url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
        return Row(
            comparison: comparison, title: name, detail: path.abbreviatingHome, category: .projects, action: action,
            path: path, kind: .artifact, name: name, alertPath: path
        )
    }

    /// Live alerts after the latest scan: the artifact's row takes the newest measured size, and an
    /// artifact without a row (created or grown since the scan) gets one. A worktree created since the scan
    /// gets a `.worktree` row measuring all of it, so artifacts discovered inside it are left to that row. Growth after the scan is not
    /// in the scan totals, so it does not overlap `other:projects`. Alerts the latest scan already saw
    /// only mark their row as a spike (see `spikesByPath`).
    static func applyAlerts(_ alerts: [GrowthWatcher.Alert], to artifacts: ArtifactRows, satisfiedChecks: Set<String>) -> [Row] {
        let scannedAt = artifacts.latest?.scannedAt ?? .distantPast
        var newest: [String: GrowthWatcher.Measurement] = [:]
        var worktrees: [String: GrowthWatcher.Measurement] = [:]
        for alert in alerts where alert.measurement.measuredAt > scannedAt {
            let measurement = alert.measurement
            if case .worktreeAdded = alert.reason {
                if measurement.measuredAt >= worktrees[measurement.path]?.measuredAt ?? .distantPast { worktrees[measurement.path] = measurement }
                continue
            }
            if measurement.measuredAt >= newest[measurement.path]?.measuredAt ?? .distantPast { newest[measurement.path] = measurement }
        }
        newest = newest.filter { path, _ in !worktrees.keys.contains { path.hasPrefix($0 + "/") } }
        var rows = artifacts.rows.map { row -> Row in
            guard let path = row.alertPath, let measurement = newest.removeValue(forKey: path) else { return row }
            var updated = row
            updated.comparison = Comparison(
                id: row.comparison.id, bytesThen: row.comparison.bytesThen, bytesNow: measurement.bytes,
                isNew: row.comparison.isNew, usualGrowth: row.comparison.usualGrowth
            )
            return updated
        }
        for (path, measurement) in newest.sorted(by: { $0.key < $1.key }) {
            // Absent from both compared scans: 0 then, if the baseline looked there; otherwise growth since
            // the last full scan.
            let then = artifacts.baseline?.covers(path) == true ? 0 : measurement.baselineBytes
            let comparison = Comparison(id: "artifact:" + path, bytesThen: then, bytesNow: measurement.bytes, isNew: false, usualGrowth: nil)
            rows.append(artifactRow(comparison, path: path, kind: measurement.kind, satisfiedChecks: satisfiedChecks))
        }
        for (path, measurement) in worktrees.sorted(by: { $0.key < $1.key }) {
            let comparison = Comparison(id: "worktree:" + path, bytesThen: 0, bytesNow: measurement.bytes, isNew: true, usualGrowth: nil)
            let name = (path as NSString).lastPathComponent
            rows.append(Row(comparison: comparison, title: "New worktree \(name)", detail: path.abbreviatingHome, category: .projects,
                            action: .worktrees, path: path, kind: .worktree, name: name))
        }
        return rows
    }

    /// Replaces the rows inside each repository's checkouts by one `.repository` row when the repository
    /// gained worktrees or has several growing rows. The repository row's sizes are the sums of its rows, so
    /// `grownBytes`, the category deltas and the reconciliation are unchanged: grouping only moves rows.
    /// (Repository totals, which also count source files, would overlap "other files in project folders".)
    static func groupRepositories(_ items: [GrowthFeedItem], store: HistoryStore, artifacts: ArtifactRows) throws -> [GrowthFeedItem] {
        guard let latest = artifacts.latest else { return items }
        let now = try store.repositorySizes(scanID: latest.id)
        let then = try artifacts.baseline.map { try store.repositorySizes(scanID: $0.id) } ?? [:]
        // Checkout path → repository, deepest checkout wins (worktrees kept inside the main checkout).
        var owner: [String: String] = [:]
        for repository in now.values {
            for path in repository.worktreePaths { owner[path] = repository.mainPath }
        }
        let checkouts = owner.keys.sorted { $0.count > $1.count }
        func repository(of item: GrowthFeedItem) -> String? {
            guard let path = item.path else { return nil }
            switch item.kind {
            case .artifact:
                return checkouts.first { path.hasPrefix($0 + "/") }.flatMap { owner[$0] }
            case .worktree:
                // Created after the scan: not in the recorded checkouts yet.
                return GitInspector.mainRepository(ofWorktree: path).map { main in now[main]?.mainPath ?? main }
            default:
                return nil
            }
        }

        var grouped: [String: [GrowthFeedItem]] = [:]
        var rest: [GrowthFeedItem] = []
        for item in items {
            if let main = repository(of: item) { grouped[main, default: []].append(item) } else { rest.append(item) }
        }
        for (main, children) in grouped {
            let live = children.count(where: { $0.kind == .worktree })
            let worktreesNow = (now[main]?.worktreeCount ?? 0) + live
            // Only repositories with linked worktrees are recorded: absent from a baseline that recorded
            // others (and covered the repository) means none then. A baseline from before v4 says nothing.
            var worktreesThen: Int?
            if let baseline = artifacts.baseline, !then.isEmpty {
                worktreesThen = then[main]?.worktreeCount ?? (baseline.covers(main) ? 0 : nil)
            }
            if worktreesThen == nil, live > 0 { worktreesThen = worktreesNow - live }
            let growth = RepositoryGrowth(mainPath: main, worktreesThen: worktreesThen, worktreesNow: worktreesNow, children: children)
            guard growth.worktreesAdded > 0 || children.count >= 2 else {
                rest += children
                continue
            }
            let name = (main as NSString).lastPathComponent
            var item = GrowthFeedItem(
                id: "repo:" + main, title: name,
                detail: "\(worktreesNow) worktrees · \(children.count) growing item\(children.count == 1 ? "" : "s")",
                category: .projects, bytesThen: children.reduce(0) { $0 + $1.bytesThen }, bytesNow: children.reduce(0) { $0 + $1.bytesNow },
                reason: growth.worktreesAdded > 0 ? .worktreesAdded(count: growth.worktreesAdded) : nil,
                action: .worktrees, path: main, kind: .repository, name: name
            )
            item.repository = growth
            rest.append(item)
        }
        return rest
    }

    /// One row per cache entry. The app-data entry is left to its per-app rows unless those have no history yet.
    static func cacheRows(
        _ store: HistoryStore, window: Window, report: CacheReport?, includeAppData: Bool, baselines: inout [GrowthCategory: Date]
    ) throws -> [Row] {
        let scans = try store.cacheScans()
        if let first = scans.first { baselines[.caches] = first.date }
        guard let result = try compare(dates: scans.map(\.date), window: window, load: { index in
            var sizes: [String: Int64] = [:]
            for (id, bytes) in try store.cacheSizes(scanID: scans[index].id) where includeAppData || id != HistoryStore.appDataEntryID {
                sizes["cache:" + id] = bytes
            }
            return sizes
        }) else { return [] }
        baselines[.caches] = scans[result.baseline].date
        return result.comparisons.map { comparison in
            let entryID = String(comparison.id.dropFirst("cache:".count))
            let entry = report?.entry(id: entryID)
            let path = entry?.paths.first
            return Row(
                comparison: comparison, title: entry?.title ?? entryID, detail: path?.abbreviatingHome ?? "Cache",
                category: entryID == HistoryStore.appDataEntryID ? .appData : .caches,
                action: entry?.isCleanable == true ? .clean : .reveal, path: path, kind: .cache, name: entry?.title ?? entryID
            )
        }
    }

    /// Docker objects, home folders or apps, with an `other:<source>` row for the rest of the source total.
    /// - Returns: nil without two measurements to compare.
    static func objectRows(
        _ store: HistoryStore, source: TrackedObjectSource, window: Window, satisfiedChecks: Set<String> = [],
        baselines: inout [GrowthCategory: Date]
    ) throws -> [Row]? {
        let scans = try store.objectScans(source)
        let category: GrowthCategory = switch source {
        case .docker: .docker
        case .home: .otherInHome
        case .appData: .appData
        }
        if let first = scans.first { baselines[category] = first.date }
        let prefix = source.rawValue + ":", otherID = "other:" + source.rawValue
        var objects: [String: TrackedObjectSize] = [:]
        guard let result = try compare(dates: scans.map(\.date), window: window, requiresBoth: [otherID], load: { index in
            var sizes: [String: Int64] = [:]
            for object in try store.objectSizes(scanID: scans[index].id) {
                sizes[prefix + object.id] = object.bytes
                objects[prefix + object.id] = objects[prefix + object.id] ?? object
            }
            sizes[otherID] = scans[index].totalBytes - sizes.values.reduce(0, +)
            return sizes
        }) else { return nil }
        baselines[category] = scans[result.baseline].date
        // Titles and paths as of the latest measurement.
        for object in try store.objectSizes(scanID: scans[result.latest].id) {
            objects[prefix + object.id] = object
        }

        return result.comparisons.map { comparison in
            let object = objects[comparison.id]
            let objectID = String(comparison.id.dropFirst(prefix.count))
            switch source {
            case .docker:
                guard comparison.id != otherID else {
                    return Row(comparison: comparison, title: "Other Docker data", detail: "Shared image layers and unsized volumes",
                               category: .docker, action: .clean, path: nil, kind: .otherDocker)
                }
                let (kind, name, title, detail): (GrowthFeedItem.Kind, String?, String, String)
                if objectID.hasPrefix("image:") {
                    // Older rows stored "Image <short id>" for untagged images.
                    let tag = object?.title ?? String(objectID.dropFirst("image:".count))
                    let short = tag.hasPrefix("Image ") ? String(tag.dropFirst("Image ".count)) : tag
                    (kind, name, title, detail) = (.dockerImage, short, short, "Docker image")
                } else if objectID.hasPrefix("volume:") {
                    let volume = String(objectID.dropFirst("volume:".count))
                    (kind, name, title, detail) = (.dockerVolume, volume, "Volume \(volume)", "Docker volume")
                } else if objectID == "build-cache" {
                    (kind, name, title, detail) = (.dockerBuildCache, nil, "Docker build cache", "Docker")
                } else if objectID == "containers" {
                    (kind, name, title, detail) = (.dockerContainers, nil, "Docker containers", "Docker")
                } else {
                    (kind, name, title, detail) = (.dockerImages, nil, "Docker images", "Docker")
                }
                let action: GrowthFeedItem.Action = kind == .dockerBuildCache && !satisfiedChecks.contains(dockerBuildCacheCheckID)
                    ? .prevent(checkID: dockerBuildCacheCheckID) : .clean
                return Row(comparison: comparison, title: title, detail: detail, category: .docker, action: action, path: nil,
                           kind: kind, name: name)
            case .appData:
                guard comparison.id != otherID else {
                    let support = NSHomeDirectory() + "/Library/Application Support"
                    return Row(comparison: comparison, title: "Other app data", detail: "Smaller apps in Application Support",
                               category: .appData, action: .reveal, path: support, kind: .otherAppData)
                }
                return Row(comparison: comparison, title: objectID, detail: object?.path?.abbreviatingHome ?? "Application Support",
                           category: .appData, action: .reveal, path: object?.path, kind: .app, name: objectID)
            case .home:
                guard comparison.id != otherID else {
                    return Row(comparison: comparison, title: "Elsewhere in your home folder", detail: "Not in the largest folders",
                               category: .otherInHome, action: .explain, path: nil, kind: .otherHome)
                }
                let path = object?.path ?? objectID
                let name = (path as NSString).lastPathComponent
                let isRest = object?.title.hasPrefix(HistoryStore.homeRestTitlePrefix) == true
                return Row(comparison: comparison, title: isRest ? HistoryStore.homeRestTitlePrefix + name : name,
                           detail: path.abbreviatingHome, category: .otherInHome, action: .reveal, path: path,
                           kind: isRest ? .homeFolderRest : .homeFolder, name: name)
            }
        }
    }

    // MARK: Free space and alerts

    /// How far a free-space sample may be from the baseline to stand for it.
    static let baselineSampleTolerance: TimeInterval = 2 * 3_600

    /// Free space lost between `baseline` and the latest measurement: the sample nearest the baseline
    /// (within `baselineSampleTolerance`), else the free space recorded with the baseline scan; now is the
    /// latest sample, else the latest scan. Free space for important usage when both sides have it, like
    /// the Overview. Without a measurement at the baseline, falls back to the first sample after it and
    /// reports `coversBaseline == false`.
    static func freeSpace(
        _ store: HistoryStore, window: Window, baseline: Date?, baselineFree: Int64?
    ) throws -> (drop: Int64, coversBaseline: Bool) {
        let start = baseline ?? window.since
        let samples = try store.freeSamples(since: start.addingTimeInterval(-baselineSampleTolerance)).filter { $0.date <= window.now }
        let scans = try store.freeSpaceSeries(since: start).filter { $0.date <= window.now }
        func drop(_ then: FreeSample, _ now: FreeSample) -> Int64 {
            if let thenBytes = then.importantBytes, let nowBytes = now.importantBytes { return thenBytes - nowBytes }
            return then.availableBytes - now.availableBytes
        }
        let latestSample = samples.last
        if let baseline {
            let near = samples
                .filter { abs($0.date.timeIntervalSince(baseline)) <= baselineSampleTolerance }
                .min { abs($0.date.timeIntervalSince(baseline)) < abs($1.date.timeIntervalSince(baseline)) }
            if let near, let latestSample, latestSample.date > near.date {
                return (drop(near, latestSample), true)
            }
            if let baselineFree {
                // Scans record free space for important usage.
                if let latestSample, latestSample.date > baseline {
                    return (baselineFree - (latestSample.importantBytes ?? latestSample.availableBytes), true)
                }
                if let last = scans.last, last.date > baseline { return (baselineFree - last.freeBytes, true) }
            }
        }
        // Best effort over a shorter window.
        let after = samples.filter { $0.date >= start }
        if let first = after.first, let last = after.last, after.count > 1 { return (drop(first, last), false) }
        if let first = scans.first, let last = scans.last, scans.count > 1 { return (first.freeBytes - last.freeBytes, false) }
        return (0, false)
    }

    /// The largest live alert per artifact path, as a spike reason.
    static func spikesByPath(_ alerts: [GrowthWatcher.Alert]) -> [String: GrowthFeedItem.Reason] {
        var best: [String: (bytes: Int64, seconds: TimeInterval)] = [:]
        for alert in alerts {
            let measurement = alert.measurement
            let spike: (bytes: Int64, seconds: TimeInterval) = switch alert.reason {
            case .fastGrowth(let bytes, let window): (bytes, window)
            // A size crossing has no window of its own: report the jump since the previous measurement.
            case .crossedSize: (max(0, measurement.bytes - measurement.previousBytes), 3_600)
            // Worktree rows are new rows of their own, not spikes of an artifact.
            case .worktreeAdded: (-1, 0)
            }
            guard spike.bytes >= 0 else { continue }
            if spike.bytes > best[measurement.path]?.bytes ?? -1 { best[measurement.path] = spike }
        }
        return best.mapValues { .spike(bytes: $0.bytes, seconds: $0.seconds) }
    }
}
