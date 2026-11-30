import AppKit
import DiskCareCore
import Observation
import SwiftUI
import UserNotifications

/// Scan history, growth over the last days, the reconciled growth feed and live growth alerts from FSEvents.
@MainActor
@Observable
final class GrowthModel {
    let days: Int
    private(set) var errorMessage: String?
    /// Folders DiskCare deleted since the last recorded scan: their rows are left out of the feed (not of the
    /// history) until the next full scan measures the result.
    @ObservationIgnored private var cleanedPaths: Set<String> = []
    /// Growth notifications (abnormal growth, new worktrees); the feed and alerts are recorded either way.
    var notificationsEnabled = true
    /// Everything that changed over `days`, reconciled with free space; nil until history has been read.
    private(set) var feed: GrowthFeed? { didSet { visibleCache = nil } }
    /// Feed item id → its size when the user chose "Ignore" (kept in the history store).
    private(set) var acknowledged: [String: Int64] = [:] { didSet { visibleCache = nil } }
    /// `visible(at:)` and `abnormalCount(at:)` of the current feed: the menu bar label, the popover and the
    /// Overview ask for them on every update. Not observed: it only mirrors `feed` and `acknowledged`.
    @ObservationIgnored private var visibleCache: (sensitivity: GrowthSensitivity, visible: GrowthFeed.Visible?, abnormal: Int)?
    /// What the feed builder needs from the rest of the app: the latest cache scan (titles, folders,
    /// cleanability) and the Prevention checks already satisfied.
    @ObservationIgnored var feedInputs: @MainActor () async -> (caches: CacheReport?, satisfiedChecks: Set<String>) = { (nil, []) }
    /// Live alerts and their minimum growth follow this; changing it restarts the watcher.
    var sensitivity: GrowthSensitivity = .default {
        didSet {
            guard sensitivity != oldValue, let watched else { return }
            stopWatching()
            // Only new events: replaying the last batch would alert again about growth already reported.
            startWatching(watched.report, excludedPaths: watched.excludedPaths, replay: false)
        }
    }

    @ObservationIgnored private let store: HistoryStore?
    @ObservationIgnored private var watcher: GrowthWatcher?
    /// New linked worktrees of every scanned repository (their `.git` directories, wherever they are).
    @ObservationIgnored private var worktreeWatcher: WorktreeWatcher? {
        didSet { relay.target = worktreeWatcher }
    }
    /// The growth watcher's stream also feeds the worktree watcher (one wakeup per batch, not two).
    @ObservationIgnored private let relay = BatchRelay()
    @ObservationIgnored private var watched: (report: ScanReport, excludedPaths: Set<String>)?
    /// Bumped by every stop or restart: a watcher that finishes starting late is discarded.
    @ObservationIgnored private var watcherGeneration = 0
    @ObservationIgnored private var worktreeWatcherGeneration = 0
    /// Repositories the worktree watcher was (or is being) started for, and the folders the growth stream covers.
    @ObservationIgnored private var worktreeWatcherKey: (repositories: Set<String>, covered: [String])?
    /// Holds (a running scan) plus history writes in flight: rebuilds wait until it drops to zero, so a
    /// scan that records projects, Docker and caches rebuilds the feed once.
    @ObservationIgnored private var holds = 0
    @ObservationIgnored private var rebuildWanted = false
    @ObservationIgnored private var pendingRebuild: Task<Void, Never>?
    @ObservationIgnored private var lastWrite: Task<Void, Never>?
    /// Free space when a sample last rebuilt the feed (`record(_:)`).
    @ObservationIgnored private var lastSampleRebuild: (date: Date, freeBytes: Int64)?
    /// The smallest change the feed lists at any sensitivity.
    private static let feedRebuildFreeChange: Int64 = 100_000_000
    /// Last live notification per folder.
    @ObservationIgnored private var notifiedAt: [String: Date] = [:]
    private static let notificationCooldown: TimeInterval = 3600
    /// Acknowledgements from before they moved into the history store (temporary adapter).
    private static let legacyAcknowledgementsKey = "growthAcknowledgements"

    init(store: HistoryStore? = try? HistoryStore(), days: Int = 7) {
        self.store = store
        self.days = days
        if store == nil { errorMessage = L("History database unavailable", "Không mở được cơ sở dữ liệu lịch sử") }
        migrateAcknowledgements()
        acknowledged = (try? store?.acknowledgements()) ?? [:]
        reload()
    }

