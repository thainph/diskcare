import Foundation

/// One entry of `git worktree list --porcelain`.
public struct WorktreeListEntry: Sendable, Codable, Equatable {
    public let path: String
    public let head: String?
    /// Short branch name (`feature/x`), nil when detached or bare.
    public let branch: String?
    public let isBare: Bool
    public let isDetached: Bool
    /// Lock reason ("" when locked without one), nil when not locked.
    public let locked: String?
    /// Why git considers the entry prunable (its directory is gone), nil otherwise.
    public let prunable: String?

    public init(path: String, head: String? = nil, branch: String? = nil, isBare: Bool = false, isDetached: Bool = false,
                locked: String? = nil, prunable: String? = nil) {
        self.path = path
        self.head = head
        self.branch = branch
        self.isBare = isBare
        self.isDetached = isDetached
        self.locked = locked
        self.prunable = prunable
    }
}

/// Branch facts that decide whether a linked worktree is still needed. Local refs only, no fetch.
public struct WorktreeBranchState: Sendable, Codable, Equatable {
    /// Base ref that already contains HEAD (fast-forward or merge commit).
    public var mergedInto: String?
    /// Base ref containing the same changes under other commits (squash or rebase merge), by patch id.
    public var squashMergedInto: String?
    /// The configured upstream branch was deleted on the remote (`[gone]` after a fetch with prune).
    public var upstreamGone: String?
    /// Commits on HEAD not on the first base ref; nil when unknown.
    public var commitsAhead: Int?

    public init(mergedInto: String? = nil, squashMergedInto: String? = nil, upstreamGone: String? = nil, commitsAhead: Int? = nil) {
        self.mergedInto = mergedInto
        self.squashMergedInto = squashMergedInto
        self.upstreamGone = upstreamGone
        self.commitsAhead = commitsAhead
    }
}

/// Reads worktree lists and branch state through the `git` CLI (read-only, no network).
public enum WorktreeGit {
    /// Base branches a feature branch is merged into, local and `origin`, in preference order.
    static let baseRefs = [
        "refs/remotes/origin/main", "refs/remotes/origin/master", "refs/remotes/origin/develop",
        "refs/heads/main", "refs/heads/master", "refs/heads/develop",
    ]
    static let baseBranchNames: Set<String> = ["main", "master", "develop"]
    /// Base commits searched for a squash merge, newest first.
    static let squashSearchDepth = 400

    /// `git worktree list --porcelain` of the repository at `path` (main checkout or any worktree).
    public static func list(_ path: String) -> [WorktreeListEntry]? {
        GitInspector.run(path, ["worktree", "list", "--porcelain"]).map(parse)
    }

    static func parse(_ porcelain: String) -> [WorktreeListEntry] {
        var entries: [WorktreeListEntry] = []
        for block in porcelain.components(separatedBy: "\n\n") {
            var path: String?, head: String?, branch: String?, locked: String?, prunable: String?
            var bare = false, detached = false
            for line in block.split(separator: "\n") {
                let (key, value) = split(line)
                switch key {
                case "worktree": path = value
                case "HEAD": head = value
                case "branch": branch = value.hasPrefix("refs/heads/") ? String(value.dropFirst("refs/heads/".count)) : value
                case "bare": bare = true
                case "detached": detached = true
                case "locked": locked = value
                case "prunable": prunable = value
                default: break
                }
            }
            guard let path else { continue }
            entries.append(WorktreeListEntry(path: path, head: head, branch: branch, isBare: bare, isDetached: detached,
                                             locked: locked, prunable: prunable))
        }
        return entries
    }

    private static func split(_ line: Substring) -> (String, String) {
        guard let space = line.firstIndex(of: " ") else { return (String(line), "") }
        return (String(line[..<space]), String(line[line.index(after: space)...]))
    }

