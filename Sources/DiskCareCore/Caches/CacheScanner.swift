import Darwin
import Foundation

/// Measures every catalogued cache with one parallel FileSystemScanner pass.
public enum CacheScanner {
    public struct Options: Sendable {
        public var definitions: [CacheDefinition]
        public var home: String
        public var resolver: CommandResolver
        public var now: Date
        public var workerCount: Int?
        public var priority: ScanPriority
        public var progress: ScanProgress?
        /// What points into build output; nil = take a snapshot when a Cargo build dir is measured.
        public var inUse: InUseIndex?
        /// `.terraform` dirs from a project scan; nil = unknown, so no provider version is recommended.
        public var terraformDirs: [String]?
        /// Project roots (for `.vscode/settings.json` references and protection of the roots).
        public var scanRoots: [String] = []
        /// Cargo artifacts unused for this many days are offered per profile (`cargo sweep --time`).
        public var cargoStaleDays = CargoStaleArtifacts.defaultDays

        public init(
            definitions: [CacheDefinition] = CacheCatalog.definitions(),
            home: String = NSHomeDirectory(),
            resolver: CommandResolver = .standard(),
            now: Date = Date(),
            workerCount: Int? = nil,
            priority: ScanPriority = .userInitiated,
            progress: ScanProgress? = nil
        ) {
            self.priority = priority
            self.progress = progress
            self.definitions = definitions
            self.home = home
            self.resolver = resolver
            self.now = now
            self.workerCount = workerCount
        }
    }

    public static func scan(_ options: Options = Options()) -> CacheReport {
        let clock = ContinuousClock.now
        // A directory belongs to the first definition that claims it.
        var claimed = Set<String>()
        let resolved = options.definitions.map { definition in
            (definition, definition.resolvedPaths(home: options.home).filter { claimed.insert($0).inserted })
        }

        // Every cache root is excluded from the others, so nested locations
        // (~/Library/Caches vs ~/Library/Caches/Homebrew) are counted once.
        let unreadable = Set(options.definitions.flatMap { $0.excludedPaths(home: options.home) })
        var scanOptions = ScanOptions(roots: Array(claimed), excludedPaths: claimed.union(unreadable), stayOnDevice: true, priority: options.priority, progress: options.progress)
        if let workers = options.workerCount { scanOptions.workerCount = workers }
        let tree = claimed.isEmpty ? nil : FileSystemScanner.scan(scanOptions)
        var depths: [String: Int] = [:]
        for (definition, paths) in resolved {
            for path in paths { depths[path] = definition.itemRule?.indexDepth ?? TreeIndex.defaultDepth }
        }
        let index = TreeIndex(tree: tree, itemRoots: depths)
        let hasCargo = resolved.contains { definition, paths in
            if case .cargoProfiles = definition.itemRule { return !paths.isEmpty }
            return false
        }
        var environment = ProcessInfo.processInfo.environment
        environment["CARGO_HOME"] = CargoBuildLocator.cargoHome(home: options.home, environment: environment)
        let inUse = options.inUse ?? (hasCargo
            ? InUseIndex.snapshot(home: options.home, cargoHome: environment["CARGO_HOME"], scanRoots: options.scanRoots) : .empty)
        let guardrail = DeletionGuard(roots: options.scanRoots, home: options.home, environment: environment)
        let terraformVersions = options.terraformDirs.map(TerraformUsage.referencedVersions)

        let entries = resolved.compactMap { definition, paths -> CacheEntry? in
            let roots = paths.compactMap { index.root(at: $0) }
            guard !roots.isEmpty else { return nil }
            var totals = Totals()
            for root in roots { totals.add(root.total) }
            return CacheEntry(
                id: definition.id, title: definition.title, category: definition.category, safety: definition.safety,
                paths: roots.map(\.path), bytes: totals.bytes, hardlinkedBytes: totals.hardlinkedBytes, files: totals.files,
                lastModifiedAt: date(totals.latestModification),
                method: method(for: definition, resolver: options.resolver),
                command: definition.nativeCommand.flatMap { options.resolver.resolve($0) != nil ? $0.display : nil },
                nativeCommand: definition.nativeCommand, fallback: definition.fallback,
                note: definition.note,
                items: (items(for: definition, roots: roots, index: index, now: options.now, inUse: inUse, guardrail: guardrail,
                              terraformVersions: terraformVersions, cargoStaleDays: options.cargoStaleDays, home: options.home)
                    + leftovers(for: definition, roots: roots, index: index)).sorted { $0.bytes > $1.bytes }
            )
        }
        return CacheReport(
            scannedAt: options.now, durationSeconds: (ContinuousClock.now - clock).seconds,
            entries: entries.sorted { $0.bytes > $1.bytes }
        )
    }

