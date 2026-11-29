import DiskCareCore
import Foundation

// Temporary: replaced by GrowthFeedBuilder
//
// Builds a `GrowthFeed` from what the history store already records (artifact and cache growth,
// total Docker size per scan, free-space samples, live alerts) and keeps "Ignore" acknowledgements
// in UserDefaults. Integration swaps `GrowthModel.rebuildFeed()` and the acknowledgement helpers
// for the core builder and its persisted acknowledgements, then deletes this file.
@MainActor
enum GrowthFeedAdapter {
    private static let acknowledgementsKey = "growthAcknowledgements"

    static func feed(
        report: GrowthReport?, artifacts: [GrowthEntry], caches: [GrowthSource], freeHistory: [FreeSample],
        liveAlerts: [GrowthWatcher.Alert], days: Int, cacheInfo: (String) -> (title: String, path: String?)?, now: Date = Date()
    ) -> GrowthFeed? {
        guard let report, report.baseline != nil || !caches.isEmpty else { return nil }
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        var items: [String: GrowthFeedItem] = [:]

        for entry in artifacts where entry.delta > 0 && entry.kind != nil {
            // No per-item usual rate yet: growth relative to the baseline stands in for it.
            let ratio = entry.bytesThen > 0 ? Double(entry.bytesNow) / Double(entry.bytesThen) : 0
            let reason: GrowthFeedItem.Reason? = entry.isNew ? .new : ratio >= 1.5 ? .fasterThanUsual(multiplier: ratio) : nil
            let id = "artifact:\(entry.path)"
            items[id] = GrowthFeedItem(
                id: id, title: shortPath(entry.path, components: 2), detail: entry.path.abbreviatingHome, category: .projects,
                bytesThen: entry.isNew ? 0 : entry.bytesThen, bytesNow: entry.bytesNow, reason: reason,
                action: .clean, path: entry.path
            )
        }
        for source in caches where source.delta > 0 {
            let info = cacheInfo(source.name)
            let isAppData = source.name == AppModel.appDataEntryID
            let id = "cache:\(source.name)"
            items[id] = GrowthFeedItem(
                id: id, title: info?.title ?? source.name, detail: info?.path?.abbreviatingHome ?? source.name,
                category: isAppData ? .appData : .caches, bytesThen: source.bytesThen, bytesNow: source.bytesNow,
                reason: source.bytesThen == 0 ? .new : nil, action: isAppData ? .reveal : .clean, path: info?.path
            )
        }
        if let then = report.baseline?.dockerBytes, let now = report.latest?.dockerBytes, now > then {
            items["docker:total"] = GrowthFeedItem(
                id: "docker:total", title: "Docker", detail: L("Images, containers, volumes and build cache", "Image, container, volume và build cache"),
                category: .docker, bytesThen: then, bytesNow: now, reason: then == 0 ? .new : nil, action: .clean, path: nil
            )
        }
        for alert in liveAlerts {
            guard case .fastGrowth(let bytes, let window) = alert.reason else { continue }
            let id = "artifact:\(alert.measurement.path)"
            let existing = items[id]
            items[id] = GrowthFeedItem(
                id: id, title: existing?.title ?? shortPath(alert.measurement.path, components: 2),
                detail: alert.measurement.path.abbreviatingHome, category: .projects,
                bytesThen: existing?.bytesThen ?? max(0, alert.measurement.bytes - bytes), bytesNow: max(existing?.bytesNow ?? 0, alert.measurement.bytes),
                reason: .spike(bytes: bytes, seconds: window), action: .clean, path: alert.measurement.path
            )
        }

        let all = Array(items.values)
        var categoryDeltas: [GrowthCategory: Int64] = [:]
        for item in all { categoryDeltas[item.category, default: 0] += item.delta }
        let drop = freeSpaceDrop(freeHistory, since: since) ?? report.freeSpaceChange.map { -$0 } ?? 0
        let explained = all.reduce(Int64(0)) { $0 + $1.delta }
        return GrowthFeed(
            days: days, since: report.baseline?.scannedAt ?? since, freeSpaceDrop: drop, items: all,
            categoryDeltas: categoryDeltas, unexplainedBytes: drop - explained
        )
    }

    /// Free space lost between the first sample of the period and the latest one.
    private static func freeSpaceDrop(_ samples: [FreeSample], since: Date) -> Int64? {
        let window = samples.filter { $0.date >= since }
        guard window.count > 1, let first = window.first, let last = window.last else { return nil }
        return first.availableBytes - last.availableBytes
    }

    static func loadAcknowledgements() -> [String: Int64] {
        (UserDefaults.standard.dictionary(forKey: acknowledgementsKey) ?? [:]).compactMapValues { ($0 as? NSNumber)?.int64Value }
    }

    static func saveAcknowledgements(_ acknowledged: [String: Int64]) {
        UserDefaults.standard.set(acknowledged.mapValues { NSNumber(value: $0) }, forKey: acknowledgementsKey)
    }
}
