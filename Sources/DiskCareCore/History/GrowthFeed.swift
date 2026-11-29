import Foundation

/// How small a size change the Overview "What changed" list reports, from every 100 MB up to large jumps only.
/// One setting drives the list, the "abnormal" mark, new-item reporting and live notifications.
public enum GrowthSensitivity: Int, CaseIterable, Codable, Sendable {
    case verySensitive = 1, sensitive, balanced, low, largeOnly

    public static let `default`: GrowthSensitivity = .balanced

    /// Growth over the period at which an item is listed on its own row.
    public var listMinimumBytes: Int64 {
        switch self {
        case .verySensitive: 100_000_000
        case .sensitive: 250_000_000
        case .balanced: 500_000_000
        case .low: 1_000_000_000
        case .largeOnly: 5_000_000_000
        }
    }

    /// Marked abnormal when it grew this many times faster than its usual rate.
    public var rateMultiplier: Double {
        switch self {
        case .verySensitive: 2
        case .sensitive: 2.5
        case .balanced: 3
        case .low: 4
        case .largeOnly: 5
        }
    }

    /// An item absent from the baseline is abnormal from this size.
    public var newItemBytes: Int64 {
        switch self {
        case .verySensitive: 500_000_000
        case .sensitive: 1_000_000_000
        case .balanced: 2_000_000_000
        case .low: 5_000_000_000
        case .largeOnly: 10_000_000_000
        }
    }

    /// Live (FSEvents) notification when one item grows this much within an hour.
    public var liveWindowBytes: Int64 {
        switch self {
        case .verySensitive: 1_000_000_000
        case .sensitive: 2_000_000_000
        case .balanced: 5_000_000_000
        case .low: 10_000_000_000
        case .largeOnly: 20_000_000_000
        }
    }
}

/// Where a growing item lives; matches the Overview space breakdown.
public enum GrowthCategory: String, CaseIterable, Codable, Sendable {
    case projects, caches, docker, appData, otherInHome, system
}

/// One thing that grew over the period, from any source.
public struct GrowthFeedItem: Identifiable, Sendable, Codable, Equatable {
    public enum Reason: Sendable, Codable, Equatable {
        /// Absent from the baseline.
        case new
        /// Grew `multiplier` times faster than its own usual rate.
        case fasterThanUsual(multiplier: Double)
        /// Grew `bytes` within `seconds` (live watcher).
        case spike(bytes: Int64, seconds: TimeInterval)
        /// A repository gained `count` linked worktrees over the period.
        case worktreesAdded(count: Int)
    }

    /// What the row's button does.
    public enum Action: Sendable, Codable, Equatable {
        /// Can be removed by DiskCare (cache entry, artifact, Docker object).
        case clean
        /// Report only: reveal `path` in Finder.
        case reveal
        /// A Prevention check stops it from coming back.
        case prevent(checkID: String)
        /// Not attributable to one folder yet: run "Where is the rest?".
        case explain
        /// A repository and its worktrees: open Details › Worktrees.
        case worktrees
    }

    /// What the row is, so the app can word `title` and `detail` in the interface language.
    public enum Kind: String, Sendable, Codable, CaseIterable {
        /// `name`: "<project>/<folder>".
        case artifact
        /// Files in projects that are not build folders (source, data).
        case otherProjectFiles
        /// The rest of the scanned home folder, outside projects.
        case otherScannedFiles
        /// `name`: the cache's catalog title.
        case cache
        /// `name`: first tag, or the short id of an untagged image.
        case dockerImage
        /// `name`: volume name.
        case dockerVolume
        case dockerBuildCache
        case dockerContainers
        /// All images as one row (reports without the image list).
        case dockerImages
        /// Shared image layers and volumes without a size.
        case otherDocker
        /// `name`: folder name in Application Support.
        case app
        /// Apps in Application Support below the per-app threshold.
        case otherAppData
        /// `name`: folder name.
        case homeFolder
        /// Files directly in a large home folder, outside its listed subfolders. `name`: folder name.
        case homeFolderRest
        /// Explored home bytes outside the listed folders.
        case otherHome
        /// A repository with its worktrees, grouping its rows (`repository`). `name`: the main checkout's folder name.
        case repository
        /// A worktree created since the last scan (live watcher). `name`: its folder name.
        case worktree
    }

