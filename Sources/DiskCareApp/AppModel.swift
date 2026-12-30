import AppKit
import DiskCareCore
import Foundation
import Observation
import UserNotifications

/// App state: latest scans, cleanup plan, background schedule and notifications.
@MainActor
@Observable
final class AppModel {
    let settings: AppSettings
    /// Scan history, 7-day growth and the live FSEvents growth watcher.
    let growth = GrowthModel()
    /// "Where is the space?": large folders outside projects and caches.
    let explain = ExplainModel()
    /// Global developer caches (~/Library/Caches, ~/.cache, package manager stores…).
    @ObservationIgnored private(set) lazy var caches = CachesModel(
        scanRoots: { [weak self] in self?.cacheScanRoots ?? [NSHomeDirectory()] },
        terraformDirs: { [weak self] in self?.report.map { $0.artifacts.filter { $0.kind == .terraform }.map(\.path) } },
        onScanned: { [weak self] report in self?.growth.didScanCaches(report) }
    )

    /// The latest project scan. Assigning an equal report changes nothing (no re-render); any other one,
    /// including worktree discovery and the cleanup's local patch (same `scannedAt`), bumps `reportRevision`
    /// and rebuilds `projects` off the main thread.
    var report: ScanReport? {
        get { scanReport }
        set {
            guard newValue != scanReport else { return }
            scanReport = newValue
            reportRevision += 1
            refreshProjects()
        }
    }
    private var scanReport: ScanReport?
    @ObservationIgnored private(set) var reportRevision = 0
    /// Everything the Projects page and project cleanups derive from the report (`ProjectsSnapshot`).
    var projects = ProjectsSnapshot()
    @ObservationIgnored var pendingProjectsKey: ProjectsSnapshot.Key?
    @ObservationIgnored var projectsTask: Task<Void, Never>?
    /// What the last project scan of this session covered (exclusions for the explorer and the watcher).
    @ObservationIgnored private(set) var scanScope: HomeScanScope?
    var dockerReport: DockerReport?
    private(set) var space: VolumeSpace?
    /// Trend of the periodic free-space samples (nil until there are enough).
    private(set) var forecast: SpaceForecast?
    private(set) var lastScanAt: Date?
    private(set) var isScanning = false
    /// Stored rather than derived from `cleanupProgress`, so views that only disable buttons do not
    /// re-render with every progress update.
    private(set) var isCleaning = false
    /// The cleanup running now: what is done, what is being deleted, what was freed (`CleanupRun.swift`).
    var cleanupProgress: CleanupProgress? {
        didSet { if (cleanupProgress != nil) != isCleaning { isCleaning = cleanupProgress != nil } }
    }
    /// How the last cleanup ended; each new one is posted to `activity` (bottom bar, Overview, menu).
    var cleanupResult: CleanupResult? {
        didSet { if let cleanupResult, cleanupResult.id != oldValue?.id { activity.post(cleanupResult.notice) } }
    }
    /// Running long actions and the notices of finished ones (`Activity.swift`).
    let activity = ActivityCenter()
    @ObservationIgnored var cleanupControls: [CleanupControl] = []
    /// The last cleanup's project outcomes and when its deletions ended: re-applied to the report of a scan
    /// that started before then (`performScan`).
    @ObservationIgnored var lastCleanup: (endedAt: Date, outcomes: [CleanupOutcome])?
    /// Project paths the last cleanup removed, shown as deleted until the projects snapshot that no longer
    /// lists them is applied (it is built in the background).
    var recentlyCleaned: (paths: Set<String>, revision: Int)?
    /// Build folders ticked on the Projects page (artifact paths), kept across rescans by path.
    var selectedPlanPaths: Set<String> = []
    /// Worktrees ticked on the Projects page (paths).
    var worktreeSelection: Set<String> = []
    /// Repository cards expanded on the Projects page (main checkout or repository paths).
    var expandedRepositories: Set<String> = []
    /// Long worktree sections opened past their first rows ("Show N more"), by section id.
    var expandedWorktreeSections: Set<String> = []
    /// The last worktree ticked by hand: a shift-click selects the rows between it and the clicked one.
    @ObservationIgnored var worktreeSelectionAnchor: String?
    /// Repository card to scroll to once (an abnormal row's "Show").
    var worktreeFocus: String?
    /// Docker parts ticked on the Docker page; the build cache is preselected.
    var dockerSelection = DockerCleanupSelection()
    /// Safe cache ids already offered once (ticked or not), so a rescan does not tick them again.
    @ObservationIgnored var seenSafeCacheIDs: Set<String> = []
    @ObservationIgnored var sawDockerBuildCache = false
    /// The review sheet: exactly what one confirmation cleans.
    var reviewRequest: ReviewRequest?
    /// Prevention checks, shown inline where they help (repository cards, Caches, Docker).
    let doctor = DoctorModel()

