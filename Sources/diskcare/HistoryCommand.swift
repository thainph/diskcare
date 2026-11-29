import ArgumentParser
import DiskCareCore
import Foundation

struct History: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show free-space trend and the artifacts that grew the most (from recorded scans).",
        discussion: """
        Every `diskcare scan` is recorded (unless --no-record). The latest scan is compared
        with the scan closest to --days ago.
        """
    )

    @Option(name: .long, help: "Compare with the scan closest to this many days ago.")
    var days: Int = 7

    @Option(name: .long, help: "Rows to show in the growth table.")
    var top: Int = 15

    @Option(name: .long, help: "Hide growth smaller than this.")
    var minSize: String = "100MB"

    @Option(name: .long, help: "What changed list: 1 lists every change from 100 MB, 5 only large jumps.")
    var sensitivity: Int = GrowthSensitivity.default.rawValue

    @Option(name: .long, help: "History database path.")
    var database: String = HistoryStore.defaultPath

    @Flag(name: .long, help: "Print the growth report as JSON.")
    var json = false

    func validate() throws {
        guard GrowthSensitivity(rawValue: sensitivity) != nil else {
            throw ValidationError("--sensitivity must be between 1 and 5")
        }
    }

    func run() throws {
        let store = try HistoryStore(path: database)
        let report = try GrowthAnalyzer.analyze(store, days: days, minimumBytes: try parseSize(minSize))
        if json {
            try printJSON(report)
            return
        }
        let feed = try GrowthFeedBuilder.build(store, days: days)
        let acknowledged = try store.acknowledgements()
        defer { printFeed(feed, acknowledged: acknowledged) }
        printDisk(report.forecast)
        guard let latest = report.latest else {
            print("No scans recorded yet. Run `diskcare scan` first.")
            return
        }
        let dateStyle = Date.FormatStyle(date: .abbreviated, time: .shortened)
        guard let baseline = report.baseline else {
            print("Only one scan covering \(latest.roots.map(\.abbreviatingHome).joined(separator: ", ")) (\(latest.scannedAt.formatted(dateStyle))). Scan again later to see growth.")
            printFreeSpace(report)
            return
        }
        print("""
        Growth \(baseline.scannedAt.formatted(dateStyle)) → \(latest.scannedAt.formatted(dateStyle)) \
        in \(latest.roots.map(\.abbreviatingHome).joined(separator: ", "))
          Regenerable artifacts: \(ByteFormat.string(baseline.regenerableBytes)) → \(ByteFormat.string(latest.regenerableBytes)) \
        (\(signed(latest.regenerableBytes - baseline.regenerableBytes)))
        """)
        printFreeSpace(report)

        print("\nGrowth alerts (≥ 5 GB, or ≥ 2 GB and doubled, or new ≥ 2 GB)")
        table(headers: ["GROWTH", "THEN", "NOW", "KIND", "PATH"], rows: report.alerts.prefix(top).map(row), rightAligned: [0, 1, 2])

        print("\nTop growth")
        table(headers: ["GROWTH", "THEN", "NOW", "KIND", "PATH"], rows: report.top.prefix(top).map(row), rightAligned: [0, 1, 2])
    }

    /// Current free space against the default alert thresholds, and the trend from the app's samples.
    private func printDisk(_ forecast: SpaceForecast?) {
        guard let space = VolumeSpace.measure(at: NSHomeDirectory()) else { return }
        let thresholds = SpaceThresholds()
        var line = "Disk: \(ByteFormat.string(space.availableBytes)) free of \(ByteFormat.string(space.totalBytes))"
        if space.purgeableBytes > 0 { line += " (+\(ByteFormat.string(space.purgeableBytes)) purgeable)" }
        switch thresholds.level(available: space.availableBytes, total: space.totalBytes) {
        case .ok: line += " — OK"
        case .low: line += " — LOW"
        case .critical: line += " — CRITICAL"
        }
        print(line)
        print("  Alert thresholds (app defaults): low < \(ByteFormat.string(thresholds.lowBytes(total: space.totalBytes))), "
            + "critical < \(ByteFormat.string(thresholds.criticalBytes(total: space.totalBytes)))")
        if let forecast {
            let days = forecast.daysUntilFull.map { "full in ~\(Int($0.rounded())) days" } ?? "not shrinking"
            print("  Trend: \(signed(Int64(forecast.bytesPerDay)))/day over \(forecast.sampleCount) samples → \(days)")
        } else {
            print("  Trend: not enough free-space samples yet (the menu bar app records one every 15 minutes)")
        }
        print("")
    }

    private func printFreeSpace(_ report: GrowthReport) {
        guard let first = report.freeSpace.first, let last = report.freeSpace.last else { return }
        var line = "  Free space: \(ByteFormat.string(first.freeBytes))"
        if let change = report.freeSpaceChange {
            line += " → \(ByteFormat.string(last.freeBytes)) (\(signed(change)), \(report.freeSpace.count) scans)"
        }
        print(line)
        // One point per day (last scan of the day) as a compact trend.
        let calendar = Calendar.current
        let daily = Dictionary(grouping: report.freeSpace) { calendar.startOfDay(for: $0.date) }
            .map { ($0.key, $0.value.last!.freeBytes) }
            .sorted { $0.0 < $1.0 }
        guard daily.count > 1 else { return }
        print("  " + daily.map { "\($0.0.formatted(.dateTime.month(.abbreviated).day())) \(ByteFormat.string($0.1))" }.joined(separator: " · "))
    }

    /// Every change over the period, reconciled with the free-space drop like the Overview.
    private func printFeed(_ feed: GrowthFeed, acknowledged: [String: Int64]) {
        let level = GrowthSensitivity(rawValue: sensitivity) ?? .default
        let visible = feed.visible(at: level, acknowledged: acknowledged)
        print("\nWhat changed (\(feed.days) days, sensitivity \(level.rawValue) \(level)): free space \(signed(-feed.freeSpaceDrop))")
        table(
            headers: ["GROWTH", "NOW", "", "WHAT", "WHERE"],
            rows: visible.shown.map { item in
                [signed(item.delta), ByteFormat.string(item.bytesNow), describe(item.reason, abnormal: item.isAbnormal(at: level)), item.title, item.detail]
            },
            rightAligned: [0, 1]
        )
        if !visible.hidden.isEmpty {
            print("  \(visible.hidden.count) smaller changes (under \(ByteFormat.string(level.listMinimumBytes))): \(signed(visible.hiddenBytes))")
        }
        if !visible.dismissed.isEmpty {
            print("  \(visible.dismissed.count) ignored: \(signed(visible.dismissed.reduce(0) { $0 + $1.delta }))")
        }
        if feed.shrunkBytes > 0 { print("  Shrank or cleaned: \(signed(-feed.shrunkBytes))") }
        print("  Unknown source: \(signed(feed.unexplainedBytes))")
        if !feed.freeSpaceCoversBaseline, !feed.items.isEmpty {
            print("  Free space was not measured at the baseline: the drop covers a shorter window than the items.")
        } else if !feed.isReconciled {
            print("  Does not add up: items explain \(signed(-feed.reconciliationGap)) more than the free space lost.")
        }
        if !feed.shortHistory.isEmpty {
            let since = feed.shortHistory.sorted { $0.key.rawValue < $1.key.rawValue }
                .map { "\($0.key.rawValue) since \($0.value.formatted(date: .abbreviated, time: .shortened))" }
            print("  Measured for less than the period: \(since.joined(separator: ", ")). Changes there before that are not attributed.")
        }
    }

    private func describe(_ reason: GrowthFeedItem.Reason?, abnormal: Bool) -> String {
        let text = switch reason {
        case .new: "new"
        case .fasterThanUsual(let multiplier): "\(Int(multiplier.rounded()))× usual"
        case .spike(let bytes, let seconds): "spike \(ByteFormat.string(bytes))/\(Int((seconds / 60).rounded())) min"
        case .worktreesAdded(let count): "+\(count) worktree\(count == 1 ? "" : "s")"
        case nil: ""
        }
        return abnormal ? "! " + text : text
    }

    private func row(_ entry: GrowthEntry) -> [String] {
        [
            signed(entry.delta),
            entry.isNew ? "new" : ByteFormat.string(entry.bytesThen),
            ByteFormat.string(entry.bytesNow),
            entry.kind?.rawValue ?? "workspace",
            entry.path.abbreviatingHome,
        ]
    }
}

func signed(_ bytes: Int64) -> String {
    bytes < 0 ? "-" + ByteFormat.string(-bytes) : "+" + ByteFormat.string(bytes)
}