    public static func scan(_ options: Options = Options()) async -> CacheReport {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                options.priority.applyToCurrentThread()
                continuation.resume(returning: scan(options))
            }
        }
    }

    static func method(for definition: CacheDefinition, resolver: CommandResolver) -> CacheCleanMethod {
        guard definition.safety.isCleanable else { return .reportOnly }
        if let command = definition.nativeCommand, resolver.resolve(command) != nil { return .native }
        return definition.fallback == .deleteContents ? .deleteContents : .reportOnly
    }

    // MARK: Items

    static func items(
        for definition: CacheDefinition, roots: [DirectoryNode], index: TreeIndex, now: Date,
        inUse: InUseIndex = .empty, guardrail: DeletionGuard = DeletionGuard(roots: []), terraformVersions: Set<String>? = nil,
        cargoStaleDays: Int = CargoStaleArtifacts.defaultDays, home: String = NSHomeDirectory()
    ) -> [CacheItem] {
        guard let rule = definition.itemRule else { return [] }
        let multipleRoots = roots.count > 1
        var candidates: [ItemCandidate] = []
        let depth: Int
        switch rule {
        case .versions(let ruleDepth, _, _): depth = ruleDepth
        case .projects: depth = 1
        case .terraformProviders: depth = 4
        case .largeChildren(let minimumBytes):
            return largeChildren(definition, minimumBytes: minimumBytes, roots: roots, index: index)
        case .cargoProfiles(let buildDirDepth):
            return cargoItems(definition, buildDirDepth: buildDirDepth, roots: roots, index: index, inUse: inUse, guardrail: guardrail,
                              now: now, staleDays: cargoStaleDays, home: home)
        }
        for root in roots {
            for node in index.descendants(of: root, depth: depth) {
                let relative = String(node.path.dropFirst(root.path.count + 1))
                guard !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { continue }
                let rootName = (root.path as NSString).lastPathComponent
                candidates.append(ItemCandidate(
                    id: definition.id + "/" + (multipleRoots ? rootName + "/" : "") + relative,
                    name: multipleRoots ? rootName + "/" + relative : relative,
                    node: node,
                    lastUsedAt: lastUsed(of: node, rule: rule)
                ))
            }
        }

        let marks: [String: Mark]
        switch rule {
        case .versions(_, let keep, let grouping):
            marks = olderVersions(candidates, keep: keep, grouping: grouping, now: now)
        case .projects(let staleDays):
            marks = staleProjects(candidates, staleDays: staleDays, now: now)
        case .terraformProviders:
            marks = providerVersions(candidates, roots: roots, used: terraformVersions, now: now)
        case .cargoProfiles, .largeChildren:
            marks = [:]
        }
        return candidates.map { candidate in
            let mark = marks[candidate.id]
            // Old versions and stale projects cost a re-download or rebuild: suggested, never preselected.
            return CacheItem(
                id: candidate.id, entryID: definition.id, name: candidate.name, path: candidate.node.path,
                bytes: candidate.node.total.bytes, hardlinkedBytes: candidate.node.total.hardlinkedBytes,
                lastUsedAt: candidate.lastUsedAt, isRecommended: mark?.recommended ?? false, reason: mark?.reason
            )
        }
    }

    /// `.diskcare-deleting-*` directories left by an interrupted cleanup: always worth finishing.
    static func leftovers(for definition: CacheDefinition, roots: [DirectoryNode], index: TreeIndex) -> [CacheItem] {
        guard definition.safety.isCleanable else { return [] }
        let multipleRoots = roots.count > 1
        return roots.flatMap { root in
            index.descendants(of: root, upTo: TreeIndex.defaultDepth)
                .filter { Cleaner.isStagingName(($0.path as NSString).lastPathComponent) }
                .map { node in
                    let relative = String(node.path.dropFirst(root.path.count + 1))
                    let name = (multipleRoots ? (root.path as NSString).lastPathComponent + "/" : "") + relative
                    return CacheItem(
                        id: definition.id + "/" + name, entryID: definition.id, name: name, path: node.path,
                        bytes: node.total.bytes, hardlinkedBytes: node.total.hardlinkedBytes, lastUsedAt: nil,
                        isRecommended: true, isPreselectable: true, reason: "left over from an interrupted cleanup"
                    )
                }
        }
    }

    /// Big application data folders, listed so a full disk is explained; never cleanable.
    static func largeChildren(_ definition: CacheDefinition, minimumBytes: Int64, roots: [DirectoryNode], index: TreeIndex) -> [CacheItem] {
        roots.flatMap { root in
            index.descendants(of: root, depth: 1).filter { $0.total.bytes >= minimumBytes }.map { node in
                let name = (node.path as NSString).lastPathComponent
                return CacheItem(
                    id: definition.id + "/" + name, entryID: definition.id, name: name, path: node.path,
                    bytes: node.total.bytes, hardlinkedBytes: node.total.hardlinkedBytes,
                    lastUsedAt: date(node.total.latestModification), isRecommended: false,
                    reason: "app data: clean it up from inside the app", blockedReason: "holds application data"
                )
            }
        }
    }

    /// Cargo build dirs: every profile's `incremental` dir is a pure cache (recommended), and so are the
    /// crates no project built or read for `staleDays` (`cargo sweep --time`): a shared dir keeps one copy
    /// per worktree path and flag set, and never drops one. Telling them apart needs this scan to arm the
    /// units (see `CargoStaleArtifacts`), so a profile is first watched for `staleDays`. A whole
    /// profile also drops `deps` and forces a full rebuild, so it is only ever picked by hand. A profile
    /// holding folders Cargo does not create (sidecars a build script copies in) is never emptied whole:
    /// its `deps`, `build`, `.fingerprint` and `examples` are offered instead, each checked to be Cargo's
    /// and each ticked only on its own, while the foreign folders and the binaries next to them stay.
    static func cargoItems(
        _ definition: CacheDefinition, buildDirDepth: Int, roots: [DirectoryNode], index: TreeIndex,
        inUse: InUseIndex, guardrail: DeletionGuard, now: Date = Date(), staleDays: Int = CargoStaleArtifacts.defaultDays,
        home: String = NSHomeDirectory()
    ) -> [CacheItem] {
        let multipleRoots = roots.count > 1
        var items: [CacheItem] = []
        // Arming writes access times: never in a measurement run.
        let mayArm = guardrail.refusal == nil
        let arming = CargoStaleArtifacts.ArmingRecords.load(home: home)
        var toArm: [String: (units: [String: CargoStaleArtifacts.Unit], records: [String: Int64])] = [:]
        defer { if mayArm { armProfiles(toArm, home: home) } }
        for root in roots {
            let buildDirs = buildDirDepth == 0 ? [root] : index.descendants(of: root, depth: buildDirDepth)
            for buildDir in buildDirs {
                // The entry root passed the gate when the catalog was built; per-workspace dirs are checked here.
                let dirProblem = buildDirDepth == 0 ? nil : CargoBuildDirectory.gateProblem(buildDir.path, guardrail: guardrail)
                for profile in CargoBuildDirectory.profiles(in: buildDir.path) {
                    let profilePath = buildDir.path + "/" + profile
                    guard let profileNode = index.node(at: profilePath) else { continue }
                    var relative = String(profilePath.dropFirst(root.path.count + 1))
                    if multipleRoots { relative = (root.path as NSString).lastPathComponent + "/" + relative }
                    let lock = CargoBuildDirectory.lockFile(forItemAt: profilePath)
                    let hazard = CargoBuildDirectory.profileHazard(profilePath)

                    var parts: [CacheItem] = []
                    if hazard.blocker != nil {
                        for (name, why) in CargoBuildDirectory.rebuildableProfileDirectories {
                            guard let node = index.node(at: profilePath + "/" + name) else { continue }
                            var notes = [why]
                            if node.total.hardlinkedBytes > 0 {
                                let freed = max(0, node.total.bytes - node.total.hardlinkedBytes)
                                notes.append("frees about \(ByteFormat.string(freed)): \(ByteFormat.string(node.total.hardlinkedBytes)) is hard-linked "
                                    + "and stays while its other link (the binaries next to it) does")
                            }
                            notes += inUse.referenceReasons(under: node.path)
                            // A full rebuild: only ever ticked on its own, never by a bulk selection.
                            parts.append(CacheItem(
                                id: definition.id + "/" + relative + "/" + name, entryID: definition.id, name: relative + "/" + name,
                                path: node.path, bytes: node.total.bytes, hardlinkedBytes: node.total.hardlinkedBytes,
                                lastUsedAt: date(node.total.latestModification), isRecommended: false,
                                reason: notes.joined(separator: "; "),
                                blockedReason: dirProblem ?? CargoBuildDirectory.subfolderProblem(node.path) ?? inUse.runningReason(under: node.path),
                                lockFile: lock, isManualPick: true
                            ))
                        }
                    }

                    parts.append(staleItem(
                        definition, profilePath: profilePath, relative: relative,
                        blocker: dirProblem ?? CargoStaleArtifacts.folderProblem(profilePath),
                        inUse: inUse, now: now, days: staleDays, records: arming.profiles[profilePath] ?? [:], toArm: &toArm
                    ))

                    if let incremental = index.node(at: profilePath + "/incremental") {
                        let problem = dirProblem ?? CargoBuildDirectory.subfolderProblem(incremental.path)
                        parts.append(CacheItem(
                            id: definition.id + "/" + relative + "/incremental", entryID: definition.id, name: relative + "/incremental",
                            path: incremental.path, bytes: incremental.total.bytes, hardlinkedBytes: incremental.total.hardlinkedBytes,
                            lastUsedAt: date(incremental.total.latestModification), isRecommended: incremental.total.bytes > 0,
                            isPreselectable: true, reason: "incremental compilation cache: rebuilt on the next build",
                            blockedReason: problem, lockFile: lock
                        ))
                    }

                    // No config DiskCare reads points to a leftover dir, but Cargo may still be sent there from
                    // places it cannot see (IDE settings, launchctl setenv, direnv, mise, a project outside the
                    // scan roots): only a profile no build wrote to for `leftoverIdleDays` is recommended.
                    let lastWrite = date(profileNode.total.latestModification)
                    let idleDays = lastWrite.map { Int(now.timeIntervalSince($0) / 86_400) }
                    let leftoverIsIdle = definition.isLeftoverBuildDir && (idleDays ?? 0) >= leftoverIdleDays
                    var notes = [!definition.isLeftoverBuildDir ? "all of \(profile)'s output: full rebuild"
                        : leftoverIsIdle ? "all of \(profile)'s output: no config uses this dir and nothing was built into it for \(idleDays ?? 0)d"
                        : "all of \(profile)'s output: no config DiskCare reads uses this dir, but something built into it "
                            + (idleDays.map { "\($0)d ago" } ?? "recently") + " (IDE, direnv, launchctl?): not recommended"]
                    if let warning = hazard.warning { notes.append(warning) }
                    let references = inUse.referenceReasons(under: profilePath)
                    notes += references
                    var blocker = hazard.blocker
                    if let base = blocker {
                        let offered = parts.filter { $0.isCleanable && $0.staleAfterDays == nil }.map { ($0.path as NSString).lastPathComponent + "/" }
                        blocker = base + (offered.isEmpty
                            ? ": run `cargo clean` in the project instead"
                            : ": clean \(offered.joined(separator: ", ")) below, or run `cargo clean` in the project")
                    }
                    items.append(CacheItem(
                        id: definition.id + "/" + relative, entryID: definition.id, name: relative, path: profilePath,
                        bytes: profileNode.total.bytes, hardlinkedBytes: profileNode.total.hardlinkedBytes,
                        // An idle leftover profile goes whole (still blocked by running binaries, locks and foreign
                        // folders; never preselected while something links into it).
                        lastUsedAt: lastWrite, isRecommended: leftoverIsIdle,
                        isPreselectable: leftoverIsIdle && references.isEmpty && hazard.warning == nil,
                        reason: notes.joined(separator: "; "),
                        blockedReason: dirProblem ?? blocker ?? inUse.runningReason(under: profilePath), lockFile: lock,
                        foreignEntries: hazard.foreign
                    ))
                    items += parts
                }
            }
        }
        return items
    }

    /// A profile's unused units (`<profile>/stale`). Queues the units for arming (`toArm`), so the next scans
    /// see which ones Cargo still reads; until the profile has been watched for `days` nothing is suggested.
    /// Needs the profile's own `.cargo-lock`: the one Cargo holds while building into it.
    static func staleItem(
        _ definition: CacheDefinition, profilePath: String, relative: String, blocker: String?, inUse: InUseIndex, now: Date, days: Int,
        records: [String: Int64], toArm: inout [String: (units: [String: CargoStaleArtifacts.Unit], records: [String: Int64])]
    ) -> CacheItem {
        let lock = CargoStaleArtifacts.lockFile(of: profilePath)
        let blocker = blocker ?? (lock == nil ? "no .cargo-lock in the profile: cannot make sure no build runs while cleaning" : nil)
        let units = CargoStaleArtifacts.survey(profile: profilePath)
        let cutoff = now.addingTimeInterval(-TimeInterval(days) * 86_400)
        let plan = CargoStaleArtifacts.plan(units, armedAt: records, cutoff: cutoff, inUse: CargoStaleArtifacts.usage(inUse, profile: profilePath))
        if blocker == nil {
            toArm[profilePath] = (units, CargoStaleArtifacts.armingRecords(units, records: records, now: now))
        }

        var notes: [String]
        if let first = records.values.min(), first <= Int64(cutoff.timeIntervalSince1970) {
            notes = ["\(plan.units.count) crate builds unused for \(days)+ days: rebuilt only if a project needs them again"]
        } else {
            let since = records.values.min().map { Date(timeIntervalSince1970: TimeInterval($0)) } ?? now
            let ready = since.addingTimeInterval(TimeInterval(days) * 86_400).formatted(date: .abbreviated, time: .omitted)
            notes = ["watching which crate builds are still used: unused ones are offered from \(ready)"]
        }
        if plan.keptInUse > 0 { notes.append("\(plan.keptInUse) more kept: in use") }
        return CacheItem(
            id: definition.id + "/" + relative + "/stale", entryID: definition.id, name: relative + "/stale",
            path: profilePath, bytes: plan.freedBytes, hardlinkedBytes: 0, lastUsedAt: plan.lastModifiedAt,
            isRecommended: plan.freedBytes > 0, isPreselectable: true, reason: notes.joined(separator: "; "),
            blockedReason: blocker, lockFile: lock, staleAfterDays: days, staleBytesByFolder: plan.freedBytesByFolder
        )
    }

    /// Writes the new arming times first (merged with what other processes recorded), then arms the files
    /// with the times now on disk; if the records cannot be written nothing is armed. FSEvents is told to
    /// ignore the profiles meanwhile: only access times change there.
    static func armProfiles(_ profiles: [String: (units: [String: CargoStaleArtifacts.Unit], records: [String: Int64])], home: String) {
        guard !profiles.isEmpty, let merged = CargoStaleArtifacts.ArmingRecords.merge(profiles.mapValues(\.records), home: home) else { return }
        for (profile, entry) in profiles {
            guard let records = merged[profile] else { continue }
            FSEventsWatcher.ignoreOwnChanges(under: profile) {
                CargoStaleArtifacts.arm(entry.units, records: records)
            }
        }
    }

    struct ItemCandidate {
        let id: String
        let name: String
        let node: DirectoryNode
        let lastUsedAt: Date?

        var directoryName: String { (node.path as NSString).lastPathComponent }
        var parentPath: String { (node.path as NSString).deletingLastPathComponent }
    }

    struct Mark {
        let reason: String
        let recommended: Bool
    }

    /// A leftover Cargo build dir's profile written to within this many days may still be used by a build
    /// DiskCare cannot see (a binary in `release/` run through PATH, an IDE's own target dir): not recommended.
    static let leftoverIdleDays = 14

    /// An old version touched this recently is probably still used by a pinned project.
    static let recentUseDays = 30

    /// Marks every candidate that is not among the newest `keep` of its group; it is recommended
    /// unless it was used within `recentUseDays`.
    static func olderVersions(_ candidates: [ItemCandidate], keep: Int, grouping: CacheItemRule.Grouping, now: Date) -> [String: Mark] {
        var groups: [String: [ItemCandidate]] = [:]
        for candidate in candidates {
            switch grouping {
            case .parent:
                groups[candidate.parentPath, default: []].append(candidate)
            case .namePrefix:
                // `chromium_headless_shell-1228` → group `chromium_headless_shell`; other names stay alone.
                guard let product = revisionedProduct(candidate.directoryName) else { continue }
                groups[candidate.parentPath + "/" + product, default: []].append(candidate)
            }
        }
        var marks: [String: Mark] = [:]
        for members in groups.values {
            let ordered = members.sorted {
                let (left, right) = (VersionNumber($0.directoryName), VersionNumber($1.directoryName))
                if left != right { return left > right }
                return ($0.lastUsedAt ?? .distantPast) > ($1.lastUsedAt ?? .distantPast)
            }
            guard let newest = ordered.first else { continue }
            for old in ordered.dropFirst(max(0, keep)) {
                let days = old.lastUsedAt.map { Int(now.timeIntervalSince($0) / 86_400) }
                if let days, days < recentUseDays {
                    marks[old.id] = Mark(reason: "older than \(newest.directoryName), but used \(days)d ago", recommended: false)
                } else {
                    marks[old.id] = Mark(reason: "older than \(newest.directoryName)", recommended: true)
                }
            }
        }
        return marks
    }

    /// Older provider versions, recommended only when the scanned projects are known not to use them.
    static func providerVersions(_ candidates: [ItemCandidate], roots: [DirectoryNode], used: Set<String>?, now: Date) -> [String: Mark] {
        var marks = olderVersions(candidates, keep: 1, grouping: .parent, now: now)
        for candidate in candidates {
            guard let root = roots.first(where: { candidate.node.path.hasPrefix($0.path + "/") }) else { continue }
            let key = String(candidate.node.path.dropFirst(root.path.count + 1))
            guard let used else {
                if let mark = marks[candidate.id], mark.recommended {
                    marks[candidate.id] = Mark(reason: mark.reason + "; scan projects to see whether it is still used", recommended: false)
                }
                continue
            }
            if used.contains(key) {
                marks[candidate.id] = Mark(reason: "used by a scanned project (lock file or .terraform)", recommended: false)
            }
        }
        return marks
    }

    /// `chromium-1228` → `chromium`; nil when the name does not end in `-<digits>`.
    static func revisionedProduct(_ name: String) -> String? {
        guard let dash = name.lastIndex(of: "-") else { return nil }
        let revision = name[name.index(after: dash)...]
        guard !revision.isEmpty, revision.allSatisfy({ $0.isASCII && $0.isNumber }), dash > name.startIndex else { return nil }
        return String(name[..<dash])
    }

    static func staleProjects(_ candidates: [ItemCandidate], staleDays: Int, now: Date) -> [String: Mark] {
        var marks: [String: Mark] = [:]
        for candidate in candidates where !candidate.directoryName.hasSuffix(".noindex") {
            guard let used = candidate.lastUsedAt else { continue }
            let days = Int(now.timeIntervalSince(used) / 86_400)
            if days >= staleDays { marks[candidate.id] = Mark(reason: "unused \(days)d", recommended: true) }
        }
        return marks
    }

    static func lastUsed(of node: DirectoryNode, rule: CacheItemRule) -> Date? {
        if case .projects = rule,
           let plist = NSDictionary(contentsOfFile: node.path + "/info.plist"),
           let accessed = plist["LastAccessedDate"] as? Date {
            return accessed
        }
        var info = stat()
        let directoryModified = stat(node.path, &info) == 0 ? Int64(info.st_mtimespec.tv_sec) : 0
        return date(max(node.total.latestModification, directoryModified))
    }

    static func date(_ seconds: Int64) -> Date? {
        seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil
    }
}

