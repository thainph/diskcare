import Foundation

public enum CacheCleanMethod: String, Sendable, Codable {
    /// Run the tool's own cleanup command.
    case native
    /// Delete the contents of each cache directory (the directory itself stays).
    case deleteContents
    /// Not cleanable by DiskCare (user data, or no command available).
    case reportOnly
}

/// A separately cleanable part of a cache: one browser revision, one DerivedData project…
public struct CacheItem: Sendable, Codable, Identifiable, Equatable {
    /// `<entry id>/<directory name>`, e.g. `playwright/chromium-1228`.
    public let id: String
    public let entryID: String
    public let name: String
    public let path: String
    public let bytes: Int64
    public let hardlinkedBytes: Int64
    public let lastUsedAt: Date?
    /// Old version or stale project: suggested for cleanup.
    public let isRecommended: Bool
    /// Ticked by "Select all safe" / `--all-safe`. Only pure caches qualify, never items that may hold
    /// output the user cannot rebuild; recommended alone is not enough.
    public let isPreselectable: Bool
    public let reason: String?
    /// Why the item cannot be cleaned at all (in use, holds data Cargo does not create…).
    public let blockedReason: String?
    /// A lock file the owning tool holds while writing here; held by DiskCare while moving the item away.
    public let lockFile: String?
    /// Folders the owning tool does not create that keep the item whole from being cleaned (sorted), so
    /// the interface can say what stays and what to clean instead.
    public let foreignEntries: [String]
    /// Offered only to be ticked on its own (a Cargo profile's `deps/`: a full rebuild): never recommended,
    /// so never part of a row, group, page or "all safe" selection.
    public let isManualPick: Bool
    /// Set on a Cargo profile's stale-artifacts item: it removes, inside the profile at `path`, only the
    /// units unused for this many days, never the profile itself.
    public let staleAfterDays: Int?
    /// Stale-artifacts item: what it frees in each profile folder (`deps`, `build`…), so a selection that
    /// also removes one of those folders whole does not count its bytes twice.
    public let staleBytesByFolder: [String: Int64]

    public var isCleanable: Bool { blockedReason == nil }

    /// What deleting the item frees, at least: a hard-linked file goes only with its last link, and the
    /// other link may well survive outside the item (Cargo's binaries next to `deps/`).
    public var estimatedFreedBytes: Int64 { max(0, bytes - hardlinkedBytes) }

    public init(
        id: String, entryID: String, name: String, path: String, bytes: Int64, hardlinkedBytes: Int64,
        lastUsedAt: Date?, isRecommended: Bool, isPreselectable: Bool = false, reason: String?,
        blockedReason: String? = nil, lockFile: String? = nil, foreignEntries: [String] = [],
        isManualPick: Bool = false, staleAfterDays: Int? = nil, staleBytesByFolder: [String: Int64] = [:]
    ) {
        self.id = id
        self.entryID = entryID
        self.name = name
        self.path = path
        self.bytes = bytes
        self.hardlinkedBytes = hardlinkedBytes
        self.lastUsedAt = lastUsedAt
        self.isRecommended = isRecommended && blockedReason == nil && !isManualPick
        self.isPreselectable = isPreselectable && self.isRecommended
        self.reason = reason
        self.blockedReason = blockedReason
        self.lockFile = lockFile
        self.foreignEntries = foreignEntries
        self.isManualPick = isManualPick
        self.staleAfterDays = staleAfterDays
        self.staleBytesByFolder = staleBytesByFolder
    }

    private enum CodingKeys: String, CodingKey {
        case id, entryID, name, path, bytes, hardlinkedBytes, lastUsedAt, isRecommended, isPreselectable, reason, blockedReason, lockFile, foreignEntries, isManualPick, staleAfterDays, staleBytesByFolder
    }

