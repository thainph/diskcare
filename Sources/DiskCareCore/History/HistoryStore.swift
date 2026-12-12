import Foundation
import SQLite3

/// One recorded scan (summary row).
public struct ScanRecord: Sendable, Codable, Identifiable, Equatable {
    public let id: Int64
    public let scannedAt: Date
    public let roots: [String]
    public let scannedBytes: Int64
    public let regenerableBytes: Int64
    public let artifactCount: Int
    /// Free space for important usage at scan time (includes purgeable; see `free_samples` for `df` free).
    public let freeBytes: Int64?
    public let dockerBytes: Int64?
    /// Bytes inside projects (`ScanReport.projectBytes`); nil for scans recorded before schema v5.
    public var projectBytes: Int64? = nil

    /// Whether `path` lies inside one of the scanned roots.
    public func covers(_ path: String) -> Bool {
        roots.contains { root in
            root == "/" || path == root || path.hasPrefix(root + "/")
        }
    }
}

/// A repository's totals at one scan (main checkout + linked worktrees).
public struct RepositorySize: Sendable, Codable, Equatable {
    public let mainPath: String
    /// Linked worktrees (the main checkout not counted).
    public let worktreeCount: Int
    public let totalBytes: Int64
    public let artifactBytes: Int64
    /// Main checkout first.
    public let worktreePaths: [String]

    public init(mainPath: String, worktreeCount: Int, totalBytes: Int64, artifactBytes: Int64, worktreePaths: [String]) {
        self.mainPath = mainPath
        self.worktreeCount = worktreeCount
        self.totalBytes = totalBytes
        self.artifactBytes = artifactBytes
        self.worktreePaths = worktreePaths
    }
}

public struct FreeSpacePoint: Sendable, Codable, Equatable {
    public let date: Date
    public let freeBytes: Int64
}

/// Size change of one artifact (or workspace) between two scans.
public struct GrowthEntry: Sendable, Codable, Identifiable, Equatable {
    public var id: String { path }
    public let path: String
    /// Nil for a workspace (whole repository/worktree total).
    public let kind: ArtifactKind?
    public let bytesThen: Int64
    public let bytesNow: Int64
    /// Absent from the baseline scan although its location was scanned.
    public let isNew: Bool
    public let since: Date
    public let until: Date

    public var delta: Int64 { bytesNow - bytesThen }
    /// Growth relative to the baseline; nil for new entries.
    public var ratio: Double? { bytesThen > 0 ? Double(delta) / Double(bytesThen) : nil }

    public init(path: String, kind: ArtifactKind?, bytesThen: Int64, bytesNow: Int64, isNew: Bool, since: Date, until: Date) {
        self.path = path
        self.kind = kind
        self.bytesThen = bytesThen
        self.bytesNow = bytesNow
        self.isNew = isNew
        self.since = since
        self.until = until
    }
}

/// Scan history in SQLite (WAL). Safe to share across threads; calls are serialized.
public final class HistoryStore: @unchecked Sendable {
    public static var defaultPath: String {
        SupportDirectory.path + "/history.sqlite"
    }

    /// Artifacts/workspaces smaller than this are not stored (keeps the DB small: a home scan
    /// can find thousands of tiny `__pycache__` dirs). Growth from below this counts as "new".
    public let minimumStoredBytes: Int64
    public let path: String

    let database: SQLiteDatabase
    private let lock = NSLock()