    /// Call after every completed scan: records it, refreshes the growth list and
    /// (re)starts live watching of the scanned roots.
    /// - Parameter forgetCleaned: false for a scan that started before the last cleanup ended (it may have
    ///   measured the deleted folders): their rows stay hidden.
    func didScan(_ report: ScanReport, freeBytes: Int64?, dockerBytes: Int64? = nil, excludedPaths: Set<String> = [], forgetCleaned: Bool = true) {
        if forgetCleaned { cleanedPaths.removeAll() }
        record(L("scan", "lần quét")) { _ = try $0.record(report: report, freeBytes: freeBytes, dockerBytes: dockerBytes) }
        startWatching(report, excludedPaths: excludedPaths)
    }

    /// Records cache entry and per-app data sizes after a cache scan.
    func didScanCaches(_ report: CacheReport) {
        record(L("cache sizes", "dung lượng cache")) { _ = try $0.record(caches: report) }
    }

    /// Records Docker object sizes after a Docker scan.
    func didScanDocker(_ report: DockerReport) {
        record("Docker") { try $0.record(docker: report) }
    }

    /// Records the folders a completed exploration found (cancelled ones are skipped by the store).
    /// - Parameter forgetEarlier: the explorer read different folders before (the project scan's coverage changed).
    func didExplain(_ explanation: DiskExplanation, forgetEarlier: Bool = false) {
        record(L("exploration", "lần phân tích")) { store in
            if forgetEarlier { try store.forgetObjectScans(.home) }
            try store.record(explanation: explanation)
        }
    }

    /// Writes to the store off the main thread, then reloads history and the feed (coalesced).
    private func record(_ what: String, _ write: @escaping @Sendable (HistoryStore) throws -> Void) {
        guard let store else { return }
        hold()
        Task {
            do {
                try await Task.detached(priority: .utility) { try write(store) }.value
            } catch {
                errorMessage = L("Could not record \(what): \(error)", "Không ghi được \(what): \(error)")
            }
            rebuildWanted = true
            release()
        }
    }

    /// Defers feed rebuilds (e.g. for the length of a scan) until the matching `release()`.
    func hold() { holds += 1 }

    func release() {
        holds = max(0, holds - 1)
        if holds == 0, rebuildWanted { reload() }
    }