    // Selection state exposed as key paths (`$model[planSelected: path]`). Closure-based
    // `Binding(get:set:)` of Bool crashes the Swift 6.3 optimizer with the macOS 26 SDK.

    subscript(planSelected path: String) -> Bool {
        get { selectedPlanPaths.contains(path) }
        set { if newValue { selectedPlanPaths.insert(path) } else { selectedPlanPaths.remove(path) } }
    }

    var selectedSection: MainSection? = .overview {
        didSet { if selectedSection == nil { selectedSection = oldValue } }
    }

    private var scheduler: NSBackgroundActivityScheduler?
    @ObservationIgnored private var spaceMonitor: CoalescingTimer?
    @ObservationIgnored var didStart = false
    private static let spaceAlertState = "spaceAlertState"
    /// `userInfo` key of a notification's click action; `smartCleanAction` opens the Smart Clean review.
    nonisolated static let notificationAction = "action"
    nonisolated static let smartCleanAction = "smartClean"
    /// Free space and known bytes at the last exploration (`ExploreTrigger`).
    private static let exploreBaseline = "exploreBaseline"
    /// Project scan roots and exclusions of the last recorded exploration.
    private static let exploredCoverage = "exploredCoverage"
    /// Free space fell without explanation since the last exploration: the Rest page explores when it shows.
    private static let explainWanted = "explainWanted"
    /// Kept in UserDefaults across launches; observed by the Rest page, which explores when it shows or is shown.
    private(set) var isExplainWanted = UserDefaults.standard.bool(forKey: AppModel.explainWanted) {
        didSet { UserDefaults.standard.set(isExplainWanted, forKey: Self.explainWanted) }
    }
    /// Free-space check interval: resource values only, no scanning. The system may fire it up to
    /// `spaceCheckLeeway` late to batch the wakeup with others.
    static let spaceCheckInterval: TimeInterval = 15 * 60
    static let spaceCheckLeeway: TimeInterval = 3 * 60

