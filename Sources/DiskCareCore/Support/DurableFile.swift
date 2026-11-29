import Darwin
import Foundation
import Synchronization

/// Small state files (`last-scan.json`, `squash-merge-cache.json`) that must survive a crash, a kill or a
/// full disk — the moment DiskCare matters most. Writes go to a temporary file next to the target, are
/// flushed, then renamed over it: readers see the old file or the new one, never half of one, and a write
/// that fails (ENOSPC) leaves the old file and no temporary behind. A file that cannot be decoded
/// (truncated, garbage, an incompatible version) is moved aside to `<name>.corrupt` and treated as absent.
public enum DurableFile {
    public static let corruptSuffix = ".corrupt"
    /// Temporaries older than this are leftovers of a crashed write; younger ones may belong to a write in flight.
    static let staleTemporaryAge: TimeInterval = 600

    public static func write(_ data: Data, to path: String) throws {
        guard !protectedPaths.withLock({ $0.contains(path) }) else { throw POSIXError(.EPERM) }
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        removeStaleTemporaries(of: path)
        let temporary = temporaryPrefix(of: path) + UUID().uuidString
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw currentError() }
        var isOpen = true
        defer { if isOpen { close(descriptor) } }
        do {
            try writeAll(data, to: descriptor)
            guard fsync(descriptor) == 0 else { throw currentError() }
            isOpen = false
            guard close(descriptor) == 0 else { throw currentError() }
            guard rename(temporary, path) == 0 else { throw currentError() }
        } catch {
            unlink(temporary)
            DiskCareLog.storage.error("Write failed for \(path, privacy: .private): \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    public static func writeJSON<T: Encodable>(_ value: T, to path: String, encoder: JSONEncoder = JSONEncoder()) throws {
        try write(encoder.encode(value), to: path)
    }

    /// The decoded file, or nil when it is missing. A file `decode` rejects is moved aside (`.corrupt`, replacing
    /// an older copy) so the next write starts clean and the bad copy stays available for diagnosis.
    public static func load<T>(_ path: String, decode: (Data) throws -> T) -> T? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        let identity = fstat(descriptor, &info) == 0 ? (info.st_dev, info.st_ino) : nil
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let data: Data
        do {
            data = try handle.readToEnd() ?? Data()
        } catch {
            DiskCareLog.storage.error("Read failed for \(path, privacy: .private): \(String(describing: error), privacy: .public)")
            return nil
        }
        do {
            return try decode(data)
        } catch {
            // Only the file that was read: a writer may have renamed a good one into place meanwhile.
            var now = stat()
            if let identity, lstat(path, &now) == 0, now.st_dev == identity.0, now.st_ino == identity.1 {
                quarantine(path)
            }
            DiskCareLog.storage.error("Unreadable \(path, privacy: .private) (\(data.count) bytes) set aside: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    public static func loadJSON<T: Decodable>(_ type: T.Type, from path: String, decoder: JSONDecoder = JSONDecoder()) -> T? {
        load(path) { try decoder.decode(type, from: $0) }
    }

    /// Renames `path` to `path.corrupt` (atomically replacing an older copy). Never deletes it: when it cannot be
    /// moved, it stays in place and writes to it are refused for the rest of this run, so it is not overwritten.
    static func quarantine(_ path: String) {
        guard rename(path, path + corruptSuffix) != 0 else { return }
        DiskCareLog.storage.fault("Cannot set aside unreadable \(path, privacy: .private) (\(String(cString: strerror(errno)), privacy: .public)); left in place")
        protectedPaths.withLock { _ = $0.insert(path) }
    }

    /// Unreadable files that could not be moved aside: kept untouched until the next launch.
    private static let protectedPaths = Mutex<Set<String>>([])

    static func temporaryPrefix(of path: String) -> String {
        let directory = (path as NSString).deletingLastPathComponent
        return directory + "/." + (path as NSString).lastPathComponent + ".tmp-"
    }

    /// Temporaries left by a write that was killed or crashed.
    static func removeStaleTemporaries(of path: String, now: Date = Date()) {
        let prefix = temporaryPrefix(of: path)
        let directory = (path as NSString).deletingLastPathComponent
        let namePrefix = (prefix as NSString).lastPathComponent
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        for name in names where name.hasPrefix(namePrefix) {
            let candidate = directory + "/" + name
            var info = stat()
            guard lstat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            if now.timeIntervalSince(modified) > staleTemporaryAge { unlink(candidate) }
        }
    }

    /// `write(2)` until everything is written: short writes and EINTR are retried, ENOSPC is thrown.
    static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(descriptor, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw currentError()
                }
                pointer += written
                remaining -= written
            }
        }
    }

    private static func currentError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