    /// Stable across scans: "artifact:<path>", "cache:<entry id>", "docker:image:<id>", "docker:build-cache",
    /// "docker:volume:<name>", "app-data:<name>", "home:<path>", "system:<name>", and "other:<source>"
    /// ("other:projects", "other:docker", "other:app-data", "other:home") for the rest of a source's total.
    public let id: String
    /// English title; prefer `kind` + `name` to word it in the interface language.
    public let title: String
    /// Path when there is one, otherwise a short English description (see `kind`).
    public let detail: String
    public let category: GrowthCategory
    public let bytesThen: Int64
    public let bytesNow: Int64
    public let reason: Reason?
    public let action: Action
    /// Folder to reveal, when there is one.
    public let path: String?
    /// Nil for items built by hand.
    public let kind: Kind?
    /// Untranslatable part of the title (folder, image, volume or cache name), when the kind has one.
    public let name: String?
    /// Set on `.repository` rows: worktree counts and the grouped rows.
    public var repository: RepositoryGrowth? = nil

    public var delta: Int64 { bytesNow - bytesThen }
    public var isNew: Bool { reason == .new }

    public init(
        id: String, title: String, detail: String, category: GrowthCategory, bytesThen: Int64, bytesNow: Int64,
        reason: Reason?, action: Action, path: String?, kind: Kind? = nil, name: String? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.category = category
        self.bytesThen = bytesThen
        self.bytesNow = bytesNow
        self.reason = reason
        self.action = action
        self.path = path
        self.kind = kind
        self.name = name
    }

    /// Abnormal at this sensitivity: new and large enough, faster than usual, or a live spike. A repository
    /// row is abnormal when its new worktrees together reach the new-item size, or when one of its rows is.
    public func isAbnormal(at sensitivity: GrowthSensitivity) -> Bool {
        let own = switch reason {
        case .new: bytesNow >= sensitivity.newItemBytes
        case .fasterThanUsual(let multiplier): multiplier >= sensitivity.rateMultiplier && delta >= sensitivity.listMinimumBytes / 2
        case .spike(let bytes, _): bytes >= sensitivity.liveWindowBytes
        case .worktreesAdded: delta >= sensitivity.newItemBytes
        case nil: false
        }
        return own || (repository?.children.contains { $0.isAbnormal(at: sensitivity) } ?? false)
    }
}

/// What a repository row groups. Its rows are not listed on their own: the repository row's sizes are their
/// sums, so the feed's totals and reconciliation stay exactly those of the ungrouped rows.
public struct RepositoryGrowth: Sendable, Codable, Equatable {
    public let mainPath: String
    /// Linked worktrees at the baseline scan; nil when the baseline did not record repositories.
    public let worktreesThen: Int?
    public let worktreesNow: Int
    /// Grouped rows (artifacts in the repository's checkouts, worktrees created since the scan), largest first.
    public let children: [GrowthFeedItem]

    public init(mainPath: String, worktreesThen: Int?, worktreesNow: Int, children: [GrowthFeedItem]) {
        self.mainPath = mainPath
        self.worktreesThen = worktreesThen
        self.worktreesNow = worktreesNow
        self.children = children.sorted { $0.delta > $1.delta }
    }

    public var worktreesAdded: Int { worktreesThen.map { max(0, worktreesNow - $0) } ?? 0 }
}

/// Everything that grew over the period, reconciled against the drop in free space:
/// `freeSpaceDrop == items.delta sum + unexplainedBytes` (minus whatever shrank), so nothing is hidden.
public struct GrowthFeed: Sendable, Codable, Equatable {
    public let days: Int
    public let since: Date
    /// Free space lost over the period (negative when free space grew).
    public let freeSpaceDrop: Int64
    /// Every item that grew by more than zero bytes, largest growth first.
    public let items: [GrowthFeedItem]
    /// Growth per breakdown category (may be negative when a category shrank).
    public let categoryDeltas: [GrowthCategory: Int64]
    /// Lost free space no item accounts for; never negative.
    public let unexplainedBytes: Int64

    public init(
        days: Int, since: Date, freeSpaceDrop: Int64, items: [GrowthFeedItem],
        categoryDeltas: [GrowthCategory: Int64], unexplainedBytes: Int64
    ) {
        self.days = days
        self.since = since
        self.freeSpaceDrop = freeSpaceDrop
        self.items = items.sorted { $0.delta > $1.delta }
        self.categoryDeltas = categoryDeltas
        self.unexplainedBytes = max(0, unexplainedBytes)
    }

    /// Growth of every listed item.
    public var grownBytes: Int64 { items.reduce(0) { $0 + $1.delta } }
    /// Space given back by items that shrank (not listed): `grownBytes − shrunkBytes + unexplainedBytes`
    /// equals `freeSpaceDrop` unless the items explain more than the drop.
    public var shrunkBytes: Int64 { grownBytes - categoryDeltas.values.reduce(0, +) }

    /// Free space at the items' baseline is known (a sample or scan close to the baseline), so
    /// `freeSpaceDrop` covers the same window as the items. False: the drop cannot be reconciled.
    /// Set by `GrowthFeedBuilder`; defaults to true for feeds built by hand.
    public var freeSpaceCoversBaseline: Bool = true

