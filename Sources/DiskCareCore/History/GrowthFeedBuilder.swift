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

        var rows: [Row] = []
        rows += try artifactRows(store, window: window, satisfiedChecks: satisfiedChecks)
        let appData = try objectRows(store, source: .appData, window: window)
        rows += appData ?? []
        rows += try cacheRows(store, window: window, report: cacheReport, includeAppData: appData == nil)
        rows += try objectRows(store, source: .docker, window: window, satisfiedChecks: satisfiedChecks) ?? []
        rows += try objectRows(store, source: .home, window: window) ?? []

        let spikes = try spikesByPath(store.recentAlerts(since: since).filter { $0.measurement.measuredAt <= now })
        var items: [GrowthFeedItem] = []
        var categoryDeltas: [GrowthCategory: Int64] = [:]
        for row in rows {
            categoryDeltas[row.category, default: 0] += row.comparison.delta
            guard row.comparison.delta > 0 else { continue }
            items.append(row.item(spike: row.alertPath.flatMap { spikes[$0] }))
        }
        let drop = try freeSpaceDrop(store, window: window)
        let explained = categoryDeltas.values.reduce(0, +)
        return GrowthFeed(
            days: days, since: since, freeSpaceDrop: drop, items: items, categoryDeltas: categoryDeltas,
            unexplainedBytes: drop - explained
        )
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
    /// - Parameter requiresBoth: ids that are only comparable when present on both sides (remainders).
    /// - Returns: nil without a baseline older than the latest measurement.
    static func compare(
        dates: [Date], window: Window, requiresBoth: Set<String> = [], load: (Int) throws -> [String: Int64]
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
            var growths: [Int64] = []
            for (start, end) in periods {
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
        let comparison: Comparison
        let title: String
        let detail: String
        let category: GrowthCategory
        let action: GrowthFeedItem.Action
        let path: String?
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
                bytesNow: comparison.bytesNow, reason: reason, action: action, path: path
            )
        }
    }

    private static let otherProjectsID = "other:projects"

    /// Artifacts under the latest scan's roots (not workspace totals: they contain the artifacts), plus
    /// everything else in those roots when the compared scans covered the same roots.
    static func artifactRows(_ store: HistoryStore, window: Window, satisfiedChecks: Set<String>) throws -> [Row] {
        let all = try store.scans()
        guard let latest = all.last(where: { $0.scannedAt <= window.now }) else { return [] }
        let scans = all.filter { scan in
            scan.id == latest.id || (scan.scannedAt < latest.scannedAt && latest.roots.contains { scan.covers($0) })
        }
        let roots = Set(latest.roots)
        var kinds: [String: ArtifactKind] = [:]
        guard let result = try compare(
            dates: scans.map(\.scannedAt), window: window, requiresBoth: [otherProjectsID], load: { index in
            let scan = scans[index]
            var sizes: [String: Int64] = [:]
            for (path, size) in try store.artifactSizes(scanID: scan.id) where latest.covers(path) {
                sizes["artifact:" + path] = size.bytes
                kinds[path] = kinds[path] ?? size.kind
            }
            if Set(scan.roots) == roots {
                sizes[otherProjectsID] = scan.scannedBytes - sizes.values.reduce(0, +)
            }
            return sizes
        }) else { return [] }

        return result.comparisons.map { comparison in
            guard comparison.id != otherProjectsID else {
                return Row(
                    comparison: comparison, title: "Other files in project folders",
                    detail: latest.roots.map(\.abbreviatingHome).joined(separator: ", "), category: .projects,
                    action: .reveal, path: latest.roots.count == 1 ? latest.roots[0] : nil
                )
            }
            let path = String(comparison.id.dropFirst("artifact:".count))
            let kind = kinds[path]
            let action: GrowthFeedItem.Action = if let check = kind.flatMap(preventionCheckID), !satisfiedChecks.contains(check) {
                .prevent(checkID: check)
            } else {
                kind?.isRegenerable == false ? .reveal : .clean
            }
            let url = URL(fileURLWithPath: path)
            return Row(
                comparison: comparison,
                title: url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent,
                detail: path.abbreviatingHome, category: .projects, action: action, path: path, alertPath: path
            )
        }
    }

    /// One row per cache entry. The app-data entry is left to its per-app rows unless those have no history yet.
    static func cacheRows(_ store: HistoryStore, window: Window, report: CacheReport?, includeAppData: Bool) throws -> [Row] {
        let scans = try store.cacheScans()
        guard let result = try compare(dates: scans.map(\.date), window: window, load: { index in
            var sizes: [String: Int64] = [:]
            for (id, bytes) in try store.cacheSizes(scanID: scans[index].id) where includeAppData || id != HistoryStore.appDataEntryID {
                sizes["cache:" + id] = bytes
            }
            return sizes
        }) else { return [] }
        return result.comparisons.map { comparison in
            let entryID = String(comparison.id.dropFirst("cache:".count))
            let entry = report?.entry(id: entryID)
            let path = entry?.paths.first
            return Row(
                comparison: comparison, title: entry?.title ?? entryID, detail: path?.abbreviatingHome ?? "Cache",
                category: entryID == HistoryStore.appDataEntryID ? .appData : .caches,
                action: entry?.isCleanable == true ? .clean : .reveal, path: path
            )
        }
    }

    /// Docker objects, home folders or apps, with an `other:<source>` row for the rest of the source total.
    /// - Returns: nil without two measurements to compare.
    static func objectRows(
        _ store: HistoryStore, source: TrackedObjectSource, window: Window, satisfiedChecks: Set<String> = []
    ) throws -> [Row]? {
        let scans = try store.objectScans(source)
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
        // Titles and paths as of the latest measurement.
        for object in try store.objectSizes(scanID: scans[result.latest].id) {
            objects[prefix + object.id] = object
        }

        return result.comparisons.map { comparison in
            let object = objects[comparison.id]
            let title = object?.title ?? String(comparison.id.dropFirst(prefix.count))
            switch source {
            case .docker:
                let objectID = String(comparison.id.dropFirst(prefix.count))
                guard comparison.id != otherID else {
                    return Row(comparison: comparison, title: "Other Docker data", detail: "Shared image layers and unsized volumes",
                               category: .docker, action: .clean, path: nil)
                }
                let detail = objectID.hasPrefix("image:") ? "Docker image" : objectID.hasPrefix("volume:") ? "Docker volume" : "Docker"
                let action: GrowthFeedItem.Action = objectID == "build-cache" && !satisfiedChecks.contains(dockerBuildCacheCheckID)
                    ? .prevent(checkID: dockerBuildCacheCheckID) : .clean
                return Row(comparison: comparison, title: title, detail: detail, category: .docker, action: action, path: nil)
            case .appData:
                guard comparison.id != otherID else {
                    let support = NSHomeDirectory() + "/Library/Application Support"
                    return Row(comparison: comparison, title: "Other app data", detail: "Smaller apps in Application Support",
                               category: .appData, action: .reveal, path: support)
                }
                return Row(comparison: comparison, title: title, detail: object?.path?.abbreviatingHome ?? "Application Support",
                           category: .appData, action: .reveal, path: object?.path)
            case .home:
                guard comparison.id != otherID else {
                    return Row(comparison: comparison, title: "Elsewhere in your home folder", detail: "Not in the largest folders",
                               category: .otherInHome, action: .explain, path: nil)
                }
                let path = object?.path ?? String(comparison.id.dropFirst(prefix.count))
                return Row(comparison: comparison, title: title, detail: path.abbreviatingHome, category: .otherInHome,
                           action: .reveal, path: path)
            }
        }
    }

    // MARK: Free space and alerts

    /// Free space at the first sample at or after `since` minus the latest one (periodic samples, else
    /// scans). Uses free space for important usage when both samples have it, like the Overview.
    static func freeSpaceDrop(_ store: HistoryStore, window: Window) throws -> Int64 {
        let samples = try store.freeSamples(since: window.since).filter { $0.date <= window.now }
        if let first = samples.first, let last = samples.last, samples.count > 1 {
            if let then = first.importantBytes, let now = last.importantBytes { return then - now }
            return first.availableBytes - last.availableBytes
        }
        let points = try store.freeSpaceSeries(since: window.since).filter { $0.date <= window.now }
        guard let first = points.first, let last = points.last, points.count > 1 else { return 0 }
        return first.freeBytes - last.freeBytes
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
            }
            if spike.bytes > best[measurement.path]?.bytes ?? -1 { best[measurement.path] = spike }
        }
        return best.mapValues { .spike(bytes: $0.bytes, seconds: $0.seconds) }
    }
}
