import Foundation

/// Where DiskCare keeps its own files (history, last scan, deletion log, squash cache).
public enum SupportDirectory {
    /// Opt-in override, e.g. for `scripts/measure-resources.sh`, so a second instance never touches
    /// the real data of the one the user is running.
    public static let environmentKey = "DISKCARE_SUPPORT_DIR"

    public static var path: String {
        if let override = ProcessInfo.processInfo.environment[environmentKey], !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("DiskCare").path
    }

    public static var isOverridden: Bool {
        !(ProcessInfo.processInfo.environment[environmentKey] ?? "").isEmpty
    }
}