    /// Records a periodic free-space sample and returns the updated trend.
    func record(_ sample: FreeSample) async -> SpaceForecast? {
        guard let store else { return nil }
        do {
            let forecast = try await Task.detached(priority: .utility) {
                try store.record(sample: sample)
                return SpaceForecast.make(samples: try store.freeSamples(since: sample.date.addingTimeInterval(-14 * 86_400)), now: sample.date)
            }.value
            // The feed reconciles against free space: rebuild when it moved enough to show, or hourly.
            let free = sample.importantBytes ?? sample.availableBytes
            let moved = lastSampleRebuild.map { abs($0.freeBytes - free) >= Self.feedRebuildFreeChange } ?? true
            if moved || feed == nil || sample.date.timeIntervalSince(lastSampleRebuild?.date ?? .distantPast) >= 3600 {
                lastSampleRebuild = (sample.date, free)
                rebuildFeed()
            }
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
        rebuildFeed()
    }

    /// Starts FSEvents watching, or refreshes baselines when the roots did not change. The watchers are
    /// created and started off the main thread (starting a stream with a replay and checking every
    /// repository's `.git` takes tens of milliseconds).
    func startWatching(_ report: ScanReport, excludedPaths: Set<String> = [], replay: Bool = true) {
        watched = (report, excludedPaths)
        let paths = GrowthWatcher.watchPaths(for: report, excludedPaths: excludedPaths)
        startWatchingWorktrees(report, covered: paths)
        if let watcher, watcher.watchedPaths == paths {
            watcher.update(report: report)
            return
        }
        stopGrowthWatcher()
        var configuration = GrowthWatcher.Configuration(sensitivity: sensitivity)
        configuration.replayFromLastRun = replay
        let generation = watcherGeneration, store = store, settings = configuration, relay = relay
        let onAlert: @Sendable (GrowthWatcher.Alert) -> Void = { [weak self] alert in
            Task { @MainActor in self?.handle(alert) }
        }
        Task {
            let started = await Task.detached(priority: .utility) { () -> GrowthWatcher? in
                let watcher = GrowthWatcher(report: report, configuration: settings, excludedPaths: excludedPaths, history: store,
                                            onBatch: relay.forward, onAlert: onAlert)
                return watcher.start() ? watcher : nil
            }.value
            // Stopped or restarted meanwhile.
            guard generation == watcherGeneration else { started?.stop(); return }
            watcher = started
            // Nothing feeds the worktree watcher then: it watches every repository itself.
            if started == nil { startWatchingWorktrees(report, covered: []) }
        }
    }

    func stopWatching() {
        stopGrowthWatcher()
        worktreeWatcherGeneration += 1
        worktreeWatcherKey = nil
        worktreeWatcher?.stop()
        worktreeWatcher = nil
    }

    private func stopGrowthWatcher() {
        watcherGeneration += 1
        watcher?.stop()
        watcher = nil
    }

    /// Watches the main checkout of every scanned repository for new worktrees (restarted when the set changes).
    /// Repositories inside `covered` get their events from the growth watcher's stream.
    private func startWatchingWorktrees(_ report: ScanReport, covered: [String]) {
        let mains = Set(report.workspaces.filter { $0.kind == .repository }.map(\.path) + (report.repositories ?? []).map(\.mainPath))
        let normalized = Set(mains.map(ScanOptions.normalize))
        if let key = worktreeWatcherKey, key.repositories == normalized, key.covered == covered { return }
        worktreeWatcherKey = (normalized, covered)
        worktreeWatcherGeneration += 1
        worktreeWatcher?.stop()
        worktreeWatcher = nil
        guard !mains.isEmpty else { return }
        let generation = worktreeWatcherGeneration
        let onAdded: @Sendable (WorktreeWatcher.Event) -> Void = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        Task {
            let started = await Task.detached(priority: .utility) { () -> WorktreeWatcher? in
                let watcher = WorktreeWatcher(repositories: Array(mains), coveredPaths: covered, onAdded: onAdded)
                return watcher.start() ? watcher : nil
            }.value
            guard generation == worktreeWatcherGeneration else { started?.stop(); return }
            worktreeWatcher = started
            // Not started (no readable .git yet…): the next scan or restart tries again.
            if started == nil { worktreeWatcherKey = nil }
        }
    }

    /// A worktree settled: worth a row and a notification when it is as large as a listed change.
    private func handle(_ event: WorktreeWatcher.Event) {
        guard event.bytes >= sensitivity.listMinimumBytes else { return }
        handle(event.alert)
    }

    // MARK: Feed

    /// After a cleanup: rows of these deleted folders go, repository rows shrink (badge, verdict and menu bar follow).
    func didClean(paths: Set<String>) {
        guard !paths.isEmpty else { return }
        cleanedPaths.formUnion(paths)
        feed = feed?.removing(paths: paths)
    }

    /// Hides an item until it grows by the sensitivity's list minimum again.
    func acknowledge(_ item: GrowthFeedItem) {
        acknowledged[item.id] = item.bytesNow
        let id = item.id, bytes = item.bytesNow
        write { try $0.acknowledge(id: id, bytes: bytes) }
    }

    func clearAcknowledgements() {
        acknowledged.removeAll()
        write { try $0.clearAcknowledgements() }
    }

    /// A small store write off the main thread that does not change the feed itself. Writes run in
    /// order (an Ignore right after "Show again" must not be undone).
    private func write(_ change: @escaping @Sendable (HistoryStore) throws -> Void) {
        guard let store else { return }
        let previous = lastWrite
        lastWrite = Task.detached(priority: .utility) {
            await previous?.value
            try? change(store)
        }
    }

    /// Rows to show at a sensitivity, with ignored items left out.
    func visible(at sensitivity: GrowthSensitivity) -> GrowthFeed.Visible? {
        cached(at: sensitivity).visible
    }

    /// Shown rows marked abnormal, plus a large unknown source: the Overview badge and the menu bar warning.
    func abnormalCount(at sensitivity: GrowthSensitivity) -> Int {
        cached(at: sensitivity).abnormal
    }

    private func cached(at sensitivity: GrowthSensitivity) -> (visible: GrowthFeed.Visible?, abnormal: Int) {
        // Registers the observation of what the cache depends on.
        _ = (feed, acknowledged)
        if let cache = visibleCache, cache.sensitivity == sensitivity { return (cache.visible, cache.abnormal) }
        let visible = feed?.visible(at: sensitivity, acknowledged: acknowledged)
        let abnormal = (visible?.shown.filter { $0.isAbnormal(at: sensitivity) }.count ?? 0)
            + (unknownSourceBytes(at: sensitivity) == nil ? 0 : 1)
        visibleCache = (sensitivity, visible, abnormal)
        return (visible, abnormal)
    }

    /// Acknowledgement id of the unknown source ("Ignore" on its abnormal row).
    static let unknownSourceID = "unknown-source"

    /// Lost free space no item explains, when it is as large as a new abnormal item and not ignored.
    func unknownSourceBytes(at sensitivity: GrowthSensitivity) -> Int64? {
        guard let feed, feed.freeSpaceCoversBaseline, feed.unexplainedBytes >= sensitivity.newItemBytes else { return nil }
        if let ignored = acknowledged[Self.unknownSourceID], feed.unexplainedBytes - ignored < sensitivity.listMinimumBytes { return nil }
        return feed.unexplainedBytes
    }

    /// Hides the unknown source until it grows by the sensitivity's list minimum again.
    func acknowledgeUnknownSource(_ bytes: Int64) {
        acknowledged[Self.unknownSourceID] = bytes
        let id = Self.unknownSourceID
        write { try $0.acknowledge(id: id, bytes: bytes) }
    }

    /// Rebuilds the feed from history off the main thread (after recordings and live alerts), at most once
    /// per burst: deferred while held, then debounced. The sensitivity only filters it (`visible(at:)`).
    func rebuildFeed() {
        guard let store else { return }
        guard holds == 0 else {
            rebuildWanted = true
            return
        }
        rebuildWanted = false
        pendingRebuild?.cancel()
        let days = days
        pendingRebuild = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let inputs = await feedInputs()
            guard !Task.isCancelled else { return }
            do {
                let feed = try await Task.detached(priority: .utility) {
                    try GrowthFeedBuilder.build(store, days: days, cacheReport: inputs.caches, satisfiedChecks: inputs.satisfiedChecks)
                }.value
                if !Task.isCancelled { self.feed = feed.removing(paths: cleanedPaths) }
            } catch {
                errorMessage = L("Could not build the growth list: \(error)", "Không dựng được danh sách biến động: \(error)")
            }
        }
    }

