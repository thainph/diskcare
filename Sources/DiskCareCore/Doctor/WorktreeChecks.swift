import CryptoKit
import Foundation

/// Repositories with many worktrees keep one copy of node_modules / target per worktree. Report-only:
/// the fixes (pnpm, sccache, a shared target dir) change how the team builds.
public struct WorktreeDuplicationCheck: DoctorCheck {
    public let id = "worktree-build-duplication"
    public let title = "Worktrees duplicating build folders"

    public init() {}

    /// Flagged from this many linked worktrees.
    public static let minimumWorktrees = 4
    /// Warning (rather than info) from this much duplicated space.
    static let warningBytes: Int64 = 5_000_000_000

    /// Copies of one build folder across a repository's checkouts.
    public struct Duplicate: Sendable, Equatable {
        public let kind: ArtifactKind
        /// Path inside each checkout (`node_modules`, `apps/web/node_modules`, `target`).
        public let relativePath: String
        /// Lockfile next to the copies, when they share one with identical content (`package-lock.json`).
        public let lockfile: String?
        public let copies: Int
        public let totalBytes: Int64
        /// Everything but the largest copy: what one shared copy would save.
        public let duplicateBytes: Int64
    }

    public struct Finding: Sendable, Equatable {
        public let group: RepositoryGroup
        public let duplicates: [Duplicate]

        public var duplicateBytes: Int64 { duplicates.reduce(0) { $0 + $1.duplicateBytes } }
    }

    static let lockfiles = ["pnpm-lock.yaml", "package-lock.json", "yarn.lock", "bun.lockb", "bun.lock"]

    /// Build folders found at the same place in several checkouts. node_modules count as duplicates only
    /// when their lockfiles are identical (same dependencies installed twice) and not pnpm's; Cargo targets
    /// always do.
    public static func findings(in report: ScanReport, read: (String) -> Data? = { FileManager.default.contents(atPath: $0) }) -> [Finding] {
        (report.repositories ?? []).filter { $0.linkedCount >= minimumWorktrees }.compactMap { group in
            var copies: [String: [(bytes: Int64, lockfile: String?)]] = [:]
            var kinds: [String: ArtifactKind] = [:]
            for artifact in report.artifacts where [.nodeModules, .cargoTarget].contains(artifact.kind) {
                guard let checkout = group.worktree(containing: artifact.path) else { continue }
                let relative = String(artifact.path.dropFirst(checkout.path.count + 1))
                var key = relative, lockfile: String?
                if artifact.kind == .nodeModules {
                    let project = (artifact.path as NSString).deletingLastPathComponent
                    // Hoisted workspaces keep the lockfile at the checkout root.
                    let found = [project, checkout.path].lazy.flatMap { dir in lockfiles.lazy.map { (dir, $0) } }
                        .first { dir, name in read(dir + "/" + name) != nil }
                    // pnpm already links (or APFS-clones) every copy from its store: not real duplicates.
                    guard let (dir, name) = found, name != "pnpm-lock.yaml", let content = read(dir + "/" + name) else { continue }
                    lockfile = name
                    key += "\u{0}" + SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
                }
                copies[key, default: []].append((artifact.totals.bytes, lockfile))
                kinds[key] = artifact.kind
            }
            let duplicates = copies.compactMap { key, list -> Duplicate? in
                guard list.count >= 2, let kind = kinds[key] else { return nil }
                let total = list.reduce(0) { $0 + $1.bytes }
                return Duplicate(
                    kind: kind, relativePath: String(key.split(separator: "\u{0}").first ?? Substring(key)), lockfile: list.first?.lockfile,
                    copies: list.count, totalBytes: total, duplicateBytes: total - (list.map(\.bytes).max() ?? 0)
                )
            }
            .filter { $0.duplicateBytes > 0 }
            .sorted { $0.duplicateBytes > $1.duplicateBytes }
            return duplicates.isEmpty ? nil : Finding(group: group, duplicates: duplicates)
        }
        .sorted { $0.duplicateBytes > $1.duplicateBytes }
    }

    public func evaluate(_ context: DoctorContext) -> CheckResult {
        guard let report = context.report, report.repositories != nil else {
            return CheckResult(id: id, title: title, status: .info, finding: "Scan your projects to compare their worktrees.")
        }
        let crowded = (report.repositories ?? []).filter { $0.linkedCount >= Self.minimumWorktrees }
        let findings = Self.findings(in: report, read: { context.fileExists($0) ? FileManager.default.contents(atPath: $0) : nil })
        guard !findings.isEmpty else {
            let finding = crowded.isEmpty
                ? "No repository has \(Self.minimumWorktrees) or more worktrees."
                : "\(crowded.count) repositories have \(Self.minimumWorktrees)+ worktrees, without duplicated build folders."
            return CheckResult(id: id, title: title, status: .ok, finding: finding)
        }
        let total = findings.reduce(Int64(0)) { $0 + $1.duplicateBytes }
        var details: [String] = []
        var npm = false, cargo = false
        for finding in findings.prefix(8) {
            details.append("\(finding.group.name) (\(finding.group.linkedCount) worktrees): \(ByteFormat.string(finding.duplicateBytes)) duplicated")
            for duplicate in finding.duplicates.prefix(3) {
                let what = duplicate.lockfile.map { "\(duplicate.relativePath) ×\(duplicate.copies), same \($0)" }
                    ?? "\(duplicate.relativePath) ×\(duplicate.copies)"
                details.append("  \(ByteFormat.string(duplicate.duplicateBytes).padding(toLength: 8, withPad: " ", startingAt: 0)) \(what)")
                if duplicate.kind == .nodeModules { npm = true }
                if duplicate.kind == .cargoTarget { cargo = true }
            }
        }
        if findings.count > 8 { details.append("… and \(findings.count - 8) more repositories") }

        var fixes: [String] = []
        var actions: [CheckAction] = []
        if npm {
            fixes.append("Node: pnpm hard-links every worktree's node_modules from one store (`pnpm import`, then `pnpm install`).")
            actions.append(.open(id: "pnpm-import-guide", title: "How to switch (pnpm import)", target: "https://pnpm.io/cli/import"))
        }
        if cargo {
            fixes.append("Rust: sccache shares compiled crates between worktrees; or point the repository's worktrees at one `CARGO_TARGET_DIR` (one build at a time).")
            actions.append(.open(id: "sccache-website", title: "sccache website", target: "https://github.com/mozilla/sccache"))
        }
        fixes.append("Remove build folders of finished worktrees in Details › Worktrees (`diskcare clean --stale-worktree-artifacts`).")
        return CheckResult(
            id: id, title: title, status: total >= Self.warningBytes ? .warning : .info,
            finding: "\(findings.count) repositories with \(Self.minimumWorktrees)+ worktrees install the same dependencies again in each: \(ByteFormat.string(total)) duplicated.",
            details: details, estimatedSavingsBytes: total, fix: fixes.joined(separator: " "), actions: actions
        )
    }
}
