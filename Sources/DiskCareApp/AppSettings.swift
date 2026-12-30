import DiskCareCore
import Foundation
import Observation

/// User preferences persisted in UserDefaults.
@MainActor
@Observable
final class AppSettings {
    private let defaults = UserDefaults.standard

    /// Folders the project scan skips (it reads the whole home folder otherwise).
    var excludedFolders: [String] {
        didSet { defaults.set(excludedFolders, forKey: Keys.excludedFolders) }
    }
    /// Scan folders from before DiskCare scanned all of home that lie outside it (other volumes):
    /// no longer scanned, listed in Settings so the change is not silent.
    private(set) var droppedScanRoots: [String]
    /// Scan folders from before inside Desktop, Documents or Downloads: still scanned where macOS lets
    /// DiskCare read them, otherwise listed in Settings until Full Disk Access is granted.
    private(set) var privacyScanRoots: [String]
    var idleDays: Int {
        didSet {
            defaults.set(idleDays, forKey: Keys.idleDays)
            didChangeProjectCriteria?()
        }
    }
    var minimumArtifactMB: Int {
        didSet {
            defaults.set(minimumArtifactMB, forKey: Keys.minimumArtifactMB)
            didChangeProjectCriteria?()
        }
    }
    var removeMergedWorktrees: Bool {
        didSet {
            defaults.set(removeMergedWorktrees, forKey: Keys.removeMergedWorktrees)
            didChangeProjectCriteria?()
        }
    }
    var moveToTrash: Bool {
        didSet { defaults.set(moveToTrash, forKey: Keys.moveToTrash) }
    }
    /// After a scheduled scan, clean Safe caches and the Docker build cache without a review
    /// (`AppModel.autoCleanSafeIfDue`). Off by default, also for existing installs.
    var autoCleanSafe: Bool {
        didSet { defaults.set(autoCleanSafe, forKey: Keys.autoCleanSafe) }
    }
    var lowSpaceThresholdGB: Int {
        didSet { defaults.set(lowSpaceThresholdGB, forKey: Keys.lowSpaceThresholdGB) }
    }
    /// Low space also below this percentage of the disk, whichever threshold is larger.
    var lowSpacePercent: Int {
        didSet { defaults.set(lowSpacePercent, forKey: Keys.lowSpacePercent) }
    }
    var criticalSpacePercent: Int {
        didSet { defaults.set(criticalSpacePercent, forKey: Keys.criticalSpacePercent) }
    }
    var scanIntervalHours: Int {
        didSet { defaults.set(scanIntervalHours, forKey: Keys.scanIntervalHours) }
    }
    /// Projects the user asked never to suggest for cleanup (still listed, still cleanable by hand).
    var ignoredProjects: Set<String> {
        didSet {
            defaults.set(ignoredProjects.sorted(), forKey: Keys.ignoredProjects)
            didChangeProjectCriteria?()
        }
    }
    /// Lets the Projects page rebuild what it shows (idle days, sizes, ignored projects, language).
    @ObservationIgnored var didChangeProjectCriteria: (() -> Void)?
    /// Interface language (English / Tiếng Việt / follow macOS).
    var language: AppLanguage {
        didSet {
            defaults.set(language.rawValue, forKey: AppLanguage.defaultsKey)
            AppLanguage.invalidate()
            didChangeProjectCriteria?()
        }
    }
    /// How small a change the Overview "What changed" list, the abnormal mark and live alerts report.
    var growthSensitivity: GrowthSensitivity {
        didSet {
            defaults.set(growthSensitivity.rawValue, forKey: Keys.growthSensitivity)
            didChangeGrowthSensitivity?(growthSensitivity)
        }
    }
    /// Lets the live watcher follow the sensitivity (its thresholds are fixed at start).
    @ObservationIgnored var didChangeGrowthSensitivity: ((GrowthSensitivity) -> Void)?
    /// One notification a day around 9:00 summarising what grew (`AppModel.postDailySummaryIfDue`).
    var dailyGrowthSummary: Bool {
        didSet { defaults.set(dailyGrowthSummary, forKey: Keys.dailyGrowthSummary) }
    }
    /// Notify about abnormal growth and new worktrees (at the sensitivity).
    var notifyGrowth: Bool {
        didSet {
            defaults.set(notifyGrowth, forKey: Keys.notifyGrowth)
            didChangeNotifyGrowth?(notifyGrowth)
        }
    }
    @ObservationIgnored var didChangeNotifyGrowth: ((Bool) -> Void)?
    /// Notify when free space falls below `lowSpacePercent` (or the critical level).
    var notifyLowSpace: Bool {
        didSet { defaults.set(notifyLowSpace, forKey: Keys.notifyLowSpace) }
    }
    /// The first-run welcome screen was completed (shown once).
    var hasCompletedWelcome: Bool {
        didSet { defaults.set(hasCompletedWelcome, forKey: Keys.hasCompletedWelcome) }
    }

