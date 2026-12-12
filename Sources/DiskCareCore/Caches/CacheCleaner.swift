import Darwin
import Foundation

/// One thing to clean: a whole cache entry or a single item inside it.
public struct CacheCleanTarget: Sendable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        case entry, item
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let safety: CacheSafety
    /// Entry: the cache directories. Item: the item directory.
    public let paths: [String]
    /// Directories an item must stay strictly inside (the entry's paths).
    public let containers: [String]
    /// Entry: its measured size. Item: what deleting it frees at least (hard links not counted).
    public let bytes: Int64
    public let nativeCommand: NativeCleanCommand?
    public let fallback: CacheFallback
    /// Lock held (flock) while an item is moved aside, so a concurrent build is never cut in half.
    public var lockFile: String? = nil
    /// Item: remove only the Cargo units inside `paths` unused for this many days (`CargoStaleArtifacts`).
    public var staleAfterDays: Int? = nil

    /// Human-readable plan for this target in the given mode.
    public func action(mode: CleanupMode, resolver: CommandResolver) -> String {
        if let staleAfterDays { return (mode == .trash ? "trash" : "delete") + " artifacts unused \(staleAfterDays)d+" }
        if kind == .item { return mode == .trash ? "trash dir" : "delete dir" }
        if let command = CacheCleaner.nativeCommand(for: self, mode: mode), resolver.resolve(command) != nil {
            return "run: \(command.display)"
        }
        guard fallback == .deleteContents else { return "not cleanable (no command)" }
        return mode == .trash ? "trash contents" : "delete contents"
    }
}

public struct CacheCleanOutcome: Sendable, Codable, Identifiable {
    public var id: String { target.id }
    public let target: CacheCleanTarget
    public let succeeded: Bool
    /// What was actually done (`brew cleanup -s`, `delete contents`…).
    public let action: String
    public let command: CommandResult?
    public let error: String?
    /// What the cleanup measured it freed, when that differs from the plan (stale artifacts are measured
    /// again right before they go).
    public var freedBytes: Int64? = nil
}

public struct CacheCleanResult: Sendable, Codable {
    public let outcomes: [CacheCleanOutcome]
    public let freeBytesBefore: Int64?
    public let freeBytesAfter: Int64?

    /// Measured change in `df` free space (only meaningful in delete mode).
    public var freedBytes: Int64? {
        guard let freeBytesBefore, let freeBytesAfter else { return nil }
        return freeBytesAfter - freeBytesBefore
    }
}

public enum CacheCleanError: Error, CustomStringConvertible {
    case unknownID(String)
    case userData(String)
    case notCleanable(String)
    case blocked(String, String)

    public var description: String {
        switch self {
        case .blocked(let id, let reason): "\(id) cannot be cleaned: \(reason)"
        case .unknownID(let id): "unknown cache id: \(id)"
        case .userData(let id): "\(id) holds user data and is never cleaned by DiskCare"
        case .notCleanable(let id): "\(id) cannot be cleaned (no cleanup command available)"
        }
    }
}

public enum CacheCleaner {
    /// Builds targets from ids (`homebrew`, `playwright/chromium-1228`). An item whose entry is also
    /// selected, or that lies inside another selected item, is dropped. Throws for unknown ids and for
    /// anything that must not be cleaned.
    public static func targets(ids: [String], in report: CacheReport) throws -> [CacheCleanTarget] {
        var targets: [CacheCleanTarget] = []
        var seen = Set<String>()
        for id in ids where seen.insert(id).inserted {
            if let entry = report.entry(id: id) {
                guard entry.safety.isCleanable else { throw CacheCleanError.userData(id) }
                guard entry.isCleanable else { throw CacheCleanError.notCleanable(id) }
                targets.append(CacheCleanTarget(
                    id: entry.id, kind: .entry, title: entry.title, safety: entry.safety, paths: entry.paths,
                    containers: entry.paths, bytes: entry.bytes, nativeCommand: entry.nativeCommand, fallback: entry.fallback
                ))
            } else if let item = report.item(id: id), let entry = report.entry(id: item.entryID) {
                guard entry.safety.isCleanable else { throw CacheCleanError.userData(id) }
                if let reason = item.blockedReason { throw CacheCleanError.blocked(id, reason) }
                targets.append(CacheCleanTarget(
                    id: item.id, kind: .item, title: "\(entry.title): \(item.name)", safety: entry.safety, paths: [item.path],
                    containers: entry.paths, bytes: item.estimatedFreedBytes, nativeCommand: nil, fallback: .deleteContents,
                    lockFile: item.lockFile, staleAfterDays: item.staleAfterDays
                ))
            } else {
                throw CacheCleanError.unknownID(id)
            }
        }
        // A stale-artifacts target removes only some files of its profile: it encloses no other item, and
        // goes when its profile is removed whole.
        let wholeEntries = Set(targets.filter { $0.kind == .entry }.map(\.id))
        let itemPaths = targets.filter { $0.kind == .item && $0.staleAfterDays == nil }.compactMap(\.paths.first)
        return targets.filter { target in
            guard target.kind == .item, let path = target.paths.first else { return true }
            return !wholeEntries.contains(where: { target.id.hasPrefix($0 + "/") })
                && !itemPaths.contains(where: { path.hasPrefix($0 + "/") || (target.staleAfterDays != nil && path == $0) })
        }.map { target in
            // Folders of the profile removed whole by another target: their stale bytes are counted there.
            guard target.staleAfterDays != nil, let path = target.paths.first, let item = report.item(id: target.id) else { return target }
            let overlap = itemPaths.filter { ($0 as NSString).deletingLastPathComponent == path }
                .reduce(Int64(0)) { $0 + (item.staleBytesByFolder[($1 as NSString).lastPathComponent] ?? 0) }
            guard overlap > 0 else { return target }
            var adjusted = CacheCleanTarget(
                id: target.id, kind: target.kind, title: target.title, safety: target.safety, paths: target.paths,
                containers: target.containers, bytes: max(0, target.bytes - overlap), nativeCommand: nil, fallback: target.fallback,
                lockFile: target.lockFile
            )
            adjusted.staleAfterDays = target.staleAfterDays
            return adjusted
        }
    }

