import Darwin
import Foundation

/// `cargo sweep --time N` for one profile of a shared build dir. Cargo names every unit it builds
/// `<name>-<hash>`: its `.fingerprint/` record, its `build/` dirs and its files in `deps/` and `examples/`
/// share that hash. A unit none of whose files was read or written for N days is removed whole, its
/// fingerprint first, so Cargo never trusts a record whose output is gone: it rebuilds the unit when a
/// project needs it again. Anything without such a hash (the binaries at the top of the profile, a
/// `cdylib` copy in `deps/`) stays, and so does `incremental/`, which has an item of its own.
///
/// "Read" needs care: APFS sets a file's access time on read only while it is older than the
/// modification time, so a fingerprint Cargo wrote once and reads on every no-op build keeps the time of
/// its first read. Each scan therefore *arms* the unit's files (access time set just below the
/// modification time, which stays) and records when; a later read by Cargo, rustc, the dynamic loader or
/// an `exec` moves the access time past the modification time again. The arming time is also written into
/// the access time itself (its nanoseconds), so the record and the disk must agree: a unit is unused only
/// when every file still carries exactly the access time it was armed with at the recorded time, that was
/// at least N days ago, and nothing was rewritten since. Any disagreement (a record restored from an old
/// copy, two scans arming at once) reads as used.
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

    /// One regular file of a unit; times in nanoseconds since 1970.
    struct File {
        let path: String
        let folder: String
        let id: DeletionGuard.FileID
        let links: Int
        let bytes: Int64
        let accessed: Int64
        let modified: Int64

        /// Still exactly as armed at `armedAt`: not read, not rewritten, armed at that very time.
        func isArmed(at armedAt: Int64) -> Bool { accessed == CargoStaleArtifacts.armedAccessTime(modified: modified, armedAt: armedAt) }
    }

    /// The access time arming at `armedAt` (seconds) gives a file: one second below its modification
    /// time, with the arming time in the nanoseconds. Always below the modification time, so the next
    /// read moves it.
    static func armedAccessTime(modified: Int64, armedAt: Int64) -> Int64 {
        (modified / 1_000_000_000 - 1) * 1_000_000_000 + armedAt % 1_000_000_000
    }

    struct Unit {
        let hash: String
        var members: [Member] = []
        var files: [File] = []
        /// Latest modification of any file or directory of the unit, in nanoseconds.
        var latestModification: Int64 = 0

        /// Every file as armed at `armedAt`, and nothing of the unit modified since.
        func isArmed(at armedAt: Int64) -> Bool {
            latestModification < armedAt * 1_000_000_000 && files.allSatisfy { $0.isArmed(at: armedAt) }
        }
    }

    struct Plan {
        /// Units unused for the period, sorted by hash.
        let units: [Unit]
        /// What removing them frees (a hard link kept elsewhere is not counted), per profile folder.
        let freedBytesByFolder: [String: Int64]
        /// Unused units kept because something runs or links a file of theirs.
        let keptInUse: Int

        var freedBytes: Int64 { freedBytesByFolder.values.reduce(0, +) }
        var lastModifiedAt: Date? {
            units.map(\.latestModification).max().flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0 / 1_000_000_000)) : nil }
        }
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

    // MARK: Survey

    /// Every unit of `profile`, by hash. Only stats files, so access times stay as they are.
    static func survey(profile: String) -> [String: Unit] {
        var units: [String: Unit] = [:]
        for folder in folders where CachePaths.isRealDirectory(profile + "/" + folder) {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: profile + "/" + folder)) ?? []).sorted()
            for name in names where !name.hasPrefix(".") {
                guard let hash = unitHash(name) else { continue }
                var unit = units[hash] ?? Unit(hash: hash)
                unit.members.append(Member(folder: folder, name: name))
                units[hash] = unit
            }
        }
        for hash in units.keys { units[hash] = remeasured(units[hash]!, profile: profile) }
        return units
    }

    /// The unit with its files measured again (members that are gone are dropped).
    static func remeasured(_ unit: Unit, profile: String) -> Unit {
        var fresh = Unit(hash: unit.hash)
        for member in unit.members {
            var info = stat()
            guard lstat(profile + "/" + member.relative, &info) == 0 else { continue }
            fresh.members.append(member)
            measure(profile + "/" + member.relative, folder: member.folder, into: &fresh)
        }
        return fresh
    }

    /// Adds a file or tree to the unit. Directory access times are ignored: listing a directory (this
    /// scan, Spotlight) sets them; their modification time counts (Cargo adds and removes entries).
    private static func measure(_ path: String, folder: String, into unit: inout Unit) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        let modified = nanoseconds(info.st_mtimespec)
        unit.latestModification = max(unit.latestModification, modified)
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
                measure(path + "/" + name, folder: folder, into: &unit)
            }
        case S_IFREG:
            unit.files.append(File(
                path: path, folder: folder, id: DeletionGuard.FileID(info), links: Int(info.st_nlink),
                bytes: Int64(info.st_blocks) * 512, accessed: nanoseconds(info.st_atimespec), modified: modified
            ))
        default:
            break
        }
    }

    private static func nanoseconds(_ time: timespec) -> Int64 {
        Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
    }

    // MARK: Plan

    /// Whether the unit, armed at `armedAt` (seconds since 1970), went unused since and that was before `cutoff`.
    static func isUnused(_ unit: Unit, armedAt: Int64?, cutoff: Date) -> Bool {
        guard let armedAt, armedAt <= Int64(cutoff.timeIntervalSince1970) else { return false }
        return unit.isArmed(at: armedAt)
    }

    /// The units unused since `cutoff`. `inUse(relative)` tells whether something runs or links
    /// `<folder>/<name>` (or a file inside it): such a unit is kept.
    static func plan(_ units: [String: Unit], armedAt: [String: Int64], cutoff: Date, inUse: (String) -> Bool = { _ in false }) -> Plan {
        let unused = units.values.filter { isUnused($0, armedAt: armedAt[$0.hash], cutoff: cutoff) }
        let stale = unused.filter { !$0.members.contains { inUse($0.relative) } }.sorted { $0.hash < $1.hash }

        var freed: [String: Int64] = [:]
        var links: [DeletionGuard.FileID: (seen: Int, file: File)] = [:]
        for file in stale.flatMap(\.files) {
            if file.links > 1 {
                links[file.id] = ((links[file.id]?.seen ?? 0) + 1, file)
            } else {
                freed[file.folder, default: 0] += file.bytes
            }
        }
        for (seen, file) in links.values where seen >= file.links {
            freed[file.folder, default: 0] += file.bytes
        }
        return Plan(units: stale, freedBytesByFolder: freed, keptInUse: unused.count - stale.count)
    }

    // MARK: Arming

    /// When each unit of each profile was last armed: `[profile: [hash: seconds since 1970]]`. Kept in
    /// DiskCare's support directory; losing it only delays suggestions (units count as armed now).
    struct ArmingRecords: Codable {
        var profiles: [String: [String: Int64]] = [:]

        static func path(home: String) -> String {
            (SupportDirectory.isOverridden ? SupportDirectory.path : home + "/Library/Application Support/DiskCare") + "/cargo-arming.json"
        }

        static func load(home: String) -> ArmingRecords {
            guard let data = FileManager.default.contents(atPath: path(home: home)),
                  let records = try? JSONDecoder().decode(ArmingRecords.self, from: data) else { return ArmingRecords() }
            return records
        }

        /// Writes `profiles` into the records on disk, holding an flock so concurrent scans (the app and the
        /// CLI) do not lose each other's updates: per unit the newest arming time wins, units a profile no
        /// longer has are forgotten. Returns the records now on disk for those profiles; nil when they could
        /// not be written, and then nothing may be armed.
        static func merge(_ profiles: [String: [String: Int64]], home: String) -> [String: [String: Int64]]? {
            let path = path(home: home)
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let descriptor = open(path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { return nil }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX) == 0 else { return nil }
            var records = load(home: home)
            var merged: [String: [String: Int64]] = [:]
            for (profile, units) in profiles {
                let onDisk = records.profiles[profile] ?? [:]
                merged[profile] = units.reduce(into: [:]) { result, unit in result[unit.key] = max(unit.value, onDisk[unit.key] ?? 0) }
                records.profiles[profile] = merged[profile]
            }
            guard let data = try? JSONEncoder().encode(records),
                  (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil else { return nil }
            return merged
        }
    }

    /// The arming records for a profile after this scan: units still exactly as armed keep their time,
    /// the others (read, rewritten, new, or out of step with the record) are armed `now`. Units that are gone
    /// are forgotten. Nothing is written here.
    static func armingRecords(_ units: [String: Unit], records: [String: Int64], now: Date) -> [String: Int64] {
        let seconds = Int64(now.timeIntervalSince1970)
        return units.values.reduce(into: [:]) { result, unit in
            if let armedAt = records[unit.hash], unit.isArmed(at: armedAt) {
                result[unit.hash] = armedAt
            } else {
                result[unit.hash] = seconds
            }
        }
    }

    /// Arms the files of every unit not already armed at its recorded time. Call only once `records` are
    /// on disk: a file armed for a time the records do not hold would read as used, never as unused.
    static func arm(_ units: [String: Unit], records: [String: Int64]) {
        for unit in units.values {
            guard let armedAt = records[unit.hash], !unit.isArmed(at: armedAt) else { continue }
            for file in unit.files where !file.isArmed(at: armedAt) {
                let accessed = armedAccessTime(modified: file.modified, armedAt: armedAt)
                var times = [timespec(tv_sec: Int(accessed / 1_000_000_000), tv_nsec: Int(accessed % 1_000_000_000)),
                             timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))]
                // A file that cannot be armed reads as used: its unit is armed again next time, never removed.
                _ = utimensat(AT_FDCWD, file.path, &times, AT_SYMLINK_NOFOLLOW)
            }
        }
    }

    // MARK: In use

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

    /// The profile's own `.cargo-lock` (a regular file, not a link), which Cargo holds while building into
    /// it; never a lock of the directory above.
    static func lockFile(of profile: String) -> String? {
        var info = stat()
        let path = profile + "/.cargo-lock"
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG ? path : nil
    }

    /// What the profile's folders say about being Cargo's own; nil when every present one is.
    static func folderProblem(_ profile: String) -> String? {
        folders.lazy.map { profile + "/" + $0 }.filter { FileManager.default.fileExists(atPath: $0) }
            .compactMap(CargoBuildDirectory.subfolderProblem).first
    }

    // MARK: Sweep

    struct Sweep {
        let units: Int
        let freedBytes: Int64
        let keptInUse: Int
    }

    /// Finds the unused units of `profile` without holding Cargo's lock (the slow part), then, holding it
    /// (so no build starts or runs meanwhile), measures just those again and moves the still unused ones
    /// aside; deletes or trashes them after. Refuses without a lock file: nothing would stop a build.
    static func sweep(
        profile: String, days: Int, mode: CleanupMode, lockFile: String, armedAt: [String: Int64], inUse: InUseIndex, now: Date = Date()
    ) throws -> Sweep {
        let cutoff = now.addingTimeInterval(-TimeInterval(days) * 86_400)
        let isUsed = usage(inUse, profile: profile)
        if let problem = folderProblem(profile) { throw CleanupError.refused(problem) }
        let candidates = plan(survey(profile: profile), armedAt: armedAt, cutoff: cutoff, inUse: isUsed).units

        // A failure halfway stops the moves; what was already moved aside is still removed below.
        let moved = try Cleaner.withLock(lockFile, mustExist: true) { () throws -> (plan: Plan, staging: String?, error: (any Error)?) in
            if let problem = folderProblem(profile) { throw CleanupError.refused(problem) }
            let current = Dictionary(uniqueKeysWithValues: candidates.map { ($0.hash, remeasured($0, profile: profile)) })
            let plan = plan(current, armedAt: armedAt, cutoff: cutoff, inUse: isUsed)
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
        if let staging = moved.staging {
            if mode == .trash {
                try trash(staging, profile: profile, days: days, now: now)
            } else {
                try Cleaner.removeStaged(staging, original: profile)
            }
        }
        if let error = moved.error { throw error }
        return Sweep(units: moved.plan.units.count, freedBytes: moved.plan.freedBytes, keptInUse: moved.plan.keptInUse)
    }

    /// Moves the staging folder to the Trash under a name that says what it holds.
    private static func trash(_ staging: String, profile: String, days: Int, now: Date) throws {
        var trashed: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: staging), resultingItemURL: &trashed)
        guard let trashed = trashed as URL? else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let profileName = profile.split(separator: "/").suffix(2).joined(separator: " ")
        let name = "Cargo artifacts unused \(days)d+ (\(profileName)) \(formatter.string(from: now))"
        // The contents are in the Trash either way; only the name is cosmetic.
        try? FileManager.default.moveItem(at: trashed, to: trashed.deletingLastPathComponent().appendingPathComponent(name))
    }
}
