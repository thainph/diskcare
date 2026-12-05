import Darwin
import Foundation

/// One line of the deletion audit log.
///
/// Each deletion produces two records: an `"intent"` record written before the filesystem operation
/// (so a crash mid-delete still leaves a trace), and a `"result"` record written after. When
/// computing total bytes deleted, sum only records where `phase == "result"` and `result == "ok"`;
/// including the `"intent"` records would double the total.
public struct DeletionRecord: Sendable, Codable, Equatable {
    public let time: Date
    public let path: String
    public let bytes: Int64
    /// `delete`, `trash`, or the native command that was run.
    public let mode: String
    /// What asked for it: `artifact`, `worktree`, `cache-item`, `cache-entry`.
    public let source: String
    /// `ok`, or the error.
    public let result: String
    /// `"intent"` for the pre-deletion record (crash safety), `"result"` for the final outcome.
    /// Nil only in records written before this field was added.
    public let phase: String?

    public init(time: Date = Date(), path: String, bytes: Int64, mode: String, source: String, result: String, phase: String? = nil) {
        self.time = time
        self.path = path
        self.bytes = bytes
        self.mode = mode
        self.source = source
        self.result = result
        self.phase = phase
    }
}

/// Append-only JSONL audit log of everything DiskCare deleted or tried to delete.
public struct DeletionLog: Sendable {
    public let path: String
    /// Past this size the log is rotated to `<name>.1.jsonl` (replacing the previous one).
    public let rotationBytes: Int64

    public init(path: String, rotationBytes: Int64 = 4 << 20) {
        self.path = path
        self.rotationBytes = rotationBytes
    }

    public static var defaultPath: String {
        (HistoryStore.defaultPath as NSString).deletingLastPathComponent + "/deletions.jsonl"
    }

    public static var standard: DeletionLog { DeletionLog(path: defaultPath) }

    /// The previous log, kept after a rotation.
    public var rotatedPath: String {
        ((path as NSString).deletingPathExtension) + ".1." + ((path as NSString).pathExtension.isEmpty ? "jsonl" : (path as NSString).pathExtension)
    }

    /// Sidecar file whose `flock` serializes appends across threads and processes (the app and the CLI):
    /// the size check, the rotation and the write happen under it, so two writers never both rotate.
    public var lockPath: String { path + ".lock" }

    /// Best effort: a failing log (full disk) never blocks a cleanup for long. A line torn by a crash or a full
    /// disk is closed with a newline first, so it cannot swallow the next record.
    public func append(_ record: DeletionRecord) {
        Self.logOutcome(record)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        guard var line = try? encoder.encode(record) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // Each call opens its own descriptor, so the flock also excludes other threads of this process.
        let lock = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else {
            DiskCareLog.storage.error("Deletion log lock unavailable: \(String(cString: strerror(errno)), privacy: .public)")
            return
        }
        defer { close(lock) }  // closing releases the lock
        while flock(lock, LOCK_EX) != 0 {
            guard errno == EINTR else { return }
        }
        // Opened under the lock: another process may just have rotated the file.
        var descriptor = open(path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        var info = stat()
        if fstat(descriptor, &info) == 0, info.st_size >= rotationBytes {
            close(descriptor)
            rename(path, rotatedPath)
            descriptor = open(path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return }
            info.st_size = 0
        }
        var last: UInt8 = 0x0A
        if info.st_size > 0, pread(descriptor, &last, 1, info.st_size - 1) == 1, last != 0x0A {
            line.insert(0x0A, at: line.startIndex)
        }
        do {
            try DurableFile.writeAll(line, to: descriptor)
        } catch {
            DiskCareLog.storage.error("Deletion log write failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Records of the rotated log, then the current one, oldest first. Torn or unreadable lines are skipped.
    public func records() -> [DeletionRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return [rotatedPath, path].flatMap { file -> [DeletionRecord] in
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? decoder.decode(DeletionRecord.self, from: Data($0.utf8)) }
        }
    }

    /// Deletions whose start was logged but whose outcome never was: DiskCare was killed or crashed mid-delete.
    /// A directory renamed aside before that is found again by the next scan (`ArtifactKind.cleanupLeftover`).
    public func unfinished() -> [DeletionRecord] {
        var open: [String: DeletionRecord] = [:]
        for record in records() {
            if record.result == "started" { open[record.path] = record } else { open[record.path] = nil }
        }
        return open.values.sorted { $0.time < $1.time }
    }

    private static func logOutcome(_ record: DeletionRecord) {
        switch record.result {
        case "started":
            break
        case "ok":
            DiskCareLog.cleanup.info("Removed \(record.path, privacy: .private) (\(record.bytes) bytes, \(record.mode, privacy: .public), \(record.source, privacy: .public))")
        default:
            DiskCareLog.cleanup.error("Failed to remove \(record.path, privacy: .private) (\(record.mode, privacy: .public)): \(record.result, privacy: .private)")
        }
    }
}
