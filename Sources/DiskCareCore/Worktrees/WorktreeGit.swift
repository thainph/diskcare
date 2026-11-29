import Darwin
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
    /// - Parameter squashCache: squash-merge verdicts by (HEAD, base) commit, reused across scans.
    public static func branchState(_ path: String, branch: String?, squashCache: SquashMergeCache? = nil) -> WorktreeBranchState {
        branchState(path, branch: branch, squashCache: squashCache, squashCheck: isSquashMerged)
    }

    /// - Parameter squashCheck: decides a squash merge (nil = undetermined); replaceable in tests.
    static func branchState(
        _ path: String, branch: String?, squashCache: SquashMergeCache?, squashCheck: (String, String) -> Bool?
    ) -> WorktreeBranchState {
        var state = WorktreeBranchState()
        if let branch, baseBranchNames.contains(branch) { return state }
        let bases = existingBaseCommits(path).filter { short($0.ref) != branch }
        state.mergedInto = bases.first { GitInspector.run(path, ["merge-base", "--is-ancestor", "HEAD", $0.ref]) != nil }.map { short($0.ref) }
        if let first = bases.first {
            state.commitsAhead = GitInspector.run(path, ["rev-list", "--count", "\(first.ref)..HEAD"]).flatMap { Int($0) }
        }
        if state.mergedInto == nil, let head = GitInspector.run(path, ["rev-parse", "HEAD"]) {
            state.squashMergedInto = bases.first { base in
                if let cached = squashCache?.verdict(head: head, base: base.commit) { return cached }
                // Undetermined (timeout, too much output): not merged for now, and not remembered.
                guard let merged = squashCheck(path, base.ref) else { return false }
                squashCache?.store(merged, head: head, base: base.commit)
                return merged
            }.map { short($0.ref) }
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
    static func existingBaseRefs(_ path: String) -> [String] { existingBaseCommits(path).map(\.ref) }

    static func existingBaseCommits(_ path: String) -> [(ref: String, commit: String)] {
        var commits: [String: String] = [:]
        for line in (GitInspector.run(path, ["for-each-ref", "--format=%(refname) %(objectname)"] + baseRefs) ?? "").split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2 { commits[String(parts[0])] = String(parts[1]) }
        }
        var seen = Set<String>()
        return baseRefs.compactMap { ref in commits[ref].flatMap { seen.insert($0).inserted ? (ref, $0) : nil } }
    }

    /// Whether `base` already holds HEAD's changes as other commits: every commit replayed one by one
    /// (`git cherry` lists only `-`), or the whole branch squashed into one commit with the same patch id.
    /// Nil when git could not tell (timeout, output over the cap).
    static func isSquashMerged(_ path: String, into base: String) -> Bool? {
        guard let mergeBase = GitInspector.run(path, ["merge-base", base, "HEAD"]) else { return nil }
        guard !mergeBase.isEmpty else { return false }
        if let cherry = GitInspector.run(path, ["cherry", base, "HEAD"]) {
            let lines = cherry.split(separator: "\n")
            if lines.isEmpty { return false }
            if lines.allSatisfy({ $0.hasPrefix("-") }) { return true }
        }
        guard let diff = GitInspector.run(path, ["diff", "--no-color", "--no-ext-diff", mergeBase, "HEAD"]) else { return nil }
        guard !diff.isEmpty else { return false }
        guard let branchID = patchIDs(path, Data((diff + "\n").utf8))?.first else { return nil }
        // Bounded: a long-diverged base would otherwise stream hundreds of MB through patch-id.
        guard let log = GitInspector.run(path, [
            "log", "-p", "--no-color", "--no-ext-diff", "--no-merges", "--format=commit %H",
            "--max-count=\(squashSearchDepth)", "\(mergeBase)..\(base)",
        ], timeout: 30, maxOutputBytes: 64 << 20) else { return nil }
        guard !log.isEmpty else { return false }
        return patchIDs(path, Data((log + "\n").utf8)).map { $0.contains(branchID) }
    }

    /// Stable patch ids of a diff or a `git log -p` stream; nil when git failed.
    private static func patchIDs(_ path: String, _ input: Data) -> [String]? {
        GitInspector.run(path, ["patch-id", "--stable"], input: input)
            .map { $0.split(separator: "\n").compactMap { $0.split(separator: " ").first.map(String.init) } }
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

    /// Re-checks right before `git worktree remove`: why removing `worktree` would lose something, or nil.
    /// Same rules as `WorktreeInfo.manualRemovalBlocker`, read fresh from git.
    public static func removalProblem(_ worktree: String, repository: String) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: worktree + "/.git", isDirectory: &isDirectory) else { return "not a git worktree" }
        if isDirectory.boolValue { return "main checkout" }
        let normalized = ScanOptions.normalize(worktree), real = WorktreeDiscovery.resolve(worktree)
        guard let entry = list(repository)?.dropFirst().first(where: { ScanOptions.normalize($0.path) == normalized || $0.path == real })
        else { return "not a worktree of \(repository.abbreviatingHome)" }
        if entry.locked != nil { return "locked" }
        guard let git = GitInspector.inspect(worktree) else { return "git state unknown" }
        if git.uncommittedChanges > 0 { return "\(git.uncommittedChanges) uncommitted changes" }
        guard let ignored = ignoredUserFiles(worktree) else { return "could not list ignored files" }
        if !ignored.isEmpty {
            return "holds ignored files git would delete: " + ignored.prefix(3).joined(separator: ", ") + (ignored.count > 3 ? " and \(ignored.count - 3) more" : "")
        }
        if git.branch == "HEAD" {
            let state = branchState(worktree, branch: nil)
            if state.mergedInto == nil, state.squashMergedInto == nil { return "detached HEAD with unmerged commits" }
        }
        return nil
    }

    // MARK: Ignored files

    /// Ignored files `git worktree remove` would delete although nobody can rebuild them (`.env.local`, a dev
    /// database, notes): every ignored path except build folders and dependencies (`ArtifactRules`) and
    /// Finder litter. Relative to the worktree; nil when git could not tell.
    public static func ignoredUserFiles(_ worktree: String) -> [String]? {
        guard let status = GitInspector.run(worktree, ["status", "--porcelain", "-z", "--ignored=matching", "--untracked-files=normal"])
        else { return nil }
        return status.split(separator: "\0").compactMap { entry -> String? in
            guard entry.hasPrefix("!! ") else { return nil }
            let relative = String(entry.dropFirst(3))
            return isRegenerable(relative, in: worktree) ? nil : relative
        }
    }

    static let litter: Set<String> = [".DS_Store", "Thumbs.db", ".localized"]

    /// Ignored path a tool rebuilds: a regenerable artifact directory (classified like the scanner), or inside one.
    static func isRegenerable(_ relative: String, in worktree: String) -> Bool {
        let trimmed = relative.hasSuffix("/") ? String(relative.dropLast()) : relative
        let components = trimmed.split(separator: "/").map(String.init)
        guard let last = components.last else { return false }
        if litter.contains(last) { return true }
        var parent = worktree
        for name in components {
            let parentPath = parent
            parent += "/" + name
            let vendored = ArtifactRules.isVendored(parentPath + "/")
            if let kind = ArtifactRules.classify(directoryName: name, parentMarkers: markers(of: parentPath), vendored: vendored),
               kind.isRegenerable, isDirectory(parent) {
                return true
            }
        }
        return false
    }

    private static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func markers(of directory: String) -> ProjectMarkers {
        var markers: ProjectMarkers = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] where !isDirectory(directory + "/" + name) {
            markers.formUnion(Array(name.utf8).withUnsafeBufferPointer(ProjectMarkers.match))
        }
        return markers
    }

    // MARK: Prune

    /// A worktree entry whose directory is gone, as git keeps it in `<repo>/.git/worktrees/<name>`.
    public struct PrunableEntry: Sendable, Equatable {
        /// `.git/worktrees/<name>`: what pruning removes.
        public let adminDirectory: String
        /// Where the worktree was.
        public let worktreePath: String
    }

    /// Entries safe to forget one by one: the worktree directory is gone, the entry is not locked, and the
    /// place it lived is reachable now. Entries under `/Volumes/` or on a volume that is not mounted are
    /// never included: the worktree may be on a drive that is just unplugged.
    public static func prunableEntries(repository: String) -> [PrunableEntry] {
        let admin = [repository + "/.git/worktrees", repository + "/worktrees"].first { isDirectory($0) }
        guard let admin else { return [] }
        let repositoryDevice = device(of: repository)
        return ((try? FileManager.default.contentsOfDirectory(atPath: admin)) ?? []).sorted().compactMap { name in
            let entry = admin + "/" + name
            guard !FileManager.default.fileExists(atPath: entry + "/locked"),
                  let gitdir = try? String(contentsOfFile: entry + "/gitdir", encoding: .utf8) else { return nil }
            let gitFile = gitdir.trimmingCharacters(in: .whitespacesAndNewlines)
            let worktree = (gitFile as NSString).deletingLastPathComponent
            guard gitFile.hasPrefix("/"), !FileManager.default.fileExists(atPath: gitFile), !FileManager.default.fileExists(atPath: worktree),
                  isOnMountedVolume(worktree, repository: repository, repositoryDevice: repositoryDevice) else { return nil }
            return PrunableEntry(adminDirectory: entry, worktreePath: worktree)
        }
    }

    /// Not under `/Volumes/`, and the nearest existing ancestor is on the repository's volume and mount (an
    /// unmounted drive leaves only its mount point's parent behind, on another device or mount).
    static func isOnMountedVolume(_ path: String, repository: String, repositoryDevice: dev_t?) -> Bool {
        let resolved = ScanOptions.normalize(path)
        guard !resolved.hasPrefix("/Volumes/"), let repositoryDevice else { return false }
        var ancestor = (resolved as NSString).deletingLastPathComponent
        while !FileManager.default.fileExists(atPath: ancestor), ancestor != "/" {
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        return ancestor != "/" && device(of: ancestor) == repositoryDevice
            && mountPoint(of: ancestor) != nil && mountPoint(of: ancestor) == mountPoint(of: repository)
    }

    /// Where the file system holding `path` is mounted (`statfs` `f_mntonname`).
    static func mountPoint(of path: String) -> String? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        return withUnsafeBytes(of: &info.f_mntonname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static func device(of path: String) -> dev_t? {
        var info = stat()
        return stat(path, &info) == 0 ? info.st_dev : nil
    }

    /// Forgets one entry after checking it again (`prunableEntries`); returns an error text on failure.
    public static func prune(_ entry: PrunableEntry, repository: String) -> String? {
        guard prunableEntries(repository: repository).contains(entry) else { return "worktree entry changed since scan" }
        do {
            try FileManager.default.removeItem(atPath: entry.adminDirectory)
            return nil
        } catch {
            return "\(error)"
        }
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

/// Squash-merge verdicts by (HEAD commit, base commit): they never change, and computing one costs a
/// `git log -p` of the base. Kept in a small JSON file between scans.
public final class SquashMergeCache: @unchecked Sendable {
    public static var defaultPath: String {
        (HistoryStore.defaultPath as NSString).deletingLastPathComponent + "/squash-merge-cache.json"
    }

    /// Entries kept; older ones are dropped first.
    static let capacity = 5_000

    private let path: String?
    private let lock = NSLock()
    private var verdicts: [String: Bool]
    private var order: [String]
    private var changed = false

    public init(path: String? = SquashMergeCache.defaultPath) {
        self.path = path
        let stored = path.flatMap { FileManager.default.contents(atPath: $0) }
            .flatMap { try? JSONDecoder().decode([[String]].self, from: $0) } ?? []
        order = stored.compactMap { $0.count == 2 ? $0[0] : nil }
        verdicts = Dictionary(stored.compactMap { $0.count == 2 ? ($0[0], $0[1] == "1") : nil }, uniquingKeysWith: { $1 })
    }

    public func verdict(head: String, base: String) -> Bool? {
        lock.withLock { verdicts[head + ":" + base] }
    }

    public func store(_ merged: Bool, head: String, base: String) {
        lock.withLock {
            let key = head + ":" + base
            if verdicts.updateValue(merged, forKey: key) == nil { order.append(key) }
            if order.count > Self.capacity {
                for old in order.prefix(order.count - Self.capacity) { verdicts[old] = nil }
                order.removeFirst(order.count - Self.capacity)
            }
            changed = true
        }
    }

    /// Writes the file when something was added.
    public func save() {
        let snapshot: [[String]]? = lock.withLock {
            guard changed else { return nil }
            changed = false
            return order.compactMap { key in verdicts[key].map { [key, $0 ? "1" : "0"] } }
        }
        guard let path, let snapshot, let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