    /// Moves "Ignore" choices kept in UserDefaults by the temporary adapter into the store, once.
    private func migrateAcknowledgements() {
        let defaults = UserDefaults.standard
        guard let store, let legacy = defaults.dictionary(forKey: Self.legacyAcknowledgementsKey) else { return }
        for (id, value) in legacy {
            if let bytes = (value as? NSNumber)?.int64Value { try? store.acknowledge(id: id, bytes: bytes) }
        }
        defaults.removeObject(forKey: Self.legacyAcknowledgementsKey)
    }

    private func handle(_ alert: GrowthWatcher.Alert) {
        guard let store else { return }
        Task {
            try? await Task.detached(priority: .utility) { try store.recordAlert(alert) }.value
            rebuildFeed()
        }

        guard notificationsEnabled else { return }
        // One notification per folder within the cooldown, whatever restarts or replays the watcher.
        let path = alert.measurement.path, now = Date()
        if let last = notifiedAt[path], now.timeIntervalSince(last) < Self.notificationCooldown { return }
        notifiedAt[path] = now

        let content = UNMutableNotificationContent()
        content.title = alert.localizedTitle
        content.body = alert.localizedMessage
        content.sound = .default
        DiskCareLog.alerts.notice("Sent growth notification for \(path, privacy: .private)")
        let request = UNNotificationRequest(identifier: "growth:\(alert.measurement.path)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

/// Hands FSEvents batches from the growth watcher's queue to the current worktree watcher.
private final class BatchRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var current: WorktreeWatcher?

    var target: WorktreeWatcher? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func forward(_ batch: FSEventBatch) {
        target?.ingest(batch)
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
        if case .worktreeAdded(let count) = reason {
            let repository = GitInspector.mainRepository(ofWorktree: measurement.path).map { ($0 as NSString).lastPathComponent } ?? name
            return L("\(repository) just added worktree #\(count) (+\(ByteFormat.string(measurement.bytes)))",
                     "\(repository) vừa thêm worktree thứ \(count) (+\(ByteFormat.string(measurement.bytes)))")
        }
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
        case .worktreeAdded:
            return L("\(name) takes \(now), mostly build folders and dependencies duplicated from the other worktrees. See Details › Worktrees.",
                     "\(name) chiếm \(now), phần lớn là thư mục build và dependency nhân bản từ các worktree khác. Xem Chi tiết › Worktree.")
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
