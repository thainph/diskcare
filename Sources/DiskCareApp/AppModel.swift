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

    private(set) var report: ScanReport? {
        // Worktree discovery replaces the report without changing `scannedAt`: drop memoized derivations.
        didSet { planCache = nil; manualCache = nil; worktreeCache = nil }
    }
    /// What the last project scan of this session covered (exclusions for the explorer and the watcher).
    @ObservationIgnored private(set) var scanScope: HomeScanScope?
    private(set) var dockerReport: DockerReport?
    private(set) var space: VolumeSpace?
    /// Trend of the periodic free-space samples (nil until there are enough).
    private(set) var forecast: SpaceForecast?
    private(set) var lastScanAt: Date?
    private(set) var isScanning = false
    private(set) var isCleaning = false
    private(set) var lastCleanupMessage: String?
    /// Project plan items the user ticked; kept across rescans by path. Rebuilding is never
    /// preselected: the user picks projects by hand.
    var selectedPlanPaths: Set<String> = []
    /// The review sheet (one confirmation for everything selected) is open.
    var isReviewing = false
    /// Part of the All items tab shown (All, Projects, Caches, Docker).
    var cleanupFilter: CleanupFilter = .all
    /// Search text of the All items tab; set when a row elsewhere jumps to one item.
    var cleanupSearch = ""
    /// All items tab: only items that grew over the growth period.
    var growingOnly = false
    /// Tab shown in Details.
    var detailsTab: DetailsTab = .all
    /// Worktrees ticked in Details › Worktrees (paths).
    var worktreeSelection: Set<String> = []
    /// Repository cards expanded in Details › Worktrees (main checkout paths).
    var expandedRepositories: Set<String> = []
    /// Repository card to scroll to once (a growth row's "Worktrees").
    var worktreeFocus: String?
    /// Prevention check to scroll to and highlight (from a growth row's "Prevent").
    var preventionHighlight: String?
    /// Docker parts picked for the review sheet: build cache (safe) and unused images, stopped
    /// containers and anonymous volumes (re-downloaded when needed).
    var selectedDockerBuildCache = false
    var selectedDockerImages = false
    /// Overview "Clean up" checkboxes the user changed (row id → checked); others keep their default.
    var overviewPicks: [String: Bool] = [:]

    // Selection state exposed as key paths (`$model[planSelected: path]`). Closure-based
    // `Binding(get:set:)` of Bool crashes the Swift 6.3 optimizer with the macOS 26 SDK.

    subscript(planSelected path: String) -> Bool {
        get { selectedPlanPaths.contains(path) }
        set { if newValue { selectedPlanPaths.insert(path) } else { selectedPlanPaths.remove(path) } }
    }

    /// Several caches and projects ticked together (a tier's select-all checkbox).
    struct SelectionGroup: Hashable {
        var cacheIDs: [String]
        var projectPaths: [String]
    }

    subscript(allSelected group: SelectionGroup) -> Bool {
        get {
            !(group.cacheIDs.isEmpty && group.projectPaths.isEmpty)
                && group.cacheIDs.allSatisfy(caches.selection.contains) && group.projectPaths.allSatisfy(selectedPlanPaths.contains)
        }
        set {
            if newValue {
                caches.selection.formUnion(group.cacheIDs)
                selectedPlanPaths.formUnion(group.projectPaths)
            } else {
                caches.selection.subtract(group.cacheIDs)
                selectedPlanPaths.subtract(group.projectPaths)
            }
        }
    }
    var selectedSection: MainSection? = .overview

    private var scheduler: NSBackgroundActivityScheduler?
    @ObservationIgnored private var spaceMonitor: Task<Void, Never>?
    @ObservationIgnored var didStart = false
    private static let spaceAlertState = "spaceAlertState"
    /// Free space and known bytes at the last exploration (`ExploreTrigger`).
    private static let exploreBaseline = "exploreBaseline"
    /// Project scan roots and exclusions of the last recorded exploration.
    private static let exploredCoverage = "exploredCoverage"
    /// Free-space check interval: resource values only, no scanning.
    static let spaceCheckInterval: Duration = .seconds(15 * 60)

    init(settings: AppSettings) {
        self.settings = settings
        refreshFreeSpace()
        growth.sensitivity = settings.growthSensitivity
        growth.feedInputs = { [weak self] in
            guard let self else { return (nil, []) }
            return (caches.report, await satisfiedChecks())
        }
        settings.didChangeGrowthSensitivity = { [weak self] in self?.growth.sensitivity = $0 }
        // Persist the FSEvents position so changes made while the app is closed are replayed next launch.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.growth.stopWatching() }
        }
        // A Mac that sleeps a lot misses scheduled scans: catch up after wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                LaunchAtLogin.shared.refresh()
                self?.scanIfDue()
            }
        }
    }

    /// Memoized: SwiftUI reads the plan many times per render (lists, totals, sidebar badges).
    var plan: [CleanupCandidate] {
        guard let report else { return [] }
        let key = PlanKey(scannedAt: report.scannedAt, idleDays: settings.idleDays,
                          minimumMB: settings.minimumArtifactMB, worktrees: settings.removeMergedWorktrees,
                          ignored: settings.ignoredProjects)
        if let cached = planCache, cached.key == key { return cached.plan }
        let plan = CleanupPlanner.plan(report, criteria: settings.criteria)
        planCache = (key, plan)
        return plan
    }

    private struct PlanKey: Equatable {
        let scannedAt: Date
        let idleDays: Int
        let minimumMB: Int
        let worktrees: Bool
        let ignored: Set<String>
    }

    @ObservationIgnored private var planCache: (key: PlanKey, plan: [CleanupCandidate])?

    /// What can be cleaned by hand in each workspace (project list), memoized per scan.
    var manualCandidates: [String: [CleanupCandidate]] {
        guard let report else { return [:] }
        if let cached = manualCache, cached.scannedAt == report.scannedAt { return cached.candidates }
        let candidates = CleanupPlanner.manualCandidates(report)
        manualCache = (report.scannedAt, candidates)
        return candidates
    }

    @ObservationIgnored private var manualCache: (scannedAt: Date, candidates: [String: [CleanupCandidate]])?

    /// Suggested items first, then stale-worktree actions, then anything picked by hand from the project list.
    var selectableCandidates: [CleanupCandidate] {
        var known = Set(plan.map(\.path))
        let worktree = worktreeCandidates.all.filter { known.insert($0.path).inserted }
        return plan + worktree + manualCandidates.values.joined().filter { !known.contains($0.path) }
    }

    @ObservationIgnored var worktreeCache: (key: WorktreeKey, value: WorktreeCandidates)?

    // MARK: Snapshot

    /// Last results, restored at launch so the UI is useful immediately without a full rescan.
    private struct Snapshot: Codable {
        var report: ScanReport?
        var docker: DockerReport?
        var caches: CacheReport?
    }

    private static var snapshotURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/DiskCare/last-scan.json")
    }

    private func saveSnapshot() {
        let snapshot = Snapshot(report: report, docker: dockerReport, caches: caches.report)
        let url = Self.snapshotURL
        Task.detached(priority: .background) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        }
    }

    /// Returns the age of the restored data, or nil when nothing was saved.
    @discardableResult
    func restoreSnapshot() -> TimeInterval? {
        guard let data = try? Data(contentsOf: Self.snapshotURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
        report = snapshot.report
        dockerReport = snapshot.docker
        if let caches = snapshot.caches { self.caches.restore(caches) }
        lastScanAt = snapshot.report?.scannedAt
        if let report { growth.startWatching(report, excludedPaths: settings.scanScope().excludedPaths) }
        // Cache titles for feed rows are known now.
        growth.rebuildFeed()
        return lastScanAt.map { Date().timeIntervalSince($0) }
    }

    var selectedPlan: [CleanupCandidate] {
        selectableCandidates.filter { selectedPlanPaths.contains($0.path) }
    }

    var planBytes: Int64 { plan.reduce(0) { $0 + $1.bytes } }

    /// Reclaimable space per source, in display order.
    var reclaimable: [(SpaceSource, Int64)] {
        [
            (.projects, planBytes),
            (.caches, caches.report?.safeReclaimableBytes ?? 0),
            (.docker, dockerReport?.safeReclaimableBytes ?? 0),
        ]
    }

    var reclaimableTotal: Int64 { reclaimable.reduce(0) { $0 + $1.1 } }

    /// Size label for a source, or why there is no number yet.
    func valueText(for source: SpaceSource, bytes: Int64, empty: String = "—") -> String {
        if bytes > 0 { return ByteFormat.string(bytes) }
        switch source {
        case .projects where report == nil, .caches where caches.report == nil:
            return isScanning ? L("pending", "đang chờ") : L("not scanned", "chưa quét")
        case .docker where dockerReport == nil:
            return isScanning ? L("pending", "đang chờ") : L("not scanned", "chưa quét")
        case .docker where dockerReport?.available == false:
            return L("not running", "chưa chạy")
        default:
            return empty
        }
    }

    func selectAllPlan() { selectedPlanPaths = Set(plan.map(\.path)) }

    func selectNoPlan() { selectedPlanPaths.removeAll() }

    /// Quick clean from the project list: pick exactly these project items, then review.
    func reviewProjects(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        review(cacheIDs: [], projectPaths: paths)
    }

    /// Picks exactly these items, nothing else, then opens the review sheet.
    func review(cacheIDs: [String], projectPaths: [String], dockerBuildCache: Bool = false, dockerImages: Bool = false) {
        caches.selection = Set(cacheIDs)
        selectedPlanPaths = Set(projectPaths)
        selectedDockerBuildCache = dockerBuildCache
        selectedDockerImages = dockerImages
        guard selectionCount > 0 else { return }
        isReviewing = true
    }

    /// Opens Details on a tab, optionally searching All items for one thing.
    func showDetails(_ tab: DetailsTab, search: String? = nil) {
        if tab != .prevention { preventionHighlight = nil }
        detailsTab = tab
        if let search {
            cleanupFilter = .all
            cleanupSearch = search
        }
        selectedSection = .details
    }

    /// Details › Prevention, scrolled to the check that stops this growth.
    func showPrevention(_ checkID: String?) {
        preventionHighlight = checkID
        showDetails(.prevention)
    }

    /// Details › The rest, exploring the home folder right away.
    func explainTheRest() {
        showDetails(.rest)
        guard !explain.isRunning else { return }
        Task { await explainDiskUsage(priority: .userInitiated) }
    }

    /// From Prevention: review every build folder of these kinds in projects idle long enough.
    /// Returns how many were selected (0 = nothing to review).
    @discardableResult
    func reviewArtifacts(kinds: Set<ArtifactKind>, minimumIdleDays: Int) -> Int {
        let paths = Set(selectableCandidates.filter { candidate in
            candidate.action == .deleteArtifact && candidate.kind.map(kinds.contains) == true
                && (candidate.idleDays ?? 0) >= minimumIdleDays
                && !settings.ignoredProjects.contains(candidate.workspacePath ?? "")
        }.map(\.path))
        reviewProjects(Array(paths))
        return paths.count
    }

    /// Never suggest this project again (or undo it).
    func setIgnored(_ path: String, _ ignored: Bool) {
        if ignored {
            settings.ignoredProjects.insert(path)
            let inside = Set((manualCandidates[path] ?? []).map(\.path))
            selectedPlanPaths.subtract(inside)
        } else {
            settings.ignoredProjects.remove(path)
        }
    }

    /// Docker build cache: rebuilt on the next build, so it counts as safe.
    var dockerBuildCacheBytes: Int64 { dockerReport.map { $0.available ? $0.buildCache.reclaimableBytes : 0 } ?? 0 }

    /// Unused images and stopped containers: pulled or recreated when needed. Anonymous volumes are left
    /// to the Docker tab: they can hold a database's data.
    var dockerImagesBytes: Int64 {
        guard let report = dockerReport, report.available else { return 0 }
        return report.unusedImages.reduce(0) { $0 + $1.uniqueBytes } + report.stoppedContainers.reduce(0) { $0 + $1.bytes }
    }

    /// "3 unused Docker images + 2 stopped containers": the same words on the Overview row and in the review.
    var dockerImagesTitle: String {
        let images = dockerReport?.unusedImages.count ?? 0, containers = dockerReport?.stoppedContainers.count ?? 0
        let imageText = L("\(images) unused Docker images", "\(images) image Docker không dùng")
        guard containers > 0 else { return imageText }
        return imageText + L(" + \(containers) stopped containers", " + \(containers) container đã dừng")
    }

    /// What the selected Docker parts remove, for the review sheet to snapshot.
    var selectedDockerSelection: DockerCleanupSelection {
        DockerCleanupSelection(images: selectedDockerImages, buildCache: selectedDockerBuildCache, containers: selectedDockerImages)
    }

    /// What "Clean safely" cleans: caches re-created automatically and the Docker build cache.
    var safeCleanBytes: Int64 { (caches.report?.safeReclaimableBytes ?? 0) + dockerBuildCacheBytes }

    /// One-click path from the menu: pick only safe caches and the Docker build cache, then review.
    func reviewSafeClean() {
        review(cacheIDs: caches.report?.allSafeIDs ?? [], projectPaths: [], dockerBuildCache: dockerBuildCacheBytes > 0)
    }

    var selectedDockerBytes: Int64 {
        (selectedDockerBuildCache ? dockerBuildCacheBytes : 0) + (selectedDockerImages ? dockerImagesBytes : 0)
    }

    /// Selected projects, caches and Docker parts: one review, one confirmation, one run.
    var selectionBytes: Int64 {
        selectedPlan.reduce(0) { $0 + $1.bytes } + caches.selectedBytes + selectedDockerBytes
    }

    var selectionCount: Int {
        selectedPlan.count + caches.selectedTargets.count + (selectedDockerBuildCache ? 1 : 0) + (selectedDockerImages ? 1 : 0)
    }

    func dismissCleanupMessage() { lastCleanupMessage = nil }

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

    /// Banner text when free space is below a threshold.
    var lowSpaceMessage: String? {
        guard let space, let threshold = lowSpaceThresholdBytes else { return nil }
        switch spaceLevel {
        case .ok: return nil
        case .low: return L("Free space is below your \(ByteFormat.string(threshold)) warning level.",
                            "Dung lượng trống đã dưới ngưỡng cảnh báo \(ByteFormat.string(threshold)).")
        case .critical:
            let critical = settings.spaceThresholds.criticalBytes(total: space.totalBytes)
            return L("Free space is critically low (below \(ByteFormat.string(critical))).",
                     "Dung lượng trống rất thấp (dưới \(ByteFormat.string(critical))).")
        }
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
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = AppLanguage.resolved.locale
        let age = formatter.localizedString(for: lastScanAt, relativeTo: Date())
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
        Task { await performScan(priority: priority) }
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

    /// Scans step by step — the home folder, then Docker, then caches — never several at once.
    func performScan(priority: ScanPriority) async {
        guard !isScanning, !isCleaning else { return }
        isScanning = true
        // One feed rebuild for the whole scan, after projects, Docker and caches are recorded.
        growth.hold()
        let scope = settings.scanScope()
        let totalSteps = 3
        let progress = ScanProgress()
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshStatusDetail(progress)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer {
            ticker.cancel()
            scanStatus = nil
            isScanning = false
            growth.release()
        }

        scanStatus = ScanStatus(step: 1, totalSteps: totalSteps, title: L("Scanning your home folder", "Đang quét thư mục nhà"))
        let homeReport = await DiskAnalyzer.analyze(scope.scanOptions(priority: priority, progress: progress))
        // Worktrees of the scanned repositories: the ones the home scan skipped (outside home, or in an
        // excluded folder) are measured on their own.
        scanStatus = ScanStatus(step: 1, totalSteps: totalSteps, title: L("Finding worktrees", "Đang tìm worktree"))
        report = await WorktreeDiscovery.discover(
            homeReport, skippedPaths: scope.excludedPaths, unreadablePaths: scope.unreadableForWorktrees,
            userExcluded: scope.userExcluded, squashCache: SquashMergeCache(), priority: priority, progress: progress
        )
        scanScope = scope

        scanStatus = ScanStatus(step: 2, totalSteps: totalSteps, title: L("Checking Docker", "Đang kiểm tra Docker"))
        let dockerReport = await DockerScanner.scan()
        self.dockerReport = dockerReport
        growth.didScanDocker(dockerReport)
        lastScanAt = Date()
        refreshFreeSpace()
        if let report {
            // `scans.free_bytes` keeps its original meaning: free space for important usage.
            growth.didScan(report, freeBytes: space?.importantAvailableBytes, dockerBytes: dockerReport.available ? dockerReport.totalBytes : nil,
                           excludedPaths: scope.excludedPaths)
        }
        evaluateSpaceAlerts()

        scanStatus = ScanStatus(step: 3, totalSteps: totalSteps, title: L("Measuring developer caches", "Đang đo cache"))
        progress.reset()
        await caches.refresh(priority: priority, progress: progress)
        saveSnapshot()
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
        space = VolumeSpace.measure(at: NSHomeDirectory())
    }

    /// Checks free space every 15 minutes, independently of scans: records a sample, updates the
    /// forecast and sends low-space alerts.
    func startSpaceMonitor() {
        spaceMonitor?.cancel()
        spaceMonitor = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkSpace()
                try? await Task.sleep(for: Self.spaceCheckInterval)
            }
        }
    }

    func checkSpace() async {
        refreshFreeSpace()
        guard let space else { return }
        forecast = await growth.record(FreeSample(date: Date(), space: space))
        evaluateSpaceAlerts()
        postDailySummaryIfDue()
        await exploreIfUnexplained(space)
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
            if !result.cancelled { UserDefaults.standard.set(coverage, forKey: Self.exploredCoverage) }
            growth.didExplain(result, forgetEarlier: changed && !result.cancelled)
        }
        if let available = result?.volume?.availableBytes {
            saveExploreBaseline(ExploreTrigger(availableBytes: available, knownBytes: knownBytes))
        }
        return result
    }

    /// Free space fell by `max(10 GB, 2%)` since the last exploration and the scans explain less
    /// than half of it: look for it in the background and say where it went.
    private func exploreIfUnexplained(_ space: VolumeSpace) async {
        guard report != nil, !isScanning, !explain.isRunning else { return }
        guard let baseline = loadExploreBaseline() else {
            saveExploreBaseline(ExploreTrigger(availableBytes: space.availableBytes, knownBytes: knownBytes))
            return
        }
        guard baseline.shouldExplore(availableBytes: space.availableBytes, knownBytes: knownBytes, totalBytes: space.totalBytes),
              let result = await explainDiskUsage(priority: .background), !result.cancelled else { return }
        let content = UNMutableNotificationContent()
        let lost = ByteFormat.string(baseline.availableBytes - space.availableBytes)
        content.title = L("\(lost) of free space went somewhere new", "\(lost) dung lượng trống đã đi đâu đó mới")
        let top = result.unexplained.prefix(3).map { "\($0.path.abbreviatingHome) \(ByteFormat.string($0.bytes))" }
        content.body = top.isEmpty
            ? L("Your projects and caches do not explain it. Open DiskCare › Details › The rest.",
                "Dự án và cache không giải thích được. Mở DiskCare › Chi tiết › Phần còn lại.")
            : L("Largest folders outside your projects and caches: ", "Thư mục lớn nhất ngoài dự án và cache: ") + top.joined(separator: ", ") + "."
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "explain", content: content, trigger: nil))
    }

    private func loadExploreBaseline() -> ExploreTrigger? {
        UserDefaults.standard.data(forKey: Self.exploreBaseline).flatMap { try? JSONDecoder().decode(ExploreTrigger.self, from: $0) }
    }

    private func saveExploreBaseline(_ trigger: ExploreTrigger) {
        if let data = try? JSONEncoder().encode(trigger) { UserDefaults.standard.set(data, forKey: Self.exploreBaseline) }
    }

    /// Scans in the background right away when the last full scan is older than twice the schedule
    /// interval (launch, wake from sleep).
    func scanIfDue() {
        guard ScanFreshness.isScanDue(lastScan: lastScanAt, intervalHours: settings.scanIntervalHours) else { return }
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
                await self?.performScan(priority: .background)
                completion(.finished)
            }
        }
        self.scheduler = scheduler
    }

    // MARK: Cleaning

    /// Cleans the reviewed projects, caches and Docker parts, then rescans. They run one after the
    /// other so the free-space delta and the message cover all of them.
    /// - Parameter dockerPlan: built when the review opened, so exactly what was shown is removed.
    func cleanReviewed(projects: [CleanupCandidate], caches targets: [CacheCleanTarget], docker dockerPlan: DockerCleanupPlan? = nil) {
        let socketPath = dockerReport?.socketPath
        let dockerItems = socketPath == nil ? [] : dockerPlan?.items ?? []
        guard !isCleaning, !(projects.isEmpty && targets.isEmpty && dockerItems.isEmpty) else { return }
        isCleaning = true
        lastCleanupMessage = nil
        let roots = report?.cleanupRoots ?? [NSHomeDirectory()]
        let mode: CleanupMode = settings.moveToTrash ? .trash : .delete
        let before = freeBytes
        Task {
            let (outcomes, cacheResult, dockerOutcomes) = await Task.detached(priority: .userInitiated) {
                let docker = socketPath.flatMap { path in dockerPlan.map { DockerCleaner(socketPath: path).execute($0) } } ?? []
                return (Cleaner.execute(projects, roots: roots, mode: mode), CacheCleaner.clean(targets, mode: mode), docker)
            }.value
            refreshFreeSpace()
            let failures = outcomes.filter { !$0.succeeded }.map { (URL(fileURLWithPath: $0.candidate.path).lastPathComponent, $0.error ?? "error") }
                + cacheResult.outcomes.filter { !$0.succeeded }.map { ($0.target.title, $0.error ?? "error") }
                + dockerOutcomes.filter { !$0.succeeded }.map { ($0.item.label, $0.error ?? "error") }
            let total = outcomes.count + cacheResult.outcomes.count + dockerOutcomes.count
            var message = L("Cleaned \(total - failures.count) of \(total)", "Đã dọn \(total - failures.count)/\(total) mục")
            if let before, let after = freeBytes, after > before {
                message += L(", +\(ByteFormat.string(after - before)) free", ", trống thêm \(ByteFormat.string(after - before))")
            }
            if mode == .trash { message += L(" (empty the Trash to reclaim)", " (dọn Thùng rác để lấy lại chỗ)") }
            if let first = failures.first { message += L(". Failed: \(first.0) – \(first.1)", ". Lỗi: \(first.0) – \(first.1)") }
            lastCleanupMessage = message
            isCleaning = false
            selectedPlanPaths.removeAll()
            worktreeSelection.removeAll()
            caches.selection.removeAll()
            selectedDockerBuildCache = false
            selectedDockerImages = false
            overviewPicks.removeAll()
            scan(priority: .background)
        }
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
        guard let alert else { return }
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
        let reclaimable = reclaimableTotal
        lines.append(reclaimable > 0
            ? L("DiskCare found \(ByteFormat.string(reclaimable)) you can reclaim. Open DiskCare from the menu bar.",
                "DiskCare tìm thấy \(ByteFormat.string(reclaimable)) có thể giải phóng. Mở DiskCare từ thanh menu.")
            : L("Open DiskCare from the menu bar to see what is using space.",
                "Mở DiskCare từ thanh menu để xem cái gì đang chiếm chỗ."))
        content.body = lines.joined(separator: " ")
        if alert == .critical { content.sound = .default }
        let identifier = alert == .forecast ? "space-forecast" : "low-space"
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
