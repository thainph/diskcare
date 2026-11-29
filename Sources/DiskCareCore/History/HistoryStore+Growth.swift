import Foundation

/// Size of one tracked object at one point in history (a Docker image, a home folder, an app's data).
public struct TrackedObjectSize: Sendable, Codable, Equatable {
    /// Unique within its source: `image:<id>`, a home path, an app folder name…
    public let id: String
    public let title: String
    public let path: String?
    public let bytes: Int64

    public init(id: String, title: String, path: String?, bytes: Int64) {
        self.id = id
        self.title = title
        self.path = path
        self.bytes = bytes
    }
}

/// History recorded per object, each with its own measurement schedule.
public enum TrackedObjectSource: String, Sendable, Codable, CaseIterable {
    /// Every image, volume, the build cache and containers, at each Docker scan.
    case docker
    /// Top folders of each completed "Where is the rest?" exploration.
    case home
    /// Large apps in Application Support, at each cache scan.
    case appData = "app-data"
}

extension HistoryStore {
    static let appDataEntryID = "app-data"
    /// Title prefix marking a home folder's "files outside its listed subfolders" row.
    static let homeRestTitlePrefix = "Other files in "

    // MARK: Per-object recording

    /// Stores the size of each Docker image (unique layers), volume, the build cache and containers.
    /// Unavailable reports are ignored. `date` defaults to the report's scan time.
    public func record(docker report: DockerReport, at date: Date? = nil) throws {
        guard report.available else { return }
        try record(objects: report.trackedObjects, source: .docker, totalBytes: report.totalBytes, at: date ?? report.scannedAt)
    }

    /// Stores the folders a completed exploration listed and everything it read in the home folder.
    /// Cancelled explorations are ignored: their partial total would look like a shrink.
    public func record(explanation: DiskExplanation, at date: Date? = nil) throws {
        guard !explanation.cancelled else { return }
        let objects = explanation.unexplained.map { directory in
            let name = (directory.path as NSString).lastPathComponent
            return TrackedObjectSize(
                id: directory.path, title: directory.isRemainder ? Self.homeRestTitlePrefix + name : name,
                path: directory.path, bytes: directory.bytes
            )
        }
        try record(objects: objects, source: .home, totalBytes: explanation.exploredBytes, at: date ?? explanation.exploredAt)
    }

    /// Forgets every measurement of `source`. For when what it covers changed (the explorer reads other
    /// folders once the project scan covers all of home): comparing across would report moved folders as shrinking.
    public func forgetObjectScans(_ source: TrackedObjectSource) throws {
        try locked { try database.run("DELETE FROM object_scans WHERE source = ?", [.text(source.rawValue)]) }
    }

    /// Stores one measurement of `source`: its objects plus the source total (objects may not cover all of it).
    public func record(objects: [TrackedObjectSize], source: TrackedObjectSource, totalBytes: Int64, at date: Date) throws {
        try locked {
            try database.transaction { try insertObjects(source: source, at: date, totalBytes: totalBytes, objects) }
        }
        try prune()
    }

    /// Caller holds the lock and a transaction.
    func insertObjects(source: TrackedObjectSource, at date: Date, totalBytes: Int64, _ objects: [TrackedObjectSize]) throws {
        try database.run(
            "INSERT INTO object_scans (source, time, total_bytes) VALUES (?, ?, ?)",
            [.text(source.rawValue), .double(date.timeIntervalSince1970), .int(totalBytes)]
        )
        let id = database.lastInsertRowID
        try database.run(
            "INSERT OR REPLACE INTO object_sizes (scan_id, object_id, title, path, bytes) VALUES (?, ?, ?, ?, ?)",
            objects.map { [.int(id), .text($0.id), .text($0.title), $0.path.map(SQLValue.text) ?? .null, .int($0.bytes)] }
        )
    }

    /// Measurements of `source` as (id, time, total), oldest first.
    public func objectScans(_ source: TrackedObjectSource, since: Date = .distantPast) throws -> [(id: Int64, date: Date, totalBytes: Int64)] {
        try locked {
            try database.query(
                "SELECT id, time, total_bytes FROM object_scans WHERE source = ? AND time >= ? ORDER BY time, id",
                [.text(source.rawValue), .double(since.timeIntervalSince1970)]
            ) { (id: $0.int(0), date: Date(timeIntervalSince1970: $0.double(1)), totalBytes: $0.int(2)) }
        }
    }

    public func objectSizes(scanID: Int64) throws -> [TrackedObjectSize] {
        try locked {
            try database.query("SELECT object_id, title, path, bytes FROM object_sizes WHERE scan_id = ?", [.int(scanID)]) {
                TrackedObjectSize(id: $0.text(0), title: $0.text(1), path: $0.optionalText(2), bytes: $0.int(3))
            }
        }
    }

