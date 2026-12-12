import Darwin
import Foundation

/// `cargo sweep --time N` for one profile of a shared build dir. Cargo names every unit it builds
/// `<name>-<hash>`: its `.fingerprint/` record, its `build/` dirs and its files in `deps/` and `examples/`
/// share that hash. A unit none of whose files was read or written for N days is removed whole, its
/// fingerprint first, so Cargo never trusts a record whose output is gone: it rebuilds the unit when a
/// project needs it again. Anything without such a hash (the binaries at the top of the profile, a
/// `cdylib` copy in `deps/`) stays, and so does `incremental/`, which has an item of its own.
enum CargoStaleArtifacts {
    static let defaultDays = 7

    /// Profile folders swept, fingerprints first: a unit only partly moved away has lost its record.
    static let folders = [".fingerprint", "deps", "build", "examples"]

    /// One `<folder>/<name>` entry of a unit.
    struct Member: Hashable {
        let folder: String
        let name: String

        var relative: String { folder + "/" + name }
    }

    struct Unit {
        let hash: String
        var members: [Member] = []
        /// Latest access or modification of any file in the unit (seconds since 1970).
        var lastUsed: Int64 = 0
        /// Allocated bytes of files with a single link.
        var bytes: Int64 = 0
        /// Files with more links: freed only when every link goes.
        var linkedFiles: [(id: DeletionGuard.FileID, links: Int, bytes: Int64)] = []
    }

    struct Plan {
        /// Units unused for the period, sorted by hash.
        let units: [Unit]
        /// What removing them frees (a hard link kept elsewhere is not counted).
        let freedBytes: Int64
        /// Unused units kept because something runs or links a file of theirs.
        let keptInUse: Int

