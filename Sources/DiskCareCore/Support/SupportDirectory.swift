import Foundation

/// Where DiskCare keeps its own files (history, last scan, deletion log, squash cache).
public enum SupportDirectory {
    /// Opt-in override, e.g. for `scripts/measure-resources.sh`, so a second instance never touches
    /// the real data of the one the user is running. A run with it set is read-only: see
    /// `destructiveActionsRefusal`.
    public static let environmentKey = "DISKCARE_SUPPORT_DIR"

    public static var path: String {
        if let override = override() { return override }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("DiskCare").path
    }

    public static func override(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let value = environment[environmentKey], !value.isEmpty else { return nil }
        return (value as NSString).expandingTildeInPath
    }

    public static var isOverridden: Bool { override() != nil }

    /// Why nothing may be deleted, moved or rewritten (nil = allowed). With the override the deletion
    /// audit log would land outside its real location, so such runs never clean anything.
    public static func destructiveActionsRefusal(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard override(environment: environment) != nil else { return nil }
        return "\(environmentKey) is set (measurement run): cleanup and fixes are disabled"
    }
}