    /// Cleans targets in parallel and measures free space before and after.
    public static func clean(
        _ targets: [CacheCleanTarget],
        mode: CleanupMode = .delete,
        resolver: CommandResolver = .standard(),
        home: String = NSHomeDirectory(),
        log: DeletionLog? = nil,
        control: CleanupControl? = nil,
        progress: (@Sendable (CacheCleanOutcome) -> Void)? = nil
    ) -> CacheCleanResult {
        let log = log ?? (SupportDirectory.isOverridden ? .standard : DeletionLog(path: home + "/Library/Application Support/DiskCare/deletions.jsonl"))
        let freeBefore = Cleaner.availableCapacity(at: home)
        let results = LockedArray<CacheCleanOutcome?>(repeating: nil, count: targets.count)
        DispatchQueue.concurrentPerform(iterations: targets.count) { index in
            // Logged before as well, so a crash mid-delete still leaves a trace.
            let target = targets[index]
            guard control?.begin(target.id) ?? true else { return }
            for path in target.paths {
                log.append(DeletionRecord(
                    path: path, bytes: target.paths.count == 1 ? target.bytes : 0, mode: mode.rawValue,
                    source: target.kind == .item ? "cache-item" : "cache-entry", result: "started", phase: "intent"
                ))
            }
            let outcome = clean(target, mode: mode, resolver: resolver, home: home)
            for path in outcome.target.paths {
                log.append(DeletionRecord(
                    path: path, bytes: outcome.target.paths.count == 1 ? outcome.freedBytes ?? outcome.target.bytes : 0, mode: outcome.action,
                    source: outcome.target.kind == .item ? "cache-item" : "cache-entry", result: outcome.error ?? "ok", phase: "result"
                ))
            }
            results[index] = outcome
            progress?(outcome)
        }
        return CacheCleanResult(
            outcomes: results.values.compactMap { $0 },
            freeBytesBefore: freeBefore,
            freeBytesAfter: Cleaner.availableCapacity(at: home)
        )
    }

    /// Native commands delete permanently, so in Trash mode they are only used when there is no fallback.
    static func nativeCommand(for target: CacheCleanTarget, mode: CleanupMode) -> NativeCleanCommand? {
        guard let command = target.nativeCommand else { return nil }
        return mode == .trash && target.fallback == .deleteContents ? nil : command
    }

