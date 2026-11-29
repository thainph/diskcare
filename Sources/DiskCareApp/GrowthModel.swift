import AppKit
import DiskCareCore
import Observation
import SwiftUI
import UserNotifications

/// Scan history, growth over the last days, the reconciled growth feed and live growth alerts from FSEvents.
@MainActor
@Observable
final class GrowthModel {
    struct LiveAlert: Identifiable {
        let id = UUID()
        let alert: GrowthWatcher.Alert
        let date: Date
    }

    let days: Int
    /// Days of periodic free-space samples kept for the History chart.
    let historyDays: Int
    private(set) var report: GrowthReport?
    /// Periodic free-space samples of the last `historyDays`, oldest first.
    private(set) var freeHistory: [FreeSample] = []
    private(set) var liveAlerts: [LiveAlert] = []
    private(set) var errorMessage: String?
    /// Everything that grew over `days`, reconciled with free space; nil before two scans can be compared.
    private(set) var feed: GrowthFeed?
    /// Feed item id → its size when the user chose "Ignore".
    private(set) var acknowledged: [String: Int64] = GrowthFeedAdapter.loadAcknowledgements()
    /// Display name and folder of a cache entry id, for feed rows.
    @ObservationIgnored var cacheInfo: @MainActor (String) -> (title: String, path: String?)? = { _ in nil }
    @ObservationIgnored private var artifactGrowth: [GrowthEntry] = []
    @ObservationIgnored private var cacheGrowth: [GrowthSource] = []

    @ObservationIgnored private let store: HistoryStore?
    @ObservationIgnored private var watcher: GrowthWatcher?
    @ObservationIgnored private let configuration: GrowthWatcher.Configuration

    init(
        store: HistoryStore? = try? HistoryStore(),
        days: Int = 7,
        historyDays: Int = 30,
        configuration: GrowthWatcher.Configuration = GrowthWatcher.Configuration()
    ) {
        self.store = store
        self.days = days
        self.historyDays = historyDays
        self.configuration = configuration
        if store == nil { errorMessage = L("History database unavailable", "Không mở được cơ sở dữ liệu lịch sử") }
        reload()
    }