    init(settings: AppSettings) {
        self.settings = settings
        refreshFreeSpace()
        growth.sensitivity = settings.growthSensitivity
        doctor.history = growth.store
        growth.feedInputs = { [weak self] in
            guard let self else { return (nil, []) }
            return (caches.report, await satisfiedChecks())
        }
        settings.didChangeGrowthSensitivity = { [weak self] in self?.growth.sensitivity = $0 }
        settings.didChangeProjectCriteria = { [weak self] in self?.refreshProjects() }
        growth.notificationsEnabled = settings.notifyGrowth
        settings.didChangeNotifyGrowth = { [weak self] in self?.growth.notificationsEnabled = $0 }
        // Persist the FSEvents position so changes made while the app is closed are replayed next launch.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.growth.stopWatching() }
        }
        // "System" language follows the macOS preferred languages.
        NotificationCenter.default.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                AppLanguage.invalidate()
                // Row wording is part of the projects snapshot.
                self?.refreshProjects()
            }
        }
        // Scans deferred on battery or in Low Power Mode catch up when it ends.
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scanIfDue() }
        }
        // A Mac that sleeps a lot misses scheduled scans: catch up after wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                LaunchAtLogin.shared.refresh()
                self?.scanIfDue()
            }
        }
    }

    // MARK: Snapshot

    /// Last results, restored at launch so the UI is useful immediately without a full rescan.
    private struct Snapshot: Codable, Sendable {
        var report: ScanReport?
        var docker: DockerReport?
        var caches: CacheReport?
        /// The last disk explanation. Valid only when scan coverage matches `exploredCoverage` UserDefaults.
        var explanation: DiskExplanation?
    }

    private static var snapshotURL: URL {
        URL(fileURLWithPath: SupportDirectory.path).appendingPathComponent("last-scan.json")
    }

    func saveSnapshot() {
        let snapshot = Snapshot(report: report, docker: dockerReport, caches: caches.report, explanation: explain.explanation)
        let url = Self.snapshotURL
        Task.detached(priority: .background) {
            try? DurableFile.writeJSON(snapshot, to: url.path)
        }
    }

    /// Returns the age of the restored data, or nil when nothing was saved. Reads and decodes off the main
    /// thread; the projects snapshot is built in the background too.
    @discardableResult
    func restoreSnapshot() async -> TimeInterval? {
        let url = Self.snapshotURL
        let restored = await Task.detached(priority: .userInitiated) { () -> Snapshot? in
            DurableFile.loadJSON(Snapshot.self, from: url.path)
        }.value
        guard let snapshot = restored else { return nil }
        // A scan that finished meanwhile is newer.
        if report == nil { report = snapshot.report }
        if dockerReport == nil { dockerReport = snapshot.docker }
        if let caches = snapshot.caches { self.caches.restore(caches) }
        preselectSafe()
        doctor.refreshIfNeeded(report: report, caches: self.caches.report)
        if lastScanAt == nil { lastScanAt = snapshot.report?.scannedAt }
        let scope = await settings.scanScopeInBackground()
        if let report { growth.startWatching(report, excludedPaths: scope.excludedPaths) }
        // Restore saved explanation when scan coverage hasn't changed: avoids "System & not measured"
        // inflation from /Applications and exploredBytes being missing after every relaunch.
        if let explanation = snapshot.explanation {
            let roots = report?.roots ?? [NSHomeDirectory()]
            let coverage = (roots + ["exclude:"] + scope.userExcluded.sorted()).joined(separator: "\n")
            if UserDefaults.standard.string(forKey: Self.exploredCoverage) == coverage {
                explain.restore(explanation)
            }
        }
        // Cache titles for feed rows are known now.
        growth.rebuildFeed()
        return lastScanAt.map { Date().timeIntervalSince($0) }
    }

    /// Docker build cache: rebuilt on the next build, so it counts as safe.
    var dockerBuildCacheBytes: Int64 { dockerReport?.buildCacheBytes ?? 0 }
    var dockerImagesBytes: Int64 { dockerReport?.imagesBytes ?? 0 }
    var dockerImagesTitle: String { dockerReport?.imagesTitle ?? DockerReport.imagesTitle(images: 0, containers: 0) }

    /// What "Safe caches only" and the auto-clean take: caches re-created automatically and the Docker build cache.
    var safeCleanBytes: Int64 { (caches.report?.safeReclaimableBytes ?? 0) + dockerBuildCacheBytes }


    /// `df` free space; alerts use this.
    var freeBytes: Int64? { space?.availableBytes }
    var totalBytes: Int64? { space?.totalBytes }
    /// Purgeable space on top of `freeBytes`; nil when there is none worth showing.
    var purgeableBytes: Int64? { space.map(\.purgeableBytes).flatMap { $0 >= 1_000_000_000 ? $0 : nil } }

    var spaceLevel: SpaceLevel {
        guard let space else { return .ok }
        return settings.spaceThresholds.level(available: space.availableBytes, total: space.totalBytes)
    }

    var isLowOnSpace: Bool { spaceLevel != .ok }

    /// The effective low-space threshold for this disk (max of the GB and percentage settings).
    var lowSpaceThresholdBytes: Int64? {
        space.map { settings.spaceThresholds.lowBytes(total: $0.totalBytes) }
    }

    /// "Full in ~9 days" when the trend predicts a full disk within two weeks.
    var forecastText: String? {
        guard let days = forecast?.daysUntilFull, days < 14 else { return nil }
        return days < 1
            ? L("At the current rate the disk fills up within a day", "Với tốc độ hiện tại, ổ sẽ đầy trong vòng một ngày")
            : L("At the current rate the disk is full in ~\(Int(days.rounded())) days", "Với tốc độ hiện tại, ổ sẽ đầy sau ~\(Int(days.rounded())) ngày")
    }

    var scanStaleness: ScanStaleness {
        ScanFreshness.staleness(lastScan: lastScanAt)
    }

    /// "Last full scan: 3 days ago".
    var lastScanText: String {
        guard let lastScanAt else { return L("No full scan yet", "Chưa quét lần nào") }
        let age = Formatters.relative(lastScanAt)
        return L("Last full scan \(age)", "Quét gần nhất \(age)")
    }

    var menuTitle: String {
        freeBytes.map { ByteFormat.string($0) } ?? "DiskCare"
    }

    // MARK: Scanning

    /// Starts a scan. Automatic scans use `.background` (few threads, throttled disk I/O) so the Mac
    /// stays responsive; an explicit "Scan now" uses `.userInitiated`.
    func scan(priority: ScanPriority = .userInitiated) {
        guard !isScanning, !isCleaning else { return }
        Task {
            await performScan(priority: priority)
            // Automatic scans (launch, wake, power) may be followed by the Safe auto-clean.
            if priority == .background { autoCleanSafeIfDue() }
        }
    }

    /// What a running scan is doing, for the progress UI.
    struct ScanStatus: Equatable {
        var step: Int
        var totalSteps: Int
        var title: String
        var detail: String = ""

        var fraction: Double { Double(step - 1) / Double(max(1, totalSteps)) }
    }

    private(set) var scanStatus: ScanStatus?
    /// Views showing `scanStatus` on screen (`followsScanProgress`); the detail is not refreshed without one.
    @ObservationIgnored var scanProgressViewers = 0 {
        didSet { updateProgressTicker() }
    }
    /// The running scan's counters, and the once-a-second task copying them into `scanStatus.detail`: it only
    /// exists while a scan runs and a view shows it, so a background scan with the window closed never ticks.
    @ObservationIgnored private var scanProgress: ScanProgress?
    @ObservationIgnored private var progressTicker: Task<Void, Never>?

    private func updateProgressTicker() {
        let wanted = scanProgress != nil && scanProgressViewers > 0
        if wanted, progressTicker == nil {
            progressTicker = Task { [weak self] in
                while !Task.isCancelled {
                    guard let progress = self?.scanProgress else { return }
                    self?.refreshStatusDetail(progress)
                    try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(250))
                }
            }
        } else if !wanted, let ticker = progressTicker {
            ticker.cancel()
            progressTicker = nil
        }
    }

    /// Scans step by step — the home folder, then Docker, then caches — never several at once.
    func performScan(priority: ScanPriority) async {
        guard !isScanning, !isCleaning else { return }
        isScanning = true
        let startedAt = Date()
        // One feed rebuild for the whole scan, after projects, Docker and caches are recorded.
        growth.hold()
        let scope = await settings.scanScopeInBackground()
        let totalSteps = 4
        let progress = ScanProgress()
        // The file and repository counts, once a second and only while a window or the popover shows them.
        scanProgress = progress
        updateProgressTicker()
        defer {
            scanProgress = nil
            updateProgressTicker()
            scanStatus = nil
            isScanning = false
            growth.release()
        }

        scanStatus = ScanStatus(step: 1, totalSteps: totalSteps, title: L("Scanning your home folder", "Đang quét thư mục nhà"))
        let homeReport = await DiskAnalyzer.analyze(scope.scanOptions(priority: priority, progress: progress))
        // Worktrees of the scanned repositories: the ones the home scan skipped (outside home, or in an
        // excluded folder) are measured on their own.
        scanStatus = ScanStatus(step: 2, totalSteps: totalSteps, title: L("Finding worktrees", "Đang tìm worktree"))
        var discovered = await WorktreeDiscovery.discover(
            homeReport, skippedPaths: scope.excludedPaths, unreadablePaths: scope.unreadableForWorktrees,
            userExcluded: scope.userExcluded, squashCache: SquashMergeCache(), priority: priority, progress: progress
        )
        // A scan that started before the last cleanup ended may have measured what it deleted: drop it
        // again, and keep the cleaned rows out of the growth list.
        let measuredBeforeCleanup = lastCleanup.map { startedAt < $0.endedAt } ?? false
        if measuredBeforeCleanup, let last = lastCleanup { discovered = discovered.applyingCleanup(last.outcomes) }
        report = discovered
        scanScope = scope

        scanStatus = ScanStatus(step: 3, totalSteps: totalSteps, title: L("Checking Docker", "Đang kiểm tra Docker"))
        let dockerReport = await DockerScanner.scan()
        // Unchanged reports are not assigned: every assignment re-renders what shows them.
        if dockerReport != self.dockerReport { self.dockerReport = dockerReport }
        growth.didScanDocker(dockerReport)
        lastScanAt = Date()
        refreshFreeSpace()
        if let report {
            // `scans.free_bytes` keeps its original meaning: free space for important usage.
            growth.didScan(report, freeBytes: space?.importantAvailableBytes, dockerBytes: dockerReport.available ? dockerReport.totalBytes : nil,
                           excludedPaths: scope.excludedPaths, forgetCleaned: !measuredBeforeCleanup)
        }
        evaluateSpaceAlerts()

        scanStatus = ScanStatus(step: 4, totalSteps: totalSteps, title: L("Measuring developer caches", "Đang đo cache"))
        progress.reset()
        await caches.refresh(priority: priority, progress: progress)
        preselectSafe()
        doctor.refreshIfNeeded(report: report, caches: caches.report)
        saveSnapshot()
    }

    /// Safe items start ticked on the Caches and Docker pages (re-created automatically).
    /// Only what newly appeared: a safe item the user unticked stays unticked after the next scan.
    func preselectSafe() {
        let safe = Set(caches.report?.allSafeIDs ?? [])
        caches.selection.formUnion(safe.subtracting(seenSafeCacheIDs))
        seenSafeCacheIDs.formUnion(safe)
        let hasBuildCache = dockerBuildCacheBytes > 0
        if hasBuildCache, !sawDockerBuildCache { dockerSelection.buildCache = true }
        sawDockerBuildCache = hasBuildCache
    }

    private func refreshStatusDetail(_ progress: ScanProgress) {
        guard var status = scanStatus else { return }
        let git = progress.gitInspected
        if git.total > 0 {
            status.detail = "git status \(git.done) of \(git.total) repositories"
        } else if progress.files > 0 {
            status.detail = "\(progress.files.formatted()) files"
        } else {
            status.detail = ""
        }
        if status != scanStatus { scanStatus = status }
    }

    func refreshFreeSpace() {
        let measured = VolumeSpace.measure(at: NSHomeDirectory())
        if measured != space { space = measured }
    }

    /// Checks free space every 15 minutes, independently of scans: records a sample, updates the
    /// forecast and sends low-space alerts.
    /// Runs whatever the power source: low-space alerts must never wait.
    func startSpaceMonitor() {
        spaceMonitor?.cancel()
        spaceMonitor = CoalescingTimer(interval: Self.spaceCheckInterval, leeway: Self.spaceCheckLeeway, fireNow: true) { [weak self] in
            Task { @MainActor in await self?.checkSpace() }
        }
    }

    func checkSpace() async {
        refreshFreeSpace()
        guard let space else { return }
        let forecast = await growth.record(FreeSample(date: Date(), space: space))
        if forecast != self.forecast { self.forecast = forecast }
        evaluateSpaceAlerts()
        postDailySummaryIfDue()
        notifyIfUnexplained(space)
    }

    // MARK: Growth feed

    @ObservationIgnored private var satisfiedChecksRun: (key: [Date?], task: Task<Set<String>, Never>)?

    /// Prevention checks already passing, so their growth rows offer Clean instead. Evaluated once per
    /// scan (some checks shell out); concurrent callers share the same run.
    private func satisfiedChecks() async -> Set<String> {
        let key = [report?.scannedAt, caches.report?.scannedAt]
        if let run = satisfiedChecksRun, run.key == key { return await run.task.value }
        let report = report, cacheReport = caches.report
        let task = Task.detached(priority: .utility) {
            Set(Doctor.run(DoctorContext(report: report, cacheReport: cacheReport)).filter { $0.status == .ok }.map(\.id))
        }
        satisfiedChecksRun = (key, task)
        return await task.value
    }

    /// For the cache scan: home plus every project found, whose `.cargo/config.toml` (and their
    /// parents') may point at shared build dirs and whose `.vscode/settings.json` may reference them.
    var cacheScanRoots: [String] {
        guard let report else { return [NSHomeDirectory()] }
        return report.roots + report.workspaces.map(\.path)
    }

    // MARK: Explain

    /// Bytes the scans account for: projects, caches (incl. app data) and Docker.
    var knownBytes: Int64 {
        (report?.stats.bytes ?? 0) + (caches.report?.totalBytes ?? 0) + (dockerReport.map { $0.available ? $0.totalBytes : 0 } ?? 0)
    }

    /// Reads the home folder outside roots and caches, then remembers free space for the trigger.
    @discardableResult
    func explainDiskUsage(priority: ScanPriority) async -> DiskExplanation? {
        let roots = report?.roots ?? [NSHomeDirectory()]
        let scope = scanScope ?? settings.scanScope()
        var known = [KnownSource(name: "projects", bytes: report?.stats.bytes ?? 0),
                     KnownSource(name: "caches & app data", bytes: caches.report?.totalBytes ?? 0)]
        if let dockerReport, dockerReport.available { known.append(KnownSource(name: "Docker", bytes: dockerReport.totalBytes)) }
        let options = DiskExplorer.Options(
            scanRoots: roots, scanExcluded: scope.excludedPaths,
            cachePaths: caches.report?.entries.flatMap(\.paths) ?? [], known: known, priority: priority
        )
        let result = await explain.run(options)
        if let result {
            // What the explorer reads depends on what the project scan covered; do not compare across a change.
            let coverage = (roots + ["exclude:"] + scope.userExcluded.sorted()).joined(separator: "\n")
            let changed = UserDefaults.standard.string(forKey: Self.exploredCoverage) != coverage
            if !result.cancelled {
                UserDefaults.standard.set(coverage, forKey: Self.exploredCoverage)
                if isExplainWanted { isExplainWanted = false }
            }
            growth.didExplain(result, forgetEarlier: changed && !result.cancelled)
        }
        if let available = result?.volume?.availableBytes {
            saveExploreBaseline(ExploreTrigger(availableBytes: available, knownBytes: knownBytes))
        }
        return result
    }

    /// Free space fell by `max(10 GB, 2%)` since the last exploration and the scans explain less than half
    /// of it: say so. The explorer reads the whole home folder and only reports, so it does not run in the
    /// background: the Rest page runs it when it next shows (`explainIfWanted`), e.g. from this notification.
    private func notifyIfUnexplained(_ space: VolumeSpace) {
        guard report != nil, !isScanning, !explain.isRunning else { return }
        let now = ExploreTrigger(availableBytes: space.availableBytes, knownBytes: knownBytes)
        guard let baseline = loadExploreBaseline() else {
            saveExploreBaseline(now)
            return
        }
        guard baseline.shouldExplore(availableBytes: space.availableBytes, knownBytes: knownBytes, totalBytes: space.totalBytes) else { return }
        // Once per drop: the next notification needs another drop of the same size.
        saveExploreBaseline(now)
        isExplainWanted = true
        guard settings.notifyGrowth else { return }
        let content = UNMutableNotificationContent()
        let lost = ByteFormat.string(baseline.availableBytes - space.availableBytes)
        content.title = L("\(lost) of free space went somewhere new", "\(lost) dung lượng trống đã đi đâu đó mới")
        content.body = L("Your projects and caches do not explain it. Open DiskCare › Everything else to find where it went.",
                         "Dự án và cache không giải thích được. Mở DiskCare › Còn lại để tìm xem nó đi đâu.")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "explain", content: content, trigger: nil))
    }

    /// Explores once the Rest page shows after an unexplained drop in free space (`notifyIfUnexplained`).
    func explainIfWanted() {
        guard isExplainWanted, report != nil, !explain.isRunning else { return }
        Task { await explainDiskUsage(priority: .userInitiated) }
    }

    private func loadExploreBaseline() -> ExploreTrigger? {
        UserDefaults.standard.data(forKey: Self.exploreBaseline).flatMap { try? JSONDecoder().decode(ExploreTrigger.self, from: $0) }
    }

    private func saveExploreBaseline(_ trigger: ExploreTrigger) {
        if let data = try? JSONEncoder().encode(trigger) { UserDefaults.standard.set(data, forKey: Self.exploreBaseline) }
    }

    /// Scans in the background right away when the last full scan is older than twice the schedule
    /// interval (launch, wake from sleep).
    /// Waits on battery or in Low Power Mode while the results are recent enough (`BackgroundWorkPolicy`).
    func scanIfDue() {
        guard ScanFreshness.isScanDue(lastScan: lastScanAt, intervalHours: settings.scanIntervalHours),
              !BackgroundWorkPolicy.shouldDeferScan(.current(), lastScan: lastScanAt) else { return }
        scan(priority: .background)
    }

    /// Rescans periodically when the system decides it is a good time (idle, on power…).
    func startSchedule() {
        scheduler?.invalidate()
        let scheduler = NSBackgroundActivityScheduler(identifier: "dev.diskcare.app.scan")
        scheduler.repeats = true
        scheduler.interval = TimeInterval(max(1, settings.scanIntervalHours) * 3600)
        scheduler.tolerance = scheduler.interval / 4
        scheduler.qualityOfService = .background
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                guard let self else { return completion(.finished) }
                // On battery or in Low Power Mode the system asks again later.
                if BackgroundWorkPolicy.shouldDeferScan(.current(), lastScan: self.lastScanAt) { return completion(.deferred) }
                await self.performScan(priority: .background)
                self.autoCleanSafeIfDue()
                completion(.finished)
            }
        }
        self.scheduler = scheduler
    }

    // MARK: Cleaning

    /// Auto-clean needs at least this much Safe space, and runs at most once a day.
    static let autoCleanMinimumBytes: Int64 = 500_000_000
    static let autoCleanInterval: TimeInterval = 24 * 3600
    private static let lastAutoClean = "lastAutoCleanAt"

    /// After an automatic scan, with "Automatically clean Safe items" on: cleans Safe caches and the Docker
    /// build cache through `cleanReviewed`, without a review (nothing else: no build folders, worktrees,
    /// images or volumes). Only when idle, at least `autoCleanMinimumBytes` and once a day; follows
    /// Move to Trash. Ends with a notification, an "Auto-clean" notice in the activity center and a log line.
    func autoCleanSafeIfDue(now: Date = Date()) {
        guard settings.autoCleanSafe, !isCleaning, !isScanning, reviewRequest == nil,
              SnapshotDebug.directory == nil, !MeasureDebug.isEnabled else { return }
        if let last = UserDefaults.standard.object(forKey: Self.lastAutoClean) as? Date,
           now.timeIntervalSince(last) < Self.autoCleanInterval { return }
        let plan = SmartCleanPlanner.safeTier(caches: caches.report, docker: dockerReport)
        let planned = plan.bytes
        guard !plan.isEmpty, planned >= Self.autoCleanMinimumBytes else {
            DiskCareLog.cleanup.info("Auto-clean skipped: \(planned, privacy: .public) bytes of Safe items")
            return
        }
        // Also a notice in the window (bottom bar, Overview, menu), titled so it is not taken for a reviewed
        // cleanup. Its own result comes back through `onFinish`, never another cleanup's.
        let items = plan.cacheTargets.count + (plan.docker?.items.count ?? 0)
        let started = cleanReviewed(projects: [], caches: plan.cacheTargets, docker: plan.docker, title: L("Auto-clean", "Tự động dọn")) { [weak self] result in
            DiskCareLog.cleanup.notice("Auto-clean finished: \(result.cleaned, privacy: .public)/\(items, privacy: .public) items, \(result.failures.count, privacy: .public) failed, \(result.freedBytes ?? 0, privacy: .public) bytes freed")
            self?.postAutoCleanNotification(result)
        }
        guard started else { return }  // refused (destructive actions off, a scan started…)
        UserDefaults.standard.set(now, forKey: Self.lastAutoClean)
        DiskCareLog.cleanup.notice("Auto-clean started: \(items, privacy: .public) Safe items, \(planned, privacy: .public) bytes planned")
    }

    /// What really happened: a failure when nothing was cleaned, the measured free space when it grew,
    /// otherwise only the number of items (the Trash, APFS purging or other writes can hide the gain).
    private func postAutoCleanNotification(_ result: CleanupResult) {
        let content = UNMutableNotificationContent()
        if result.cleaned == 0 {
            content.title = L("DiskCare could not auto-clean Safe items", "DiskCare không tự dọn được mục An toàn")
            content.body = (result.failureText ?? "") + L(" Open DiskCare for details.", " Mở DiskCare để xem chi tiết.")
        } else {
            let what = result.freedBytes.flatMap { $0 > 0 ? ByteFormat.string($0) : nil }
                .map { L("\($0) of Safe items", "\($0) mục An toàn") } ?? L("\(result.cleaned) Safe items", "\(result.cleaned) mục An toàn")
            content.title = settings.moveToTrash
                ? L("DiskCare moved \(what) to the Trash", "DiskCare đã chuyển \(what) vào Thùng rác")
                : L("DiskCare cleaned \(what)", "DiskCare đã dọn \(what)")
            var body = L("Caches that are re-created automatically and the Docker build cache. Turn this off in Settings › Cleanup.",
                         "Cache tự tạo lại và Docker build cache. Tắt trong Cài đặt › Dọn dẹp.")
            if let failures = result.failureText { body = failures + " " + body }
            content.body = body
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "auto-clean", content: content, trigger: nil))
    }

    // MARK: Notifications

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Sends at most one space alert, rate limited by `SpaceAlertPolicy` (state kept in UserDefaults).
    private func evaluateSpaceAlerts(now: Date = Date()) {
        guard let space else { return }
        let defaults = UserDefaults.standard
        var state = defaults.data(forKey: Self.spaceAlertState)
            .flatMap { try? JSONDecoder().decode(SpaceAlertState.self, from: $0) } ?? SpaceAlertState()
        let policy = SpaceAlertPolicy(thresholds: settings.spaceThresholds)
        let alert = policy.evaluate(space, forecast: forecast, state: &state, now: now)
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: Self.spaceAlertState) }
        guard let alert, settings.notifyLowSpace else { return }
        Task { postSpaceAlert(alert, space: space, sources: await growth.fastestGrowing(limit: 3)) }
    }

    private func postSpaceAlert(_ alert: SpaceAlert, space: VolumeSpace, sources: [GrowthSource]) {
        let free = ByteFormat.string(space.availableBytes)
        let content = UNMutableNotificationContent()
        var lines: [String] = []
        switch alert {
        case .critical:
            content.title = L("Disk critically low: \(free) free", "Ổ gần hết chỗ: còn trống \(free)")
        case .warning:
            content.title = L("Disk almost full: \(free) free", "Ổ sắp đầy: còn trống \(free)")
        case .forecast:
            content.title = forecastText ?? L("Disk is filling up", "Ổ đang đầy dần")
            if let perDay = forecast?.bytesPerDay {
                let rate = ByteFormat.string(Int64(-perDay))
                lines.append(L("Free space is falling by about \(rate) a day (\(free) free now).",
                               "Dung lượng trống giảm khoảng \(rate) mỗi ngày (hiện còn \(free))."))
            }
        }
        if alert != .forecast, let forecastText { lines.append(forecastText + ".") }
        if !sources.isEmpty {
            lines.append(L("Growing fastest: ", "Tăng nhanh nhất: ") + sources.map { "\(label(for: $0)) +\(ByteFormat.string($0.delta))" }.joined(separator: ", ") + ".")
        }
        let reclaimable = smartCleanBytes
        // Low and critical alerts open the Smart Clean review when clicked (`AppDelegate`).
        let proposes = alert != .forecast && reclaimable > 0
        lines.append(reclaimable > 0
            ? (proposes
                ? L("Smart Clean can free \(ByteFormat.string(reclaimable)). Click to review it.",
                    "Dọn thông minh giải phóng được \(ByteFormat.string(reclaimable)). Bấm để xem lại và dọn.")
                : L("Smart Clean can free \(ByteFormat.string(reclaimable)). Open DiskCare from the menu bar.",
                    "Dọn thông minh giải phóng được \(ByteFormat.string(reclaimable)). Mở DiskCare từ thanh menu."))
            : L("Open DiskCare from the menu bar to see what is using space.",
                "Mở DiskCare từ thanh menu để xem cái gì đang chiếm chỗ."))
        if proposes { content.userInfo = [Self.notificationAction: Self.smartCleanAction] }
        content.body = lines.joined(separator: " ")
        if alert == .critical { content.sound = .default }
        let identifier = alert == .forecast ? "space-forecast" : "low-space"
        DiskCareLog.alerts.notice("Sent \(identifier, privacy: .public) notification")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    /// Short name for a growth source: cache title, or the artifact's parent folder and name.
    private func label(for source: GrowthSource) -> String {
        switch source.origin {
        case .cache:
            return caches.report?.entry(id: source.name)?.title ?? source.name
        case .artifact:
            let url = URL(fileURLWithPath: source.name)
            return "\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent)"
        }
    }
}
