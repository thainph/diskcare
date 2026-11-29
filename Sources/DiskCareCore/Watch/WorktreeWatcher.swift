import Foundation

/// Watches repositories' git directories and reports each linked worktree created while it runs, once
/// it has settled (checkout done, dependencies installed), with its measured size. Git directories inside
/// `coveredPaths` get their events from another stream (`ingest`, fed by `GrowthWatcher`); only the others
/// get a stream of their own, so git activity wakes the app once, not twice.
///
/// Callbacks run on a private background queue; hop to the main actor for UI work.
public final class WorktreeWatcher: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// FSEvents coalescing delay; a new worktree is measured only after `settleSeconds` anyway.
        public var latency: TimeInterval = 60
        /// First measurement this long after the worktree appears, then again at the same interval…
        public var settleSeconds: TimeInterval = 120
        /// …until two measurements agree within this fraction (or 10 MB)…
        public var stableFraction: Double = 0.02
        /// …or this long after it appeared.
        public var maxWaitSeconds: TimeInterval = 1_800

        public init() {}
    }

    /// A worktree that appeared and settled.
    public struct Event: Sendable, Equatable {
        public let repository: String
        public let worktreePath: String
        /// Linked worktrees of the repository now, this one included.
        public let worktreeCount: Int
        public let bytes: Int64
        public let measuredAt: Date

        /// As a growth alert, for `HistoryStore.recordAlert` and the growth feed.
        public var alert: GrowthWatcher.Alert {
            GrowthWatcher.Alert(
                measurement: GrowthWatcher.Measurement(
                    path: worktreePath, kind: .gitMetadata, bytes: bytes, previousBytes: 0, baselineBytes: 0, measuredAt: measuredAt
                ),
                reason: .worktreeAdded(count: worktreeCount)
            )
        }
    }

    public let repositories: [String]
    public let configuration: Configuration
    /// Folders another stream already watches and feeds in through `ingest`.
    public let coveredPaths: [String]

    private let onAdded: @Sendable (Event) -> Void
    private let measure: @Sendable (String) -> Int64
    private let queue = DispatchQueue(label: "dev.diskcare.worktree-watcher", qos: .utility)
    private let measureQueue = DispatchQueue(label: "dev.diskcare.worktree-measure", qos: .background)

    // State below is only touched on `queue`.
    private var known: [String: Set<String>] = [:]
    /// Worktree path → (repository, first seen, last measured size).
    private var pending: [String: (repository: String, since: Date, lastBytes: Int64?)] = [:]
    private var watcher: FSEventsWatcher?

    /// - Parameters:
    ///   - repositories: main checkouts (their `.git` directories are watched).
    ///   - coveredPaths: folders whose events arrive through `ingest` instead (`GrowthWatcher.watchedPaths`).
    ///   - measure: size of a worktree; defaults to the bulk scanner at background priority.
    public init(
        repositories: [String], configuration: Configuration = Configuration(), coveredPaths: [String] = [],
        measure: @escaping @Sendable (String) -> Int64 = WorktreeWatcher.measure,
        onAdded: @escaping @Sendable (Event) -> Void
    ) {
        self.repositories = Array(Set(repositories.map(ScanOptions.normalize))).sorted()
        self.configuration = configuration
        self.coveredPaths = coveredPaths.map(ScanOptions.normalize)
        self.measure = measure
        self.onAdded = onAdded
        for repository in self.repositories {
            known[repository] = Set(Self.linkedWorktrees(ofRepository: repository))
        }
    }

    deinit {
        watcher?.stop()
    }

    /// Git directories that need a stream of their own: existing ones outside `coveredPaths`.
    public var uncoveredGitDirectories: [String] {
        repositories.map { $0 + "/.git" }.filter { path in
            var isDirectory: ObjCBool = false
            return !coveredPaths.contains { path.hasPrefix($0 == "/" ? "/" : $0 + "/") }
                && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    /// Starts the stream for the uncovered git directories, if there are any.
    @discardableResult
    public func start() -> Bool {
        queue.sync {
            guard watcher == nil else { return true }
            let gitDirs = uncoveredGitDirectories
            guard !gitDirs.isEmpty else { return !repositories.isEmpty }
            let watcher = FSEventsWatcher(paths: gitDirs, latency: configuration.latency) { [weak self] batch in
                guard let self else { return }
                queue.async { self.handle(batch) }
            }
            guard watcher.start() else { return false }
            self.watcher = watcher
            return true
        }
    }

    public func stop() {
        let current = queue.sync { () -> FSEventsWatcher? in
            defer { watcher = nil }
            pending.removeAll()
            return watcher
        }
        current?.stop()
    }

    /// Linked worktree paths registered in a repository (`.git/worktrees/*/gitdir`).
    public static func linkedWorktrees(ofRepository repository: String) -> [String] {
        let admin = repository + "/.git/worktrees"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: admin)) ?? []
        return names.compactMap { name in
            guard let gitdir = try? String(contentsOfFile: "\(admin)/\(name)/gitdir", encoding: .utf8) else { return nil }
            let path = gitdir.trimmingCharacters(in: .whitespacesAndNewlines)
            return path.hasSuffix("/.git") ? String(path.dropLast("/.git".count)) : (path as NSString).deletingLastPathComponent
        }.sorted()
    }

    public static func measure(_ path: String) -> Int64 {
        FileSystemScanner.scan(ScanOptions(roots: [path], workerCount: 2, priority: .background)).stats.bytes
    }

    /// A batch from a stream that covers some of the repositories (`coveredPaths`).
    public func ingest(_ batch: FSEventBatch) {
        queue.async { self.handle(batch) }
    }

    // MARK: Event handling (on `queue`)

    private func handle(_ batch: FSEventBatch) {
        for repository in Self.repositoriesWithWorktreeChanges(in: batch, among: Set(repositories)) {
            check(repository: repository)
        }
    }

    /// Repositories whose `.git` or `.git/worktrees…` changed, in one pass over the batch (a shared stream
    /// reports every folder a build touched). Subtree changes above a `.git` count for the repositories below.
    static func repositoriesWithWorktreeChanges(in batch: FSEventBatch, among repositories: Set<String>) -> Set<String> {
        var found = Set<String>()
        for directory in batch.directories.union(batch.subtreesChanged) {
            let repository: Substring
            if directory.hasSuffix("/.git") {
                repository = directory.dropLast("/.git".count)
            } else if let range = directory.range(of: "/.git/worktrees"),
                      range.upperBound == directory.endIndex || directory[range.upperBound] == "/" {
                repository = directory[..<range.lowerBound]
            } else {
                continue
            }
            if repositories.contains(String(repository)) { found.insert(String(repository)) }
        }
        for subtree in batch.subtreesChanged {
            let prefix = subtree == "/" ? "/" : subtree + "/"
            found.formUnion(repositories.filter { $0.hasPrefix(prefix) })
        }
        return found
    }

    /// Re-reads a repository's worktrees; new ones are measured once settled. Internal for tests.
    func check(repository given: String, now: Date = Date()) {
        let repository = ScanOptions.normalize(given)
        let current = Set(Self.linkedWorktrees(ofRepository: repository))
        let previous = known[repository] ?? []
        known[repository] = current
        for path in current.subtracting(previous) where pending[path] == nil {
            pending[path] = (repository, now, nil)
            schedule(path, after: configuration.settleSeconds)
        }
    }

    /// Runs `check` on the watcher's queue and waits (tests).
    func checkNow(repository: String) {
        queue.sync { check(repository: repository) }
    }

    private func schedule(_ path: String, after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, pending[path] != nil else { return }
            measureQueue.async { [weak self] in
                guard let self else { return }
                let bytes = FileManager.default.fileExists(atPath: path) ? measure(path) : -1
                queue.async { self.measured(path, bytes: bytes) }
            }
        }
    }

    private func measured(_ path: String, bytes: Int64) {
        guard let entry = pending[path] else { return }
        guard bytes >= 0 else {
            pending[path] = nil  // removed again before it settled
            return
        }
        let now = Date()
        let tolerance = max(10_000_000, Int64(Double(bytes) * configuration.stableFraction))
        let settled = entry.lastBytes.map { abs($0 - bytes) <= tolerance } ?? false
        guard settled || now.timeIntervalSince(entry.since) >= configuration.maxWaitSeconds else {
            pending[path] = (entry.repository, entry.since, bytes)
            schedule(path, after: configuration.settleSeconds)
            return
        }
        pending[path] = nil
        let count = known[entry.repository]?.count ?? Self.linkedWorktrees(ofRepository: entry.repository).count
        onAdded(Event(repository: entry.repository, worktreePath: path, worktreeCount: count, bytes: bytes, measuredAt: now))
    }
}
