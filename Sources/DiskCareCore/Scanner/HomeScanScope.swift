import Foundation

/// What the project scan reads: the whole home folder, so projects and worktrees are found wherever
/// they were created. Skipped with their subtrees: what other scans measure (`~/Library` → caches,
/// app data and the explainer; catalogued caches), the Trash, OrbStack's mount, media folders, the
/// privacy folders macOS would prompt for without Full Disk Access, and the user's own exclusions.
/// Other volumes are never entered (`ScanOptions.stayOnDevice`).
public struct HomeScanScope: Sendable, Equatable {
    public var home: String
    /// Folders the user excluded in Settings (or with `--exclude`).
    public var userExcluded: [String]
    /// Catalogued cache locations: measured by the cache scan, so never counted twice.
    public var cachePaths: [String]
    /// Desktop, Documents and Downloads are read only with Full Disk Access (no permission prompts).
    public var fullDiskAccess: Bool
    /// Old scan folders inside Desktop/Documents/Downloads (`rootsInPrivacyFolders`). Without Full Disk Access
    /// the user may still have allowed DiskCare into them one by one: the readable ones stay extra roots.
    public var privacyRoots: [String]
    /// `privacyRoots` read as extra roots (none with Full Disk Access: home covers them).
    public let readablePrivacyRoots: [String]
    /// `privacyRoots` macOS does not let DiskCare read: shown in Settings as not scanned.
    public let unreadablePrivacyRoots: [String]

    /// Never read by the project scan (relative to home).
    public static let skippedInHome = ["Library", ".Trash", "OrbStack"]
    /// Hold photos and media rather than projects (a Photos library alone is a lot of files to walk);
    /// the explainer measures them.
    public static let mediaFolders = ["Pictures", "Movies", "Music"]
    /// Read only with Full Disk Access; without it macOS would ask for each.
    public static let privacyFolders = ["Desktop", "Documents", "Downloads"]

    public init(
        home: String = NSHomeDirectory(), userExcluded: [String] = [], cachePaths: [String]? = nil, fullDiskAccess: Bool? = nil,
        privacyRoots: [String] = [], isReadable: (String) -> Bool = HomeScanScope.isReadable
    ) {
        let home = ScanOptions.normalize(home)
        self.home = home
        self.userExcluded = userExcluded.map(ScanOptions.normalize)
        self.cachePaths = (cachePaths ?? CacheCatalog.locationPaths(home: home))
            .map(ScanOptions.normalize)
        let fullDiskAccess = fullDiskAccess ?? DiskExplorer.hasFullDiskAccess(home: home)
        self.fullDiskAccess = fullDiskAccess
        let privacyRoots = Self.rootsInPrivacyFolders(privacyRoots, home: home)
        self.privacyRoots = privacyRoots
        let readable = fullDiskAccess ? [] : privacyRoots.filter(isReadable)
        readablePrivacyRoots = readable
        unreadablePrivacyRoots = fullDiskAccess ? [] : privacyRoots.filter { !readable.contains($0) }
    }

    public var roots: [String] { [home] + readablePrivacyRoots }

    /// Opens the folder: succeeds only where macOS lets DiskCare in (consent given earlier, or none needed).
    public static func isReadable(_ path: String) -> Bool {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    /// Every path skipped with its subtree.
    public var excludedPaths: Set<String> {
        var names = Self.skippedInHome + Self.mediaFolders
        if !fullDiskAccess { names += Self.privacyFolders }
        var excluded = Set(names.map { home + "/" + $0 })
        excluded.formUnion(userExcluded)
        // Only caches inside the scanned area matter; `~/Library/...` ones are skipped already.
        excluded.formUnion(cachePaths.filter { $0.hasPrefix(home + "/") })
        return excluded
    }

    /// Never read, not even to measure a worktree the scan skipped (`WorktreeDiscovery`).
    public var unreadableForWorktrees: [String] {
        WorktreeDiscovery.defaultUnreadablePaths(home: home, fullDiskAccess: fullDiskAccess)
    }

    public func scanOptions(priority: ScanPriority = .userInitiated, progress: ScanProgress? = nil) -> ScanOptions {
        ScanOptions(roots: roots, excludedPaths: excludedPaths, stayOnDevice: true, priority: priority, progress: progress)
    }
}

extension HomeScanScope {
    /// Migration from the old "folders to scan" setting: roots inside Desktop, Documents or Downloads, which
    /// the home scan skips without Full Disk Access.
    public static func rootsInPrivacyFolders(_ roots: [String], home: String = NSHomeDirectory()) -> [String] {
        let home = ScanOptions.normalize(home)
        let folders = privacyFolders.map { home + "/" + $0 }
        var seen = Set<String>()
        return roots.map(ScanOptions.normalize).filter { root in
            folders.contains { root == $0 || root.hasPrefix($0 + "/") } && seen.insert(root).inserted
        }
    }

    /// Migration from the old "folders to scan" setting: roots inside home are covered now, so only
    /// the ones elsewhere (other volumes, `/opt/src`) are returned, to tell the user they are no longer scanned.
    public static func rootsOutsideHome(_ roots: [String], home: String = NSHomeDirectory()) -> [String] {
        let home = ScanOptions.normalize(home)
        var seen = Set<String>()
        return roots.map(ScanOptions.normalize).filter { root in
            root != home && !root.hasPrefix(home + "/") && seen.insert(root).inserted
        }
    }
}