    init() {
        defaults.register(defaults: [
            Keys.idleDays: 30,
            Keys.minimumArtifactMB: 50,
            Keys.removeMergedWorktrees: false,
            Keys.moveToTrash: false,
            Keys.autoCleanSafe: false,
            Keys.lowSpaceThresholdGB: 50,
            Keys.lowSpacePercent: 15,
            Keys.criticalSpacePercent: 8,
            Keys.scanIntervalHours: 6,
            Keys.hasCompletedWelcome: false,
            Keys.growthSensitivity: GrowthSensitivity.default.rawValue,
            Keys.dailyGrowthSummary: true,
            Keys.notifyGrowth: true,
            Keys.notifyLowSpace: true,
        ])
        excludedFolders = defaults.stringArray(forKey: Keys.excludedFolders) ?? []
        droppedScanRoots = defaults.stringArray(forKey: Keys.droppedScanRoots) ?? []
        privacyScanRoots = defaults.stringArray(forKey: Keys.privacyScanRoots) ?? []
        idleDays = defaults.integer(forKey: Keys.idleDays)
        minimumArtifactMB = defaults.integer(forKey: Keys.minimumArtifactMB)
        removeMergedWorktrees = defaults.bool(forKey: Keys.removeMergedWorktrees)
        moveToTrash = defaults.bool(forKey: Keys.moveToTrash)
        autoCleanSafe = defaults.bool(forKey: Keys.autoCleanSafe)
        lowSpaceThresholdGB = defaults.integer(forKey: Keys.lowSpaceThresholdGB)
        lowSpacePercent = defaults.integer(forKey: Keys.lowSpacePercent)
        criticalSpacePercent = defaults.integer(forKey: Keys.criticalSpacePercent)
        scanIntervalHours = defaults.integer(forKey: Keys.scanIntervalHours)
        hasCompletedWelcome = defaults.bool(forKey: Keys.hasCompletedWelcome)
        growthSensitivity = GrowthSensitivity(rawValue: defaults.integer(forKey: Keys.growthSensitivity)) ?? .default
        dailyGrowthSummary = defaults.bool(forKey: Keys.dailyGrowthSummary)
        notifyGrowth = defaults.bool(forKey: Keys.notifyGrowth)
        notifyLowSpace = defaults.bool(forKey: Keys.notifyLowSpace)
        ignoredProjects = Set(defaults.stringArray(forKey: Keys.ignoredProjects) ?? [])
        language = defaults.string(forKey: AppLanguage.defaultsKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
        // The old "folders to scan" list: everything in home is scanned now, so only folders outside it are noted.
        if let legacy = defaults.stringArray(forKey: Keys.legacyRoots) {
            droppedScanRoots = HomeScanScope.rootsOutsideHome(legacy)
            defaults.set(droppedScanRoots, forKey: Keys.droppedScanRoots)
            privacyScanRoots = HomeScanScope.rootsInPrivacyFolders(legacy)
            defaults.set(privacyScanRoots, forKey: Keys.privacyScanRoots)
            defaults.removeObject(forKey: Keys.legacyRoots)
        }
    }

    var criteria: CleanupCriteria {
        CleanupCriteria(
            minimumIdleDays: idleDays,
            minimumBytes: Int64(minimumArtifactMB) * 1_000_000,
            removeMergedWorktrees: removeMergedWorktrees,
            excludedWorkspaces: ignoredProjects
        )
    }

    var spaceThresholds: SpaceThresholds {
        SpaceThresholds(
            minimumLowBytes: Int64(lowSpaceThresholdGB) * 1_000_000_000,
            lowPercent: Double(lowSpacePercent),
            criticalPercent: Double(criticalSpacePercent)
        )
    }

    /// What the project scan reads: all of home minus the exclusions (checks Full Disk Access and the
    /// cache catalog, so build it once per scan).
    func scanScope() -> HomeScanScope {
        HomeScanScope(userExcluded: excludedFolders, privacyRoots: privacyScanRoots)
    }

    /// `scanScope()` built off the main thread (it reads shell config files and probes Full Disk Access).
    func scanScopeInBackground() async -> HomeScanScope {
        let excluded = excludedFolders, privacy = privacyScanRoots
        return await Task.detached(priority: .userInitiated) { HomeScanScope(userExcluded: excluded, privacyRoots: privacy) }.value
    }

    private enum Keys {
        static let legacyRoots = "roots"
        // Shared with the CLI (`AppExclusions`).
        static let excludedFolders = AppExclusions.excludedFoldersKey
        static let droppedScanRoots = "droppedScanRoots"
        static let privacyScanRoots = "privacyScanRoots"
        static let notifyGrowth = "notifyGrowth"
        static let notifyLowSpace = "notifyLowSpace"
        static let idleDays = "idleDays"
        static let minimumArtifactMB = "minimumArtifactMB"
        static let removeMergedWorktrees = "removeMergedWorktrees"
        static let moveToTrash = "moveToTrash"
        static let autoCleanSafe = "autoCleanSafe"
        static let lowSpaceThresholdGB = "lowSpaceThresholdGB"
        static let lowSpacePercent = "lowSpacePercent"
        static let criticalSpacePercent = "criticalSpacePercent"
        static let scanIntervalHours = "scanIntervalHours"
        static let hasCompletedWelcome = "hasCompletedWelcome"
        static let ignoredProjects = AppExclusions.ignoredProjectsKey
        static let growthSensitivity = "growthSensitivity"
        static let dailyGrowthSummary = "dailyGrowthSummary"
    }
}
