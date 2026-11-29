import os

/// Unified logging (`log stream --predicate 'subsystem == "dev.diskcare"'`). Summaries only, never one
/// line per file; paths are user data, so they are always interpolated with `privacy: .private`.
public enum DiskCareLog {
    public static let subsystem = "dev.diskcare"

    /// Scan start/finish, durations, unreadable directories.
    public static let scan = Logger(subsystem: subsystem, category: "scan")
    /// Deletions and their outcomes.
    public static let cleanup = Logger(subsystem: subsystem, category: "cleanup")
    /// History database: recovery, maintenance, failed writes.
    public static let history = Logger(subsystem: subsystem, category: "history")
    /// Small state files (`last-scan.json`, caches, the deletion log).
    public static let storage = Logger(subsystem: subsystem, category: "storage")
    /// Helper processes (git, tool commands) that time out or fail to start; Docker daemon errors.
    public static let process = Logger(subsystem: subsystem, category: "process")
    /// Notifications sent to the user.
    public static let alerts = Logger(subsystem: subsystem, category: "alerts")
}