    static func clean(_ target: CacheCleanTarget, mode: CleanupMode, resolver: CommandResolver, home: String) -> CacheCleanOutcome {
        func outcome(_ action: String, _ command: CommandResult? = nil, error: String? = nil, freedBytes: Int64? = nil) -> CacheCleanOutcome {
            CacheCleanOutcome(target: target, succeeded: error == nil, action: action, command: command, error: error, freedBytes: freedBytes)
        }
        guard target.safety.isCleanable else {
            return outcome("skipped", error: CacheCleanError.userData(target.id).description)
        }

        if target.kind == .item {
            let path = target.paths.first ?? ""
            // Containers come from the report: they must themselves be ordinary cache locations.
            let emptyCheck = DeletionGuard(roots: [], home: home)
            if let problem = target.containers.lazy.compactMap({ emptyCheck.checkEmptying($0) }).first {
                return outcome("skipped", error: "cache location refused: \(problem)")
            }
            let verdict = DeletionGuard(roots: target.containers, home: home).approveRemoval(path)
            if let problem = verdict.problem {
                return outcome("skipped", error: problem)
            }
            do {
                if let days = target.staleAfterDays {
                    // Units something runs or links are kept, not the whole profile. The lock is looked up again:
                    // without one nothing would stop a build from using what is being removed.
                    try Cleaner.verify(path, expected: verdict.identity)
                    guard let lockFile = CargoBuildDirectory.lockFile(forItemAt: path) else {
                        return outcome("skipped", error: "no Cargo lock file in \(path.abbreviatingHome): cannot make sure no build runs")
                    }
                    let sweep = try CargoStaleArtifacts.sweep(
                        profile: path, days: days, mode: mode, lockFile: lockFile,
                        armedAt: CargoStaleArtifacts.ArmingRecords.load(home: home).profiles[path] ?? [:], inUse: InUseIndex.snapshot(home: home)
                    )
                    var action = "\(mode == .trash ? "trashed" : "deleted") \(sweep.units) unused units"
                    if sweep.keptInUse > 0 { action += ", kept \(sweep.keptInUse) in use" }
                    return outcome(action, freedBytes: sweep.freedBytes)
                }
                if let lockFile = target.lockFile {
                    // Re-checked now: the report may be hours old (or restored from disk).
                    if let reason = InUseIndex(runningExecutables: InUseIndex.runningExecutablePaths(), commandLinks: [], referencingFiles: [])
                        .runningReason(under: path) {
                        return outcome("skipped", error: reason)
                    }
                    try Cleaner.removeTree(path, mode: mode, expected: verdict.identity, holdingLock: lockFile)
                } else if mode == .trash {
                    try Cleaner.trash(path, expected: verdict.identity)
                } else if Cleaner.isStagingName((path as NSString).lastPathComponent) {
                    try Cleaner.verify(path, expected: verdict.identity)
                    try Cleaner.removeStaged(path, original: path)
                } else {
                    try Cleaner.removeTree(path, expected: verdict.identity)
                }
                return outcome(mode == .trash ? "trash dir" : "delete dir")
            } catch {
                return outcome("delete dir", error: "\(error)")
            }
        }

        var commandResult: CommandResult?
        if let command = nativeCommand(for: target, mode: mode), let executable = resolver.resolve(command) {
            let result = CacheCommandRunner.run(
                executable: executable, arguments: command.arguments,
                timeout: command.timeoutSeconds, searchPaths: resolver.searchPaths
            )
            if result.succeeded { return outcome("run: \(command.display)", result) }
            commandResult = result
            guard target.fallback == .deleteContents else {
                let reason = result.timedOut ? "timed out" : "exit \(result.exitCode)"
                return outcome("run: \(command.display)", result, error: "\(command.display) failed (\(reason)): \(result.output.suffix(300))")
            }
        }
        guard target.fallback == .deleteContents else {
            return outcome("skipped", error: CacheCleanError.notCleanable(target.id).description)
        }

        let action = (commandResult != nil ? "command failed, " : "") + (mode == .trash ? "trash contents" : "delete contents")
        var errors: [String] = []
        for path in target.paths {
            let verdict = DeletionGuard(roots: [], home: home).approveEmptying(path)
            if let problem = verdict.problem {
                errors.append("\(path.abbreviatingHome): \(problem)")
                continue
            }
            errors += deleteContents(of: path, mode: mode, expected: verdict.identity)
        }
        return outcome(action, commandResult, error: errors.isEmpty ? nil : errors.prefix(3).joined(separator: "; "))
    }

    /// Last line of defence before emptying a directory: it must still be a real directory and not
    /// one of the broad locations that merely contain caches (nor an alias or parent of one).
    static func checkCacheRoot(_ path: String, home: String) -> String? {
        DeletionGuard(roots: [], home: home).checkEmptying(path)
    }

    /// Deletes every child of `root` and keeps `root` itself. Read-only trees (Go modules) are
    /// made writable and retried once. Stops if `root` stops being the approved directory.
    static func deleteContents(of root: String, mode: CleanupMode, expected: DeletionGuard.FileID? = nil) -> [String] {
        var errors: [String] = []
        for attempt in 0..<2 {
            errors = []
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            for name in names {
                do {
                    try Cleaner.verify(root, expected: expected)
                    try remove(root + "/" + name, mode: mode)
                } catch {
                    errors.append("\(name): \(error)")
                }
            }
            guard !errors.isEmpty, attempt == 0, mode == .delete else { break }
            makeWritable(root)
        }
        return errors
    }

    static func remove(_ path: String, mode: CleanupMode) throws {
        if mode == .trash {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            return
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        if (info.st_mode & S_IFMT) == S_IFDIR {
            try Cleaner.removeTree(path)
        } else if unlink(path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func makeWritable(_ root: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["-R", "u+w", root]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        _ = Subprocess.collect(process, pipe: nil, timeout: 300)
    }
}
