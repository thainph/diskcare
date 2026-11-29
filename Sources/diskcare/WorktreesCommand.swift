import ArgumentParser
import DiskCareCore
import Foundation

struct Worktrees: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List repositories with their git worktrees, sizes and which worktrees look stale (read-only).",
        discussion: """
        Worktrees are read from each repository's own list, so worktrees outside the scanned folders are
        measured too. Stale: directory missing (prunable), idle for --idle-days, or merged / squash-merged /
        upstream gone and idle \(WorktreeInfo.mergedGraceDays)+ days. Local git only, nothing is fetched.

        Examples:
          diskcare worktrees ~/Workspace
          diskcare clean ~/Workspace --stale-worktree-artifacts          # preview removing their build folders
        """
    )

    @OptionGroup var scan: ScanArguments

    @Option(name: .long, help: "Days without commits or checkouts before a worktree counts as idle.")
    var idleDays: Int = 30

    @Flag(name: .long, help: "Print the groups and stale reasons as JSON.")
    var json = false

    func run() throws {
        let options = scan.options
        let report = scan.discoverWorktrees(DiskAnalyzer.analyze(options))
        let groups = report.repositories ?? []
        let now = Date()
        if json {
            try printJSON(groups.map { WorktreeGroupJSON($0, idleDays: idleDays, now: now) })
            return
        }
        guard !groups.isEmpty else {
            print("No repository with linked worktrees found.")
            return
        }
        let worktrees = groups.reduce(0) { $0 + $1.linkedCount }
        let total = groups.reduce(Int64(0)) { $0 + $1.totalBytes }
        let build = groups.reduce(Int64(0)) { $0 + $1.artifactBytes }
        let stale = groups.flatMap { $0.staleWorktrees(idleDays: idleDays, now: now) }
        let staleBuild = stale.reduce(Int64(0)) { $0 + $1.artifactBytes }
        print("\(groups.count) repositories, \(worktrees) linked worktrees: \(ByteFormat.string(total)) (build folders \(ByteFormat.string(build)))")
        print("Stale: \(stale.count) worktrees, build folders \(ByteFormat.string(staleBuild)) (diskcare clean --stale-worktree-artifacts)")
        if let external = report.externalPaths, !external.isEmpty {
            print("Measured outside the scanned folders: \(external.count) checkouts")
        }
        for group in groups {
            let staleHere = group.staleWorktrees(idleDays: idleDays, now: now)
            print("\n\(group.name)  \(group.mainPath.abbreviatingHome)  \(group.linkedCount) worktrees  \(ByteFormat.string(group.totalBytes))"
                + "  build \(ByteFormat.string(group.artifactBytes))"
                + (staleHere.isEmpty ? "" : "  stale \(staleHere.count) (build \(ByteFormat.string(group.staleArtifactBytes(idleDays: idleDays, now: now))))"))
            table(
                headers: ["SIZE", "BUILD", "IDLE", "BRANCH", "STATE", "PATH"],
                rows: group.worktrees.map { worktree in
                    let staleness = worktree.staleness(idleDays: idleDays, now: now)
                    var state = staleness.reasons.map(\.text)
                    if worktree.isMain { state.insert("main", at: 0) }
                    if worktree.isDirty { state.append("dirty") }
                    if worktree.isLocked { state.append("locked") }
                    if let reason = worktree.unavailableReason { state.append(reason) }
                    if worktree.isBlockedByIgnoredFiles, let files = worktree.ignoredUserFiles {
                        state.append("keeps ignored " + files.prefix(2).joined(separator: " ") + (files.count > 2 ? "…" : ""))
                    }
                    if staleness.isStale, worktree.isRemovable { state.append("removable") }
                    if staleness.isStale { state.insert("STALE", at: 0) }
                    return [
                        worktree.isPrunable ? "-" : ByteFormat.string(worktree.totalBytes),
                        worktree.isPrunable ? "-" : ByteFormat.string(worktree.artifactBytes),
                        worktree.idleDays(now: now).map { "\($0)d" } ?? "-",
                        worktree.branch ?? (worktree.isDetached ? "(detached)" : "-"),
                        state.joined(separator: ", "),
                        worktree.path.abbreviatingHome + (worktree.isOutsideScanRoots ? " *" : ""),
                    ]
                },
                rightAligned: [0, 1, 2]
            )
        }
        if report.externalPaths?.isEmpty == false { print("\n* outside the scanned folders") }
    }
}

/// `diskcare worktrees --json`: a group with each worktree's stale verdict at the chosen idle days.
private struct WorktreeGroupJSON: Encodable {
    struct Worktree: Encodable {
        let info: WorktreeInfo
        let idleDays: Int?
        let isStale: Bool
        let staleReasons: [String]

        func encode(to encoder: Encoder) throws {
            try info.encode(to: encoder)
            var container = encoder.container(keyedBy: Keys.self)
            try container.encode(idleDays, forKey: .idleDays)
            try container.encode(isStale, forKey: .isStale)
            try container.encode(staleReasons, forKey: .staleReasons)
        }

        enum Keys: String, CodingKey { case idleDays, isStale, staleReasons }
    }

    let mainPath: String
    let name: String
    let linkedCount: Int
    let totalBytes: Int64
    let artifactBytes: Int64
    let staleCount: Int
    let staleArtifactBytes: Int64
    let worktrees: [Worktree]

    init(_ group: RepositoryGroup, idleDays: Int, now: Date) {
        mainPath = group.mainPath
        name = group.name
        linkedCount = group.linkedCount
        totalBytes = group.totalBytes
        artifactBytes = group.artifactBytes
        staleCount = group.staleWorktrees(idleDays: idleDays, now: now).count
        staleArtifactBytes = group.staleArtifactBytes(idleDays: idleDays, now: now)
        worktrees = group.worktrees.map { info in
            let staleness = info.staleness(idleDays: idleDays, now: now)
            return Worktree(info: info, idleDays: info.idleDays(now: now), isStale: staleness.isStale, staleReasons: staleness.reasons.map(\.text))
        }
    }
}
