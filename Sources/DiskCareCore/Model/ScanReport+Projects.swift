import Foundation

extension ScanReport {
    /// Bytes in projects: every outermost git repository or worktree, plus build folders found outside
    /// any of them. Since the scan covers all of home, the rest of `stats.bytes` is ordinary files
    /// (downloads, documents, tool installs), shown as "Other in home".
    public var projectBytes: Int64 {
        // Checkouts measured by worktree discovery's extra scans are not in `stats.bytes`.
        let workspaces = scannedWorkspaces
        let paths = Set(workspaces.map(\.path))
        var bytes: Int64 = 0
        for workspace in workspaces {
            var parent = (workspace.path as NSString).deletingLastPathComponent
            var nested = false
            while parent.count > 1, !nested {
                nested = paths.contains(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
            if !nested { bytes += workspace.totals.bytes }
        }
        bytes += scannedArtifacts.filter { $0.workspacePath == nil }.reduce(0) { $0 + $1.totals.bytes }
        // Hard links shared between projects are counted once in the scan total.
        return min(bytes, stats.bytes)
    }
}