    /// Merged (ancestor), squash/rebase merged (same patch already on a base branch) and upstream-gone
    /// state of the worktree's HEAD. Base branches themselves report nothing.
    public static func branchState(_ path: String, branch: String?) -> WorktreeBranchState {
        var state = WorktreeBranchState()
        if let branch, baseBranchNames.contains(branch) { return state }
        let bases = existingBaseRefs(path).filter { short($0) != branch }
        state.mergedInto = bases.first { GitInspector.run(path, ["merge-base", "--is-ancestor", "HEAD", $0]) != nil }.map(short)
        if let first = bases.first {
            state.commitsAhead = GitInspector.run(path, ["rev-list", "--count", "\(first)..HEAD"]).flatMap { Int($0) }
        }
        if state.mergedInto == nil {
            state.squashMergedInto = bases.first { isSquashMerged(path, into: $0) }.map(short)
        }
        if let branch {
            let track = GitInspector.run(path, ["for-each-ref", "--format=%(upstream:short)\t%(upstream:track)", "refs/heads/" + branch])
            if let track, track.hasSuffix("[gone]") {
                state.upstreamGone = track.split(separator: "\t").first.map(String.init) ?? "upstream"
            }
        }
        return state
    }

    /// Base refs that exist in the repository, in preference order, one per commit (`origin/main` and
    /// an up-to-date `main` are checked once).
    static func existingBaseRefs(_ path: String) -> [String] {
        var commits: [String: String] = [:]
        for line in (GitInspector.run(path, ["for-each-ref", "--format=%(refname) %(objectname)"] + baseRefs) ?? "").split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2 { commits[String(parts[0])] = String(parts[1]) }
        }
        var seen = Set<String>()
        return baseRefs.filter { ref in commits[ref].map { seen.insert($0).inserted } ?? false }
    }

    /// Whether `base` already holds HEAD's changes as other commits: every commit replayed one by one
    /// (`git cherry` lists only `-`), or the whole branch squashed into one commit with the same patch id.
    static func isSquashMerged(_ path: String, into base: String) -> Bool {
        guard let mergeBase = GitInspector.run(path, ["merge-base", base, "HEAD"]), !mergeBase.isEmpty else { return false }
        if let cherry = GitInspector.run(path, ["cherry", base, "HEAD"]) {
            let lines = cherry.split(separator: "\n")
            if lines.isEmpty { return false }
            if lines.allSatisfy({ $0.hasPrefix("-") }) { return true }
        }
        guard let diff = GitInspector.run(path, ["diff", "--no-color", "--no-ext-diff", mergeBase, "HEAD"]), !diff.isEmpty,
              let branchID = patchIDs(path, Data((diff + "\n").utf8)).first else { return false }
        guard let log = GitInspector.run(path, [
            "log", "-p", "--no-color", "--no-ext-diff", "--no-merges", "--format=commit %H",
            "--max-count=\(squashSearchDepth)", "\(mergeBase)..\(base)",
        ]), !log.isEmpty else { return false }
        return patchIDs(path, Data((log + "\n").utf8)).contains(branchID)
    }

    /// Stable patch ids of a diff or a `git log -p` stream.
    private static func patchIDs(_ path: String, _ input: Data) -> [String] {
        (GitInspector.run(path, ["patch-id", "--stable"], input: input) ?? "")
            .split(separator: "\n").compactMap { $0.split(separator: " ").first.map(String.init) }
    }

    /// `origin/main` for `refs/remotes/origin/main`, `main` for `refs/heads/main`.
    static func short(_ ref: String) -> String {
        for prefix in ["refs/remotes/", "refs/heads/"] where ref.hasPrefix(prefix) { return String(ref.dropFirst(prefix.count)) }
        return ref
    }

    /// Runs `git worktree remove` (never `--force`) from the main repository.
    public static func remove(_ worktree: String, repository: String) -> String? {
        runReportingError(repository, ["worktree", "remove", worktree])
    }

    /// `git worktree prune`: drops administrative entries whose worktree directory is gone.
    public static func prune(repository: String) -> String? {
        runReportingError(repository, ["worktree", "prune"])
    }

    /// Runs a git command that changes the repository; returns git's error text on failure, nil on success.
    private static func runReportingError(_ directory: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + arguments
        process.environment = ["LC_ALL": "C", "HOME": NSHomeDirectory()]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return "\(error)"
        }
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        let text = String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "git exited with status \(process.terminationStatus)" : text
    }
}