    /// Reports saved by older versions have no `isPreselectable` (treat it as false) nor `foreignEntries` / `isManualPick` / `staleAfterDays`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            entryID: try container.decode(String.self, forKey: .entryID),
            name: try container.decode(String.self, forKey: .name),
            path: try container.decode(String.self, forKey: .path),
            bytes: try container.decode(Int64.self, forKey: .bytes),
            hardlinkedBytes: try container.decode(Int64.self, forKey: .hardlinkedBytes),
            lastUsedAt: try container.decodeIfPresent(Date.self, forKey: .lastUsedAt),
            isRecommended: try container.decode(Bool.self, forKey: .isRecommended),
            isPreselectable: try container.decodeIfPresent(Bool.self, forKey: .isPreselectable) ?? false,
            reason: try container.decodeIfPresent(String.self, forKey: .reason),
            blockedReason: try container.decodeIfPresent(String.self, forKey: .blockedReason),
            lockFile: try container.decodeIfPresent(String.self, forKey: .lockFile),
            foreignEntries: try container.decodeIfPresent([String].self, forKey: .foreignEntries) ?? [],
            isManualPick: try container.decodeIfPresent(Bool.self, forKey: .isManualPick) ?? false,
            staleAfterDays: try container.decodeIfPresent(Int.self, forKey: .staleAfterDays),
            staleBytesByFolder: try container.decodeIfPresent([String: Int64].self, forKey: .staleBytesByFolder) ?? [:]
        )
    }

    /// Whether this item lies inside `other` (a different, enclosing item). A stale-artifacts item encloses
    /// nothing: it removes only some files of its profile.
    func isNested(in other: CacheItem) -> Bool {
        other.staleAfterDays == nil && path.hasPrefix(other.path + "/")
    }
}

extension Array where Element == CacheItem {
    /// Drops items that lie inside another item of the list, so nested selections are counted once.
    func outermost() -> [CacheItem] {
        filter { item in !contains { $0.id != item.id && item.isNested(in: $0) } }
    }
}

public struct CacheEntry: Sendable, Codable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let category: CacheCategory
    public let safety: CacheSafety
    /// Existing directories that were measured.
    public let paths: [String]
    public let bytes: Int64
    public let hardlinkedBytes: Int64
    public let files: Int64
    /// Latest file modification inside the cache (a proxy for last use).
    public let lastModifiedAt: Date?
    public let method: CacheCleanMethod
    /// Display form of the native command, when `method == .native`.
    public let command: String?
    public let nativeCommand: NativeCleanCommand?
    public let fallback: CacheFallback
    public let note: String?
    /// Sorted by size, largest first.
    public let items: [CacheItem]

    public var isCleanable: Bool { safety.isCleanable && method != .reportOnly }
    public var recommendedItems: [CacheItem] { safety.isCleanable ? items.filter(\.isRecommended) : [] }
    /// Cleanable items offered only one by one (`CacheItem.isManualPick`).
    public var manualItems: [CacheItem] { safety.isCleanable ? items.filter { $0.isManualPick && $0.isCleanable } : [] }

    /// What ticking the entry's row (or its group's or page's "Select all") cleans: the whole cache when it
    /// is safe and cleanable, else its recommended parts. Manual picks are never included.
    public var bulkSelectionIDs: [String] {
        safety == .safe && isCleanable ? [id] : recommendedItems.filter(\.isCleanable).map(\.id)
    }

    public func idleDays(now: Date = Date()) -> Int? {
        lastModifiedAt.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) }
    }
}

public struct CacheReport: Sendable, Codable, Equatable {
    public let scannedAt: Date
    public let durationSeconds: Double
    /// Existing caches only, largest first.
    public let entries: [CacheEntry]

    public var totalBytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }

    /// Bytes "Select all safe" / `--all-safe` would clean.
    public var safeReclaimableBytes: Int64 {
        allSafeIDs.reduce(0) { total, id in total + (entry(id: id)?.bytes ?? item(id: id)?.estimatedFreedBytes ?? 0) }
    }

    public func entry(id: String) -> CacheEntry? { entries.first { $0.id == id } }

    /// This report with the entries `measured` taken from `fresh` (a scan of just those, e.g. after cleaning
    /// them); a measured entry absent from `fresh` is gone (emptied). Dated like `fresh`.
    public func merging(_ fresh: CacheReport, measured: Set<String>) -> CacheReport {
        let kept = entries.filter { !measured.contains($0.id) }
        return CacheReport(
            scannedAt: fresh.scannedAt, durationSeconds: fresh.durationSeconds,
            entries: (kept + fresh.entries.filter { measured.contains($0.id) }).sorted { $0.bytes > $1.bytes }
        )
    }

    public func item(id: String) -> CacheItem? {
        let entryID = id.split(separator: "/", maxSplits: 1).first.map(String.init) ?? id
        return entry(id: entryID)?.items.first { $0.id == id }
    }

    /// Ids selected by `--all-safe`: every non-empty cleanable safe cache, plus preselectable items of
    /// regenerable caches. User data is never included.
    public var allSafeIDs: [String] {
        entries.flatMap { entry -> [String] in
            if entry.safety == .safe, entry.isCleanable { return entry.bytes > 0 ? [entry.id] : [] }
            if entry.safety == .regenerable { return entry.recommendedItems.filter(\.isPreselectable).outermost().map(\.id) }
            return []
        }
    }
}