    /// Categories whose history starts after the window's baseline: category → first measurement compared.
    /// Space they gained or freed before that date shows up as a reconciliation gap (or unknown source),
    /// e.g. caches cleaned the day before the first cache scan. Set by `GrowthFeedBuilder`.
    public var shortHistory: [GrowthCategory: Date] = [:]

    /// `freeSpaceDrop − (grownBytes − shrunkBytes + unexplainedBytes)`: negative when the items explain
    /// more than the free space lost (double counting or a baseline mismatch). Zero when it adds up.
    public var reconciliationGap: Int64 { freeSpaceDrop - (grownBytes - shrunkBytes + unexplainedBytes) }

    /// The sums add up within a tolerance (max 500 MB or 2 % of the drop) over a common window.
    public var isReconciled: Bool {
        freeSpaceCoversBaseline && abs(reconciliationGap) <= max(500_000_000, abs(freeSpaceDrop) / 50)
    }

    /// The feed after DiskCare deleted these folders, until the next full scan is recorded: rows inside them
    /// are dropped and repository rows lose those children (dropped when none is left), so the abnormal marks
    /// follow. Display only: the history keeps the scans as measured, and the reconciliation totals are kept.
    public func removing(paths: Set<String>) -> GrowthFeed {
        guard !paths.isEmpty else { return self }
        func cleaned(_ item: GrowthFeedItem) -> Bool {
            guard let path = item.path, item.kind == .artifact || item.kind == .worktree else { return false }
            return paths.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        let kept = items.compactMap { item -> GrowthFeedItem? in
            guard let growth = item.repository else { return cleaned(item) ? nil : item }
            let children = growth.children.filter { !cleaned($0) }
            guard children.count != growth.children.count else { return item }
            guard !children.isEmpty else { return nil }
            var patched = GrowthFeedItem(
                id: item.id, title: item.title, detail: item.detail, category: item.category,
                bytesThen: children.reduce(0) { $0 + $1.bytesThen }, bytesNow: children.reduce(0) { $0 + $1.bytesNow },
                reason: item.reason, action: item.action, path: item.path, kind: item.kind, name: item.name
            )
            patched.repository = RepositoryGrowth(
                mainPath: growth.mainPath, worktreesThen: growth.worktreesThen, worktreesNow: growth.worktreesNow, children: children
            )
            return patched
        }
        var feed = GrowthFeed(days: days, since: since, freeSpaceDrop: freeSpaceDrop, items: kept,
                              categoryDeltas: categoryDeltas, unexplainedBytes: unexplainedBytes)
        feed.freeSpaceCoversBaseline = freeSpaceCoversBaseline
        feed.shortHistory = shortHistory
        return feed
    }

    public static func empty(days: Int, since: Date) -> GrowthFeed {
        GrowthFeed(days: days, since: since, freeSpaceDrop: 0, items: [], categoryDeltas: [:], unexplainedBytes: 0)
    }

    /// The rows to show at a sensitivity, with acknowledged items left out unless they grew again.
    public struct Visible: Sendable, Equatable {
        public let shown: [GrowthFeedItem]
        /// Below the sensitivity's minimum: summed into one line, still part of the reconciliation.
        public let hidden: [GrowthFeedItem]
        public let dismissed: [GrowthFeedItem]

        public var hiddenBytes: Int64 { hidden.reduce(0) { $0 + $1.delta } }
        public var explainedBytes: Int64 { (shown + hidden + dismissed).reduce(0) { $0 + $1.delta } }
    }

    /// - Parameter acknowledged: item id → `bytesNow` when the user chose "Ignore". An item comes back
    ///   once it grew by the sensitivity's list minimum since then.
    public func visible(at sensitivity: GrowthSensitivity, acknowledged: [String: Int64] = [:]) -> Visible {
        var shown: [GrowthFeedItem] = [], hidden: [GrowthFeedItem] = [], dismissed: [GrowthFeedItem] = []
        for item in items {
            if let bytes = acknowledged[item.id], item.bytesNow - bytes < sensitivity.listMinimumBytes {
                dismissed.append(item)
            } else if item.isAbnormal(at: sensitivity) || item.delta >= sensitivity.listMinimumBytes {
                shown.append(item)
            } else {
                hidden.append(item)
            }
        }
        // Abnormal rows first, then by size.
        shown.sort { lhs, rhs in
            let l = lhs.isAbnormal(at: sensitivity), r = rhs.isAbnormal(at: sensitivity)
            return l != r ? l : lhs.delta > rhs.delta
        }
        return Visible(shown: shown, hidden: hidden, dismissed: dismissed)
    }
}