    // MARK: Acknowledgements

    /// "Ignore": hides item `id` until it grows past `bytes` by the sensitivity's list minimum.
    public func acknowledge(id: String, bytes: Int64, at date: Date = Date()) throws {
        try locked {
            try database.run(
                "INSERT OR REPLACE INTO growth_ack (id, bytes, at) VALUES (?, ?, ?)",
                [.text(id), .int(bytes), .double(date.timeIntervalSince1970)]
            )
        }
    }

    /// Item id → size when it was acknowledged; pass to `GrowthFeed.visible(at:acknowledged:)`.
    public func acknowledgements() throws -> [String: Int64] {
        let rows = try locked { try database.query("SELECT id, bytes FROM growth_ack") { ($0.text(0), $0.int(1)) } }
        return Dictionary(rows, uniquingKeysWith: { $1 })
    }

    public func clearAcknowledgements() throws {
        try locked { try database.run("DELETE FROM growth_ack") }
    }

    // MARK: Live alerts

    /// Keeps a watcher alert so the growth feed can mark the item as a spike after a restart.
    public func recordAlert(_ alert: GrowthWatcher.Alert) throws {
        let measurement = alert.measurement
        let (reason, bytes, window): (String, Int64, Double?) = switch alert.reason {
        case .crossedSize(let threshold): ("size", threshold, nil)
        case .fastGrowth(let bytes, let window): ("rate", bytes, window)
        case .worktreeAdded(let count): ("worktree", Int64(count), nil)
        }
        try locked {
            try database.run(
                """
                INSERT INTO growth_alerts (time, path, kind, bytes, previous_bytes, baseline_bytes, reason, reason_bytes, window_seconds)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .double(measurement.measuredAt.timeIntervalSince1970), .text(measurement.path), .text(measurement.kind.rawValue),
                    .int(measurement.bytes), .int(measurement.previousBytes), .int(measurement.baselineBytes),
                    .text(reason), .int(bytes), window.map(SQLValue.double) ?? .null,
                ]
            )
        }
    }

    /// Watcher alerts recorded at or after `since`, oldest first.
    public func recentAlerts(since: Date) throws -> [GrowthWatcher.Alert] {
        try locked {
            try database.query(
                """
                SELECT time, path, kind, bytes, previous_bytes, baseline_bytes, reason, reason_bytes, window_seconds
                FROM growth_alerts WHERE time >= ? ORDER BY time, rowid
                """,
                [.double(since.timeIntervalSince1970)]
            ) { row -> GrowthWatcher.Alert? in
                guard let kind = ArtifactKind(rawValue: row.text(2)) else { return nil }
                let measurement = GrowthWatcher.Measurement(
                    path: row.text(1), kind: kind, bytes: row.int(3), previousBytes: row.int(4), baselineBytes: row.int(5),
                    measuredAt: Date(timeIntervalSince1970: row.double(0))
                )
                let reason: GrowthWatcher.AlertReason = switch row.text(6) {
                case "rate": .fastGrowth(bytes: row.int(7), window: row.optionalDouble(8) ?? 3_600)
                case "worktree": .worktreeAdded(count: Int(row.int(7)))
                default: .crossedSize(threshold: row.int(7))
                }
                return GrowthWatcher.Alert(measurement: measurement, reason: reason)
            }
        }.compactMap { $0 }
    }
}

extension DockerReport {
    /// What `HistoryStore.record(docker:)` stores. Images count their unique layers only, so shared layers
    /// are left to the remainder (report total minus these) instead of being counted once per image.
    var trackedObjects: [TrackedObjectSize] {
        var objects: [TrackedObjectSize] = []
        if let images {
            objects += images.map { image in
                TrackedObjectSize(id: "image:\(image.id)", title: image.tags.first ?? image.shortID, path: nil, bytes: image.uniqueBytes)
            }
        } else if let total = summary(.images)?.totalBytes {
            objects.append(TrackedObjectSize(id: "images", title: "Docker images", path: nil, bytes: total))
        }
        if let volumes {
            objects += volumes.compactMap { volume in
                volume.bytes.map { TrackedObjectSize(id: "volume:\(volume.name)", title: volume.name, path: nil, bytes: $0) }
            }
        }
        if let total = summary(.buildCache)?.totalBytes {
            objects.append(TrackedObjectSize(id: "build-cache", title: "Docker build cache", path: nil, bytes: total))
        }
        if let total = summary(.containers)?.totalBytes {
            objects.append(TrackedObjectSize(id: "containers", title: "Docker containers", path: nil, bytes: total))
        }
        return objects
    }
}