    /// Call after every completed scan: records it, refreshes the growth list and
    /// (re)starts live watching of the scanned roots.
    func didScan(_ report: ScanReport, freeBytes: Int64?, dockerBytes: Int64? = nil, excludedPaths: Set<String> = []) {
        guard let store else { return }
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    _ = try store.record(report: report, freeBytes: freeBytes, dockerBytes: dockerBytes)
                }.value
            } catch {
                errorMessage = L("Could not record scan: \(error)", "Không ghi được lần quét: \(error)")
            }
            reload()
        }
        startWatching(report, excludedPaths: excludedPaths)
    }

    /// Records cache entry sizes after a cache scan (history for growth alerts).
    func didScanCaches(_ report: CacheReport) {
        guard let store else { return }
        Task {
            do {
                try await Task.detached(priority: .utility) { _ = try store.record(caches: report) }.value
            } catch {
                errorMessage = L("Could not record cache sizes: \(error)", "Không ghi được dung lượng cache: \(error)")
            }
            reload()
        }
    }

    /// Records a periodic free-space sample and returns the updated trend.
    func record(_ sample: FreeSample) async -> SpaceForecast? {
        guard let store else { return nil }
        do {
            let forecast = try await Task.detached(priority: .utility) {
                try store.record(sample: sample)
                return SpaceForecast.make(samples: try store.freeSamples(since: sample.date.addingTimeInterval(-14 * 86_400)), now: sample.date)
            }.value
            let start = sample.date.addingTimeInterval(-Double(historyDays) * 86_400)
            freeHistory = freeHistory.filter { $0.date >= start } + [sample]
            rebuildFeed()
            return forecast
        } catch {
            errorMessage = L("Could not record free space: \(error)", "Không ghi được dung lượng trống: \(error)")
            return nil
        }
    }

    /// Artifacts and caches that grew the most over the period, for notifications.
    func fastestGrowing(limit: Int = 3) async -> [GrowthSource] {
        guard let store else { return [] }
        let days = days
        return (try? await Task.detached(priority: .utility) {
            try GrowthAnalyzer.fastestGrowing(store, days: days, limit: limit)
        }.value) ?? []
    }

    func reload() {
        guard let store else { return }
        let days = days, historyDays = historyDays
        Task {
            do {
                let loaded = try await Task.detached(priority: .utility) {
                    let now = Date()
                    let report = try GrowthAnalyzer.analyze(store, days: days, now: now)
                    let artifacts = try report.latest.flatMap { latest in
                        try report.baseline.map { try store.growth(from: $0, to: latest, minimumBytes: 1) }
                    } ?? []
                    return (
                        report: report,
                        history: try store.freeSamples(since: now.addingTimeInterval(-Double(historyDays) * 86_400)),
                        artifacts: artifacts,
                        caches: try store.cacheGrowth(since: now.addingTimeInterval(-Double(days) * 86_400), minimumBytes: 1)
                    )
                }.value
                report = loaded.report
                freeHistory = loaded.history
                artifactGrowth = loaded.artifacts
                cacheGrowth = loaded.caches
                rebuildFeed()
            } catch {
                errorMessage = L("Could not read history: \(error)", "Không đọc được lịch sử: \(error)")
            }
        }
    }

    /// Starts FSEvents watching, or refreshes baselines when the roots did not change.
    func startWatching(_ report: ScanReport, excludedPaths: Set<String> = []) {
        if let watcher, watcher.roots == report.roots {
            watcher.update(report: report)
            return
        }
        stopWatching()
        let watcher = GrowthWatcher(
            report: report, configuration: configuration, excludedPaths: excludedPaths, history: store
        ) { [weak self] alert in
            Task { @MainActor in self?.handle(alert) }
        }
        if watcher.start() { self.watcher = watcher }
    }

    func stopWatching() {
        watcher?.stop()
        watcher = nil
    }

    func dismissAlerts() {
        liveAlerts.removeAll()
        rebuildFeed()
    }

    // MARK: Feed

    /// Hides an item until it grows by the sensitivity's list minimum again.
    func acknowledge(_ item: GrowthFeedItem) {
        acknowledged[item.id] = item.bytesNow
        GrowthFeedAdapter.saveAcknowledgements(acknowledged)
    }

    func clearAcknowledgements() {
        acknowledged.removeAll()
        GrowthFeedAdapter.saveAcknowledgements(acknowledged)
    }

    /// Rows to show at a sensitivity, with ignored items left out.
    func visible(at sensitivity: GrowthSensitivity) -> GrowthFeed.Visible? {
        feed?.visible(at: sensitivity, acknowledged: acknowledged)
    }

    /// Shown rows marked abnormal: the Overview badge and the menu bar warning.
    func abnormalCount(at sensitivity: GrowthSensitivity) -> Int {
        visible(at: sensitivity)?.shown.filter { $0.isAbnormal(at: sensitivity) }.count ?? 0
    }

    /// Recomputes the feed from the latest history (also after a new cache scan or live alert).
    func rebuildFeed() {
        feed = GrowthFeedAdapter.feed(
            report: report, artifacts: artifactGrowth, caches: cacheGrowth, freeHistory: freeHistory,
            liveAlerts: liveAlerts.map(\.alert), days: days, cacheInfo: cacheInfo
        )
    }

    private func handle(_ alert: GrowthWatcher.Alert) {
        liveAlerts.insert(LiveAlert(alert: alert, date: Date()), at: 0)
        if liveAlerts.count > 5 { liveAlerts.removeLast(liveAlerts.count - 5) }
        rebuildFeed()

        let content = UNMutableNotificationContent()
        content.title = alert.localizedTitle
        content.body = alert.localizedMessage
        content.sound = .default
        let request = UNNotificationRequest(identifier: "growth:\(alert.measurement.path)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

/// Icon-only button revealing `path` in Finder, labelled for VoiceOver.
struct RevealInFinderButton: View {
    let path: String

    var body: some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } label: {
            Image(systemName: "magnifyingglass").frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(L("Reveal in Finder", "Hiện trong Finder"))
        .accessibilityLabel(L("Reveal \(path.abbreviatingHome) in Finder", "Hiện \(path.abbreviatingHome) trong Finder"))
    }
}

extension GrowthWatcher.Alert {
    /// `alert.title` in the interface language.
    var localizedTitle: String {
        let name = URL(fileURLWithPath: measurement.path).lastPathComponent
        return L("\(name) is growing fast", "\(name) đang tăng nhanh")
    }

    /// `alert.message` in the interface language.
    var localizedMessage: String {
        let name = measurement.path.abbreviatingHome
        let now = ByteFormat.string(measurement.bytes)
        switch reason {
        case .crossedSize(let threshold):
            return L("\(name) is now \(now) (over \(ByteFormat.string(threshold))).",
                     "\(name) hiện đã \(now) (vượt \(ByteFormat.string(threshold))).")
        case .fastGrowth(let bytes, let window):
            let minutes = Int((window / 60).rounded())
            let period = minutes >= 60 && minutes % 60 == 0
                ? L("\(minutes / 60)h", "\(minutes / 60) giờ") : L("\(minutes) min", "\(minutes) phút")
            return L("\(name) grew \(ByteFormat.string(bytes)) in the last \(period), now \(now).",
                     "\(name) tăng \(ByteFormat.string(bytes)) trong \(period) qua, hiện \(now).")
        }
    }
}

/// "+1.2 GB" / "−300 MB".
func signedBytes(_ bytes: Int64) -> String {
    bytes < 0 ? "−" + ByteFormat.string(-bytes) : "+" + ByteFormat.string(bytes)
}

/// Last `components` path components: enough to recognise a folder without the full path.
func shortPath(_ path: String, components: Int = 3) -> String {
    path.split(separator: "/").suffix(components).joined(separator: "/")
}