    public init(path: String = HistoryStore.defaultPath, minimumStoredBytes: Int64 = 1_000_000) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        self.path = path
        self.minimumStoredBytes = minimumStoredBytes
        database = try Self.openRecovering(path: path)
    }

    /// Schema version of the newest migration.
    static var schemaVersion: Int64 { Int64(migrations.count) }

    /// Suffix the database (and its `-wal`) is renamed to when it is found corrupt.
    public static let corruptSuffix = ".corrupt"

    /// History is a convenience: a corrupt or unreadable database (truncated by a crash, not a database at all)
    /// is set aside as `history.sqlite.corrupt` and a fresh one is started rather than failing for good.
    /// Busy, permission and I/O errors are thrown as they are: the file may be fine.
    static func openRecovering(path: String) throws -> SQLiteDatabase {
        do {
            return try open(path: path)
        } catch let error as SQLiteError where error.isCorruption {
            guard setAside(path) else {
                // Never delete what cannot be moved: leave it in place and keep this run's history in memory.
                DiskCareLog.history.fault("History database is corrupt (\(error.description, privacy: .public)) and cannot be moved aside; using a temporary in-memory history")
                return try open(path: ":memory:")
            }
            DiskCareLog.history.fault("History database is corrupt (\(error.description, privacy: .public)); set aside, starting a new one")
            return try open(path: path)
        }
    }

    private static func open(path: String) throws -> SQLiteDatabase {
        let database = try SQLiteDatabase(path: path)
        try database.execute("PRAGMA journal_mode = WAL")
        try database.execute("PRAGMA synchronous = NORMAL")
        try database.execute("PRAGMA foreign_keys = ON")
        // A checkpoint truncates the WAL back to this size (it otherwise keeps its largest size forever).
        try database.execute("PRAGMA journal_size_limit = \(walSizeLimit)")
        let check = try database.query("PRAGMA quick_check(1)") { $0.text(0) }.first ?? ""
        guard check == "ok" else { throw SQLiteError(code: SQLITE_CORRUPT, message: "quick_check: \(check)") }
        try migrate(database)
        return database
    }

    static let walSizeLimit = 4 << 20

    /// Moves the database and its WAL aside as `.corrupt` (atomically replacing an older corrupt copy); the
    /// shared-memory index is rebuilt by SQLite. Nothing is deleted: when a move fails, everything is put back
    /// where it was and false is returned.
    static func setAside(_ path: String) -> Bool {
        let target = path + corruptSuffix
        guard rename(path, target) == 0 else { return false }
        if rename(path + "-wal", target + "-wal") != 0, errno != ENOENT {
            _ = rename(target, path)
            return false
        }
        unlink(path + "-shm")
        return true
    }

    /// Applies each migration newer than `PRAGMA user_version`, one transaction per step.
    /// A database written by a newer version (higher user_version) is left untouched: migrations only add
    /// tables and nullable columns, so this version's statements still work on it.
    private static func migrate(_ database: SQLiteDatabase) throws {
        let version = try database.query("PRAGMA user_version") { $0.int(0) }.first ?? 0
        if version > schemaVersion {
            DiskCareLog.history.notice("History schema v\(version) is newer than this build's v\(schemaVersion); using it as is")
        }
        for (index, sql) in migrations.enumerated() where Int64(index + 1) > version {
            try database.transaction {
                try database.execute(sql)
                try database.execute("PRAGMA user_version = \(index + 1)")
            }
        }
    }

    /// Migration N (1-based) brings the schema to version N. Append only; never edit a shipped step.
    private static let migrations: [String] = [
        // v1: scans with artifact/workspace sizes, watcher state.
        """
        CREATE TABLE IF NOT EXISTS scans (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            time REAL NOT NULL,
            roots TEXT NOT NULL,
            scanned_bytes INTEGER NOT NULL,
            regenerable_bytes INTEGER NOT NULL,
            artifact_count INTEGER NOT NULL,
            free_bytes INTEGER,
            docker_bytes INTEGER
        );
        CREATE INDEX IF NOT EXISTS scans_time ON scans(time);
        CREATE TABLE IF NOT EXISTS artifact_sizes (
            scan_id INTEGER NOT NULL REFERENCES scans(id) ON DELETE CASCADE,
            path TEXT NOT NULL,
            kind TEXT NOT NULL,
            bytes INTEGER NOT NULL,
            PRIMARY KEY (scan_id, path)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS workspace_sizes (
            scan_id INTEGER NOT NULL REFERENCES scans(id) ON DELETE CASCADE,
            path TEXT NOT NULL,
            bytes INTEGER NOT NULL,
            artifact_bytes INTEGER NOT NULL,
            PRIMARY KEY (scan_id, path)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS watch_state (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """,
        // v2: periodic free-space samples (independent of scans) and cache entry sizes per cache scan.
        // Cache scans run on their own (Caches page, CLI), so they get their own scan table.
        """
        CREATE TABLE free_samples (
            time REAL NOT NULL,
            available_bytes INTEGER NOT NULL,
            important_bytes INTEGER,
            volume_used_bytes INTEGER
        );
        CREATE INDEX free_samples_time ON free_samples(time);
        CREATE TABLE cache_scans (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            time REAL NOT NULL
        );
        CREATE INDEX cache_scans_time ON cache_scans(time);
        CREATE TABLE cache_sizes (
            scan_id INTEGER NOT NULL REFERENCES cache_scans(id) ON DELETE CASCADE,
            entry_id TEXT NOT NULL,
            bytes INTEGER NOT NULL,
            PRIMARY KEY (scan_id, entry_id)
        ) WITHOUT ROWID;
        """,
        // v3: per-object sizes for the growth feed (Docker objects, home folders, apps in Application Support),
        // live watcher alerts (survive restarts) and "Ignore" acknowledgements.
        """
        CREATE TABLE object_scans (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source TEXT NOT NULL,
            time REAL NOT NULL,
            total_bytes INTEGER NOT NULL
        );
        CREATE INDEX object_scans_source_time ON object_scans(source, time);
        CREATE TABLE object_sizes (
            scan_id INTEGER NOT NULL REFERENCES object_scans(id) ON DELETE CASCADE,
            object_id TEXT NOT NULL,
            title TEXT NOT NULL,
            path TEXT,
            bytes INTEGER NOT NULL,
            PRIMARY KEY (scan_id, object_id)
        ) WITHOUT ROWID;
        CREATE TABLE growth_alerts (
            time REAL NOT NULL,
            path TEXT NOT NULL,
            kind TEXT NOT NULL,
            bytes INTEGER NOT NULL,
            previous_bytes INTEGER NOT NULL,
            baseline_bytes INTEGER NOT NULL,
            reason TEXT NOT NULL,
            reason_bytes INTEGER NOT NULL,
            window_seconds REAL
        );
        CREATE INDEX growth_alerts_time ON growth_alerts(time);
        CREATE TABLE growth_ack (
            id TEXT PRIMARY KEY,
            bytes INTEGER NOT NULL,
            at REAL NOT NULL
        );
        """,
        // v4: per-repository totals (main checkout + linked worktrees) at each scan, for repository rows in
        // the growth feed. Worktree paths are newline-separated, main checkout first.
        """
        CREATE TABLE repository_sizes (
            scan_id INTEGER NOT NULL REFERENCES scans(id) ON DELETE CASCADE,
            main_path TEXT NOT NULL,
            worktree_count INTEGER NOT NULL,
            total_bytes INTEGER NOT NULL,
            artifact_bytes INTEGER NOT NULL,
            worktree_paths TEXT NOT NULL,
            PRIMARY KEY (scan_id, main_path)
        ) WITHOUT ROWID;
        """,
        // v5: bytes inside projects at each scan, so the scan's remainder splits like the space breakdown
        // (files in projects vs. the rest of home).
        """
        ALTER TABLE scans ADD COLUMN project_bytes INTEGER;
        """,
        // v6: the directory each cache entry measured. Entry ids of configured locations are positional
        // (`cargo-target-shared`, `-2`), so growth of such a location is matched by path.
        """
        ALTER TABLE cache_sizes ADD COLUMN path TEXT;
        """,
    ]

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Recording

    /// Stores a scan summary plus per-artifact and per-workspace sizes; prunes old history.
    @discardableResult
    public func record(report: ScanReport, freeBytes: Int64?, dockerBytes: Int64? = nil) throws -> ScanRecord {
        // Sizes compare against `scanned_bytes` ("other files" = scanned − artifacts), so checkouts measured by
        // worktree discovery's extra scans are left out here; they count in the repository totals only.
        let artifacts = report.scannedArtifacts, workspaces = report.scannedWorkspaces
        let regenerableBytes = artifacts.reduce(0) { $0 + $1.totals.bytes }
        let projectBytes = report.projectBytes
        let rootsJSON = String(decoding: try JSONEncoder().encode(report.roots), as: UTF8.self)
        let record = try logFailure("scan") { try locked {
            try database.transaction { () throws -> ScanRecord in
                try database.run(
                    "INSERT INTO scans (time, roots, scanned_bytes, regenerable_bytes, artifact_count, free_bytes, docker_bytes, project_bytes) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                    [
                        .double(report.scannedAt.timeIntervalSince1970), .text(rootsJSON),
                        .int(report.stats.bytes), .int(regenerableBytes), .int(Int64(artifacts.count)),
                        freeBytes.map(SQLValue.int) ?? .null, dockerBytes.map(SQLValue.int) ?? .null, .int(projectBytes),
                    ]
                )
                let id = database.lastInsertRowID
                try database.run(
                    "INSERT OR REPLACE INTO artifact_sizes (scan_id, path, kind, bytes) VALUES (?, ?, ?, ?)",
                    artifacts.filter { $0.totals.bytes >= minimumStoredBytes }.map {
                        [.int(id), .text($0.path), .text($0.kind.rawValue), .int($0.totals.bytes)]
                    }
                )
                try database.run(
                    "INSERT OR REPLACE INTO workspace_sizes (scan_id, path, bytes, artifact_bytes) VALUES (?, ?, ?, ?)",
                    workspaces.filter { $0.totals.bytes >= minimumStoredBytes }.map {
                        [.int(id), .text($0.path), .int($0.totals.bytes), .int($0.artifactBytes)]
                    }
                )
                if let repositories = report.repositories {
                    try database.run(
                        "INSERT OR REPLACE INTO repository_sizes (scan_id, main_path, worktree_count, total_bytes, artifact_bytes, worktree_paths) VALUES (?, ?, ?, ?, ?, ?)",
                        repositories.map {
                            [.int(id), .text($0.mainPath), .int(Int64($0.linkedCount)), .int($0.totalBytes), .int($0.artifactBytes),
                             .text($0.worktrees.filter { !$0.isPrunable }.map(\.path).joined(separator: "\n"))]
                        }
                    )
                }
                return ScanRecord(
                    id: id, scannedAt: Date(timeIntervalSince1970: report.scannedAt.timeIntervalSince1970),
                    roots: report.roots, scannedBytes: report.stats.bytes, regenerableBytes: regenerableBytes,
                    artifactCount: artifacts.count, freeBytes: freeBytes, dockerBytes: dockerBytes, projectBytes: projectBytes
                )
            }
        } }
        maintain(checkpoint: true)
        return record
    }

    /// Stores one periodic free-space measurement; prunes old samples.
    public func record(sample: FreeSample) throws {
        try logFailure("free-space sample") { try locked {
            try database.run(
                "INSERT INTO free_samples (time, available_bytes, important_bytes, volume_used_bytes) VALUES (?, ?, ?, ?)",
                [
                    .double(sample.date.timeIntervalSince1970), .int(sample.availableBytes),
                    sample.importantBytes.map(SQLValue.int) ?? .null, sample.volumeUsedBytes.map(SQLValue.int) ?? .null,
                ]
            )
        } }
        maintain(checkpoint: false)
        compactIfDue()
    }

    /// Stores the size of every entry of a cache scan; returns the cache scan id.
    @discardableResult
    public func record(caches report: CacheReport) throws -> Int64 {
        let id = try logFailure("cache scan") { try locked {
            try database.transaction { () throws -> Int64 in
                try database.run("INSERT INTO cache_scans (time) VALUES (?)", [.double(report.scannedAt.timeIntervalSince1970)])
                let id = database.lastInsertRowID
                try database.run(
                    "INSERT OR REPLACE INTO cache_sizes (scan_id, entry_id, bytes, path) VALUES (?, ?, ?, ?)",
                    report.entries.map { [.int(id), .text($0.id), .int($0.bytes), $0.paths.count == 1 ? .text($0.paths[0]) : .null] }
                )
                if let appData = report.entry(id: Self.appDataEntryID) {
                    try insertObjects(
                        source: .appData, at: report.scannedAt, totalBytes: appData.bytes,
                        appData.items.map { TrackedObjectSize(id: $0.name, title: $0.name, path: $0.path, bytes: $0.bytes) }
                    )
                }
                return id
            }
        } }
        maintain(checkpoint: true)
        return id
    }

    // MARK: Queries

    private static let scanColumns = "id, time, roots, scanned_bytes, regenerable_bytes, artifact_count, free_bytes, docker_bytes, project_bytes"

    private static func scanRecord(_ row: SQLiteDatabase.Row) -> ScanRecord {
        let roots = (try? JSONDecoder().decode([String].self, from: Data(row.text(2).utf8))) ?? []
        return ScanRecord(
            id: row.int(0), scannedAt: Date(timeIntervalSince1970: row.double(1)), roots: roots,
            scannedBytes: row.int(3), regenerableBytes: row.int(4), artifactCount: Int(row.int(5)),
            freeBytes: row.optionalInt(6), dockerBytes: row.optionalInt(7), projectBytes: row.optionalInt(8)
        )
    }

    /// Scans recorded at or after `since`, oldest first.
    public func scans(since: Date = .distantPast) throws -> [ScanRecord] {
        try locked {
            try database.query(
                "SELECT \(Self.scanColumns) FROM scans WHERE time >= ? ORDER BY time, id",
                [.double(since.timeIntervalSince1970)], map: Self.scanRecord
            )
        }
    }

    public func latestScan() throws -> ScanRecord? {
        try locked {
            try database.query("SELECT \(Self.scanColumns) FROM scans ORDER BY time DESC, id DESC LIMIT 1", map: Self.scanRecord).first
        }
    }

    /// Baseline for comparing against `latest`: the last scan at or before `date`, otherwise
    /// the oldest scan after it. Only scans older than `latest` that cover its roots qualify.
    public func baselineScan(for date: Date, before latest: ScanRecord) throws -> ScanRecord? {
        let candidates = try locked {
            try database.query(
                "SELECT \(Self.scanColumns) FROM scans WHERE time < ? ORDER BY time, id",
                [.double(latest.scannedAt.timeIntervalSince1970)], map: Self.scanRecord
            )
        }.filter { candidate in latest.roots.contains { candidate.covers($0) } }
        return candidates.last { $0.scannedAt <= date } ?? candidates.first
    }

    public func artifactSizes(scanID: Int64) throws -> [String: (kind: ArtifactKind, bytes: Int64)] {
        let rows = try locked {
            try database.query("SELECT path, kind, bytes FROM artifact_sizes WHERE scan_id = ?", [.int(scanID)]) { row in
                (row.text(0), ArtifactKind(rawValue: row.text(1)), row.int(2))
            }
        }
        var sizes: [String: (kind: ArtifactKind, bytes: Int64)] = [:]
        for (path, kind, bytes) in rows {
            if let kind { sizes[path] = (kind, bytes) }
        }
        return sizes
    }

    /// Repository totals recorded with a scan, keyed by main checkout path.
    public func repositorySizes(scanID: Int64) throws -> [String: RepositorySize] {
        let rows = try locked {
            try database.query(
                "SELECT main_path, worktree_count, total_bytes, artifact_bytes, worktree_paths FROM repository_sizes WHERE scan_id = ?",
                [.int(scanID)]
            ) { row in
                RepositorySize(
                    mainPath: row.text(0), worktreeCount: Int(row.int(1)), totalBytes: row.int(2), artifactBytes: row.int(3),
                    worktreePaths: row.text(4).split(separator: "\n").map(String.init)
                )
            }
        }
        return Dictionary(rows.map { ($0.mainPath, $0) }, uniquingKeysWith: { $1 })
    }

    public func workspaceSizes(scanID: Int64) throws -> [String: Int64] {
        let rows = try locked {
            try database.query("SELECT path, bytes FROM workspace_sizes WHERE scan_id = ?", [.int(scanID)]) { ($0.text(0), $0.int(1)) }
        }
        return Dictionary(rows, uniquingKeysWith: { $1 })
    }

    /// Entries that grew by at least `minimumBytes` between the baseline scan for `since`
    /// and the latest scan, largest growth first.
    public func growth(since: Date, minimumBytes: Int64 = 1, includeWorkspaces: Bool = false) throws -> [GrowthEntry] {
        guard let latest = try latestScan(), let baseline = try baselineScan(for: since, before: latest) else { return [] }
        return try growth(from: baseline, to: latest, minimumBytes: minimumBytes, includeWorkspaces: includeWorkspaces)
    }

    public func growth(from baseline: ScanRecord, to latest: ScanRecord, minimumBytes: Int64 = 1, includeWorkspaces: Bool = false) throws -> [GrowthEntry] {
        let then = try artifactSizes(scanID: baseline.id)
        var entries: [GrowthEntry] = []
        for (path, now) in try artifactSizes(scanID: latest.id) {
            let previous = then[path]
            guard previous != nil || baseline.covers(path) else { continue }
            let entry = GrowthEntry(
                path: path, kind: now.kind, bytesThen: previous?.bytes ?? 0, bytesNow: now.bytes,
                isNew: previous == nil, since: baseline.scannedAt, until: latest.scannedAt
            )
            if entry.delta >= minimumBytes { entries.append(entry) }
        }
        if includeWorkspaces {
            let thenWorkspaces = try workspaceSizes(scanID: baseline.id)
            for (path, bytes) in try workspaceSizes(scanID: latest.id) {
                let previous = thenWorkspaces[path]
                guard previous != nil || baseline.covers(path) else { continue }
                let entry = GrowthEntry(
                    path: path, kind: nil, bytesThen: previous ?? 0, bytesNow: bytes,
                    isNew: previous == nil, since: baseline.scannedAt, until: latest.scannedAt
                )
                if entry.delta >= minimumBytes { entries.append(entry) }
            }
        }
        return entries.sorted { $0.delta != $1.delta ? $0.delta > $1.delta : $0.path < $1.path }
    }

    /// Free space recorded with each scan since `since`, oldest first.
    public func freeSpaceSeries(since: Date) throws -> [FreeSpacePoint] {
        try locked {
            try database.query(
                "SELECT time, free_bytes FROM scans WHERE time >= ? AND free_bytes IS NOT NULL ORDER BY time, id",
                [.double(since.timeIntervalSince1970)]
            ) { FreeSpacePoint(date: Date(timeIntervalSince1970: $0.double(0)), freeBytes: $0.int(1)) }
        }
    }

    /// Periodic free-space samples since `since`, oldest first.
    public func freeSamples(since: Date = .distantPast) throws -> [FreeSample] {
        try locked {
            try database.query(
                "SELECT time, available_bytes, important_bytes, volume_used_bytes FROM free_samples WHERE time >= ? ORDER BY time, rowid",
                [.double(since.timeIntervalSince1970)]
            ) {
                FreeSample(
                    date: Date(timeIntervalSince1970: $0.double(0)), availableBytes: $0.int(1),
                    importantBytes: $0.optionalInt(2), volumeUsedBytes: $0.optionalInt(3)
                )
            }
        }
    }

    /// Cache scans as (id, time), oldest first.
    public func cacheScans(since: Date = .distantPast) throws -> [(id: Int64, date: Date)] {
        try locked {
            try database.query("SELECT id, time FROM cache_scans WHERE time >= ? ORDER BY time, id", [.double(since.timeIntervalSince1970)]) {
                (id: $0.int(0), date: Date(timeIntervalSince1970: $0.double(1)))
            }
        }
    }

    public func cacheSizes(scanID: Int64) throws -> [String: Int64] {
        let rows = try locked {
            try database.query("SELECT entry_id, bytes FROM cache_sizes WHERE scan_id = ?", [.int(scanID)]) { ($0.text(0), $0.int(1)) }
        }
        return Dictionary(rows, uniquingKeysWith: { $1 })
    }

    /// Cache entries that grew by at least `minimumBytes` between the cache scan closest to `since`
    /// (last at or before it, otherwise the oldest after it) and the latest one, largest first.
    public func cacheGrowth(since: Date, minimumBytes: Int64 = 1) throws -> [GrowthSource] {
        let all = try cacheScans()
        guard let latest = all.last else { return [] }
        let earlier = all.dropLast()
        guard let baseline = earlier.last(where: { $0.date <= since }) ?? earlier.first else { return [] }
        let then = try cacheSizes(scanID: baseline.id)
        return try cacheSizes(scanID: latest.id)
            .map { GrowthSource(origin: .cache, name: $0.key, kind: nil, bytesThen: then[$0.key] ?? 0, bytesNow: $0.value, since: baseline.date, until: latest.date) }
            .filter { $0.delta >= minimumBytes }
            .sorted { $0.delta != $1.delta ? $0.delta > $1.delta : $0.name < $1.name }
    }

    /// Growth of the cache entries that measured exactly one directory, matched by that path between the
    /// cache scan closest to `since` (as in `cacheGrowth(since:)`) and the latest one; a path missing from
    /// either scan has no growth. Growth back to a size measured within `refillLookback` before the
    /// baseline is a refill after a clean, not new growth, and is left out. Keyed by path.
    public func cacheGrowthByPath(since: Date, minimumBytes: Int64 = 1, refillLookback: TimeInterval = 7 * 86_400) throws -> [String: GrowthSource] {
        let all = try cacheScans()
        guard let latest = all.last else { return [:] }
        let earlier = all.dropLast()
        guard let baseline = earlier.last(where: { $0.date <= since }) ?? earlier.first else { return [:] }
        func sizes(_ scanID: Int64) throws -> [String: (id: String, bytes: Int64)] {
            let rows = try locked {
                try database.query("SELECT path, entry_id, bytes FROM cache_sizes WHERE scan_id = ? AND path IS NOT NULL", [.int(scanID)]) {
                    ($0.text(0), (id: $0.text(1), bytes: $0.int(2)))
                }
            }
            return Dictionary(rows, uniquingKeysWith: { $1 })
        }
        let then = try sizes(baseline.id)
        var result: [String: GrowthSource] = [:]
        for (path, now) in try sizes(latest.id) {
            guard let before = then[path], now.bytes - before.bytes >= minimumBytes else { continue }
            let recentMax = try locked {
                try database.query(
                    "SELECT MAX(s.bytes) FROM cache_sizes s JOIN cache_scans c ON c.id = s.scan_id WHERE s.path = ? AND c.time >= ? AND c.time < ?",
                    [.text(path), .double(baseline.date.timeIntervalSince1970 - refillLookback), .double(baseline.date.timeIntervalSince1970)]
                ) { $0.optionalInt(0) }.first ?? nil
            }
            if let recentMax, recentMax >= now.bytes { continue }
            result[path] = GrowthSource(origin: .cache, name: now.id, kind: nil, bytesThen: before.bytes, bytesNow: now.bytes,
                                        since: baseline.date, until: latest.date)
        }
        return result
    }

    // MARK: Retention and maintenance

    /// Logs a failed write (a full disk ends up here as SQLITE_FULL; the transaction is rolled back) and rethrows.
    private func logFailure<T>(_ what: StaticString, _ body: () throws -> T) rethrows -> T {
        do {
            return try body()
        } catch {
            DiskCareLog.history.error("Recording \(what) failed: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// After a write that succeeded: prune, and optionally checkpoint. Failures here (a full disk) never
    /// turn a recorded scan into an error; they are retried after the next one.
    private func maintain(checkpoint: Bool) {
        do {
            try prune()
            if checkpoint { try self.checkpoint() }
        } catch {
            DiskCareLog.history.error("History maintenance failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Copies the WAL into the database and truncates it (a long-lived connection otherwise lets it grow past
    /// the database itself). Cheap: runs after every scan.
    public func checkpoint() throws {
        try locked {
            let busy = try database.query("PRAGMA wal_checkpoint(TRUNCATE)") { $0.int(0) }.first ?? 0
            if busy != 0 { DiskCareLog.history.info("WAL checkpoint incomplete: a reader is active") }
        }
    }

    /// Rewrites the file to give back pages pruning freed — but only rarely: at most once per
    /// `vacuumInterval`, only when at least a quarter of the file (and 1 MB) is free, and only on AC power
    /// outside Low Power Mode. Called from the periodic free-space sample, never from a scan the user started.
    /// Returns whether it vacuumed.
    @discardableResult
    public func compactIfDue(now: Date = Date(), powerAllows: Bool = PowerState.allowsMaintenance) -> Bool {
        guard powerAllows else { return false }
        do {
            return try locked {
                if let last = try database.query("SELECT value FROM watch_state WHERE key = ?", [.text(Self.lastVacuumKey)], map: { $0.text(0) }).first
                    .flatMap(Double.init), now.timeIntervalSince1970 - last < Self.vacuumInterval { return false }
                let freePages = try database.query("PRAGMA freelist_count") { $0.int(0) }.first ?? 0
                let pages = try database.query("PRAGMA page_count") { $0.int(0) }.first ?? 0
                guard freePages >= Self.vacuumMinimumFreePages, freePages * 4 >= pages else { return false }
                try database.execute("VACUUM")
                _ = try database.query("PRAGMA wal_checkpoint(TRUNCATE)") { $0.int(0) }
                try database.run("INSERT OR REPLACE INTO watch_state (key, value) VALUES (?, ?)",
                                 [.text(Self.lastVacuumKey), .text(String(now.timeIntervalSince1970))])
                DiskCareLog.history.info("History vacuumed: \(freePages) of \(pages) pages were free")
                return true
            }
        } catch {
            // A full disk ends here (VACUUM needs room for a copy): try again next time.
            DiskCareLog.history.error("History compaction failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// 1 MB at the default 4 KB page size: below that, a VACUUM is not worth rewriting the file.
    static let vacuumMinimumFreePages: Int64 = 256
    static let vacuumInterval: TimeInterval = 7 * 86_400
    static let lastVacuumKey = "maintenance.last-vacuum"

    /// Deletes history older than `keepDays`. Beyond `fullResolutionDays` keeps only the last scan
    /// (and cache scan) of each local day, and the last free-space sample of each hour.
    public func prune(now: Date = Date(), keepDays: Int = 90, fullResolutionDays: Int = 7) throws {
        let expiry = now.addingTimeInterval(-Double(keepDays) * 86_400).timeIntervalSince1970
        let downsample = now.addingTimeInterval(-Double(fullResolutionDays) * 86_400).timeIntervalSince1970
        try locked {
            try database.transaction {
                try database.run("DELETE FROM object_scans WHERE time < ?", [.double(expiry)])
                try database.run("""
                DELETE FROM object_scans WHERE time < ?1 AND id NOT IN (
                    SELECT id FROM (
                        SELECT id, ROW_NUMBER() OVER (
                            PARTITION BY source, date(time, 'unixepoch', 'localtime') ORDER BY time DESC, id DESC
                        ) AS rank FROM object_scans WHERE time < ?1
                    ) WHERE rank = 1
                )
                """, [.double(downsample)])
                try database.run("DELETE FROM growth_alerts WHERE time < ?", [.double(expiry)])
                for table in ["scans", "cache_scans"] {
                    try database.run("DELETE FROM \(table) WHERE time < ?", [.double(expiry)])
                    try database.run("""
                    DELETE FROM \(table) WHERE time < ?1 AND id NOT IN (
                        SELECT id FROM (
                            SELECT id, ROW_NUMBER() OVER (
                                PARTITION BY date(time, 'unixepoch', 'localtime') ORDER BY time DESC, id DESC
                            ) AS rank FROM \(table) WHERE time < ?1
                        ) WHERE rank = 1
                    )
                    """, [.double(downsample)])
                }
                try database.run("DELETE FROM free_samples WHERE time < ?", [.double(expiry)])
                try database.run("""
                DELETE FROM free_samples WHERE time < ?1 AND rowid NOT IN (
                    SELECT rowid FROM (
                        SELECT rowid, ROW_NUMBER() OVER (
                            PARTITION BY CAST(time / 3600 AS INTEGER) ORDER BY time DESC, rowid DESC
                        ) AS rank FROM free_samples WHERE time < ?1
                    ) WHERE rank = 1
                )
                """, [.double(downsample)])
            }
        }
    }

    // MARK: Watcher state

    public func stateValue(forKey key: String) throws -> String? {
        try locked {
            try database.query("SELECT value FROM watch_state WHERE key = ?", [.text(key)]) { $0.text(0) }.first
        }
    }

    public func setStateValue(_ value: String, forKey key: String) throws {
        try locked {
            try database.run("INSERT OR REPLACE INTO watch_state (key, value) VALUES (?, ?)", [.text(key), .text(value)])
        }
    }
}