        var lastUsedAt: Date? { units.map(\.lastUsed).max().flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil } }
    }

    /// The hash Cargo appends to a unit's name: 16 lowercase hex digits after the last dash of the name
    /// up to its first dot (`libserde-1f2e3d4c5b6a7980.rlib`, `app-1f2e3d4c5b6a7980.dSYM`). Nil otherwise.
    static func unitHash(_ name: String) -> String? {
        let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        guard let dash = stem.lastIndex(of: "-"), dash != stem.startIndex else { return nil }
        let hash = stem[stem.index(after: dash)...]
        guard hash.count == 16, hash.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return String(hash)
    }

    /// The units of `profile` not used since `cutoff`. `inUse(relative)` tells whether something runs or
    /// links `<folder>/<name>` (or a file inside it): such a unit is kept. Only stats files, so last-access
    /// times stay as they are.
    static func plan(profile: String, cutoff: Date, inUse: (String) -> Bool = { _ in false }) -> Plan {
        var units: [String: Unit] = [:]
        for folder in folders where CachePaths.isRealDirectory(profile + "/" + folder) {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: profile + "/" + folder)) ?? []).sorted()
            for name in names where !name.hasPrefix(".") {
                guard let hash = unitHash(name) else { continue }
                var unit = units[hash] ?? Unit(hash: hash)
                unit.members.append(Member(folder: folder, name: name))
                measure(profile + "/" + folder + "/" + name, into: &unit)
                units[hash] = unit
            }
        }
        let limit = Int64(cutoff.timeIntervalSince1970)
        let unused = units.values.filter { $0.lastUsed < limit }
        let stale = unused.filter { !$0.members.contains { inUse($0.relative) } }.sorted { $0.hash < $1.hash }

        var freed: Int64 = 0
        var links: [DeletionGuard.FileID: (seen: Int, links: Int, bytes: Int64)] = [:]
        for unit in stale {
            freed += unit.bytes
            for file in unit.linkedFiles {
                let known = links[file.id] ?? (0, file.links, file.bytes)
                links[file.id] = (known.seen + 1, known.links, known.bytes)
            }
        }
        freed += links.values.filter { $0.seen >= $0.links }.reduce(0) { $0 + $1.bytes }
        return Plan(units: stale, freedBytes: freed, keptInUse: unused.count - stale.count)
    }

    /// Adds a file or tree to the unit. Directory access times are ignored: listing a directory (this
    /// scan, Spotlight) sets them; their modification time counts (Cargo adds and removes entries).
    private static func measure(_ path: String, into unit: inout Unit) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        let modified = Int64(info.st_mtimespec.tv_sec)
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            unit.lastUsed = max(unit.lastUsed, modified)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
                measure(path + "/" + name, into: &unit)
            }
        case S_IFREG:
            unit.lastUsed = max(unit.lastUsed, modified, Int64(info.st_atimespec.tv_sec))
            let bytes = Int64(info.st_blocks) * 512
            if info.st_nlink > 1 {
                unit.linkedFiles.append((DeletionGuard.FileID(info), Int(info.st_nlink), bytes))
            } else {
                unit.bytes += bytes
            }
        default:
            unit.lastUsed = max(unit.lastUsed, modified)
        }
    }

    /// Whether `relative` (`deps/app-<hash>`) of the profile, or anything inside it, is run, linked from a
    /// bin directory, or named in a LaunchAgent / MCP config.
    static func usage(_ inUse: InUseIndex, profile: String) -> (String) -> Bool {
        let spellings = Array(Set([profile, InUseIndex.canonical(profile)]))
        var used = Set<String>()
        for path in inUse.runningExecutables + inUse.commandLinks.map(\.target) {
            for spelling in spellings where path.hasPrefix(spelling + "/") {
                used.insert(unitPath(String(path.dropFirst(spelling.count + 1))))
            }
        }
        for file in inUse.referencingFiles {
            for spelling in spellings {
                var rest = file.text[...]
                while let range = rest.range(of: spelling + "/") {
                    let tail = rest[range.upperBound...].prefix { !"\"' \n\t,;:<>".contains($0) }
                    used.insert(unitPath(String(tail)))
                    rest = rest[range.upperBound...]
                }
            }
        }
        return { used.contains($0) }
    }

    /// `deps/app-1/x/y` → `deps/app-1`.
    private static func unitPath(_ relative: String) -> String {
        relative.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false).prefix(2).joined(separator: "/")
    }

    /// What the profile's folders say about being Cargo's own; nil when every present one is.
    static func folderProblem(_ profile: String) -> String? {
        folders.lazy.map { profile + "/" + $0 }.filter { FileManager.default.fileExists(atPath: $0) }
            .compactMap(CargoBuildDirectory.subfolderProblem).first
    }

    struct Sweep {
        let units: Int
        let freedBytes: Int64
        let keptInUse: Int
    }

    /// Moves the unused units of `profile` aside while holding Cargo's lock (so no build starts or runs
    /// meanwhile, and what it last used is measured under that lock), then deletes or trashes them.
    static func sweep(profile: String, days: Int, mode: CleanupMode, lockFile: String?, inUse: InUseIndex, now: Date = Date()) throws -> Sweep {
        let cutoff = now.addingTimeInterval(-TimeInterval(days) * 86_400)
        let isUsed = usage(inUse, profile: profile)
        // A failure halfway stops the moves; what was already moved aside is still removed below.
        let moveAside = { () throws -> (plan: Plan, staging: String?, error: (any Error)?) in
            if let problem = folderProblem(profile) { throw CleanupError.refused(problem) }
            let plan = plan(profile: profile, cutoff: cutoff, inUse: isUsed)
            guard !plan.units.isEmpty else { return (plan, nil, nil) }
            let staging = profile + "/" + Cleaner.stagingPrefix + UUID().uuidString
            guard mkdir(staging, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            var created = Set<String>()
            do {
                for unit in plan.units {
                    // Fingerprint first (`folders` order): a unit stopped halfway is rebuilt, never trusted.
                    let members = unit.members.sorted { folders.firstIndex(of: $0.folder) ?? 0 < folders.firstIndex(of: $1.folder) ?? 0 }
                    for member in members {
                        let folder = profile + "/" + member.folder
                        guard CachePaths.isRealDirectory(folder) else { throw CleanupError.changed(folder) }
                        if created.insert(member.folder).inserted, mkdir(staging + "/" + member.folder, 0o700) != 0 {
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        guard rename(folder + "/" + member.name, staging + "/" + member.relative) == 0 else {
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                    }
                }
            } catch {
                return (plan, staging, error)
            }
            return (plan, staging, nil)
        }
        let moved = try lockFile.map { try Cleaner.withLock($0, moveAside) } ?? moveAside()
        if let staging = moved.staging {
            if mode == .trash {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: staging), resultingItemURL: nil)
            } else {
                try Cleaner.removeStaged(staging, original: profile)
            }
        }
        if let error = moved.error { throw error }
        return Sweep(units: moved.plan.units.count, freedBytes: moved.plan.freedBytes, keptInUse: moved.plan.keptInUse)
    }
}