/// Lookups into a scan tree: roots by path and the shallow descendants of item roots.
struct TreeIndex {
    private let nodes: [DirectoryNode]
    private let roots: [String: Int]
    private let children: [Int32: [Int]]

    static let defaultDepth = 2

    /// Path → node for every indexed descendant.
    private let byPath: [String: Int]

    init(tree: ScanTree?, itemRoots: [String], maxDepth: Int = defaultDepth) {
        self.init(tree: tree, itemRoots: Dictionary(itemRoots.map { ($0, maxDepth) }, uniquingKeysWith: max))
    }

    /// `itemRoots`: root path → how many levels below it to index.
    init(tree: ScanTree?, itemRoots: [String: Int]) {
        nodes = tree?.nodes ?? []
        var roots: [String: Int] = [:]
        for (offset, node) in nodes.enumerated() where node.parent < 0 {
            roots[node.path] = offset
        }
        self.roots = roots

        // Children always have larger ids than their parent, so one forward pass finds shallow descendants.
        // Depth is counted down: a node indexes children while it has levels left.
        var remaining: [Int32: Int] = [:]
        for (path, depth) in itemRoots {
            if let offset = roots[path] { remaining[nodes[offset].id] = depth }
        }
        var children: [Int32: [Int]] = [:]
        var byPath: [String: Int] = [:]
        for (offset, node) in nodes.enumerated() where node.parent >= 0 {
            guard let left = remaining[node.parent], left > 0 else { continue }
            remaining[node.id] = left - 1
            children[node.parent, default: []].append(offset)
            byPath[node.path] = offset
        }
        self.children = children
        self.byPath = byPath
    }

    func node(at path: String) -> DirectoryNode? {
        byPath[path].map { nodes[$0] } ?? root(at: path)
    }

    func root(at path: String) -> DirectoryNode? {
        roots[path].map { nodes[$0] }
    }

    func descendants(of node: DirectoryNode, depth: Int) -> [DirectoryNode] {
        var level = [node]
        for _ in 0..<depth {
            level = level.flatMap { children[$0.id, default: []].map { nodes[$0] } }
        }
        return level
    }

    /// Every indexed descendant from depth 1 to `depth`.
    func descendants(of node: DirectoryNode, upTo depth: Int) -> [DirectoryNode] {
        var level = [node]
        var all: [DirectoryNode] = []
        for _ in 0..<depth {
            level = level.flatMap { children[$0.id, default: []].map { nodes[$0] } }
            all += level
        }
        return all
    }
}
