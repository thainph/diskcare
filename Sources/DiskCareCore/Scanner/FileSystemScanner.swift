import Darwin
import Foundation
import Synchronization

/// How aggressively a scan may use the machine.
public enum ScanPriority: Sendable {
    /// Periodic/automatic scans: few threads, background QoS and throttled disk I/O so the
    /// user never notices. Slower, but the app is not waiting on it.
    case background
    /// The user explicitly asked (CLI, "Scan now"): use the machine.
    case userInitiated

    var qualityOfService: QualityOfService {
        switch self {
        case .background: .background
        case .userInitiated: .userInitiated
        }
    }

    /// Most of a scan's cost is kernel time in getattrlistbulk. Measured on ~1M files (APFS SSD):
    /// 2 threads 12.5s / 8s CPU, 4 threads 5.5s / 8s CPU, 11 threads 4.0s / 22s CPU,
    /// 22 threads 4.0s / 32s CPU. Beyond 4 threads only burns CPU, so stay there.
    var defaultWorkerCount: Int {
        switch self {
        // Automatic scans favour a quiet machine over speed; the UI shows progress meanwhile.
        case .background: 1
        case .userInitiated: 4
        }
    }

    /// Applies QoS and the disk I/O policy to the current thread.
    func applyToCurrentThread() {
        Thread.current.qualityOfService = qualityOfService
        if self == .background {
            // Throttled I/O yields to every other process's disk access.
            setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        }
    }
}

public struct ScanOptions: Sendable {
    public var roots: [String]
    /// Absolute paths that are skipped together with their subtree.
    public var excludedPaths: Set<String>
    /// Scanner threads; defaults from `priority`.
    public var workerCount: Int
    /// Do not cross into other volumes (network mounts, disk images, OrbStack NFS…).
    public var stayOnDevice: Bool
    public var priority: ScanPriority
    /// Optional live counters for UI progress.
    public var progress: ScanProgress?

    public init(
        roots: [String],
        excludedPaths: Set<String> = [],
        workerCount: Int? = nil,
        stayOnDevice: Bool = true,
        priority: ScanPriority = .userInitiated,
        progress: ScanProgress? = nil
    ) {
        self.progress = progress
        self.roots = roots.map(Self.normalize)
        self.excludedPaths = Set(excludedPaths.map(Self.normalize))
        self.workerCount = max(1, workerCount ?? priority.defaultWorkerCount)
        self.stayOnDevice = stayOnDevice
        self.priority = priority
    }

    public static func normalize(_ path: String) -> String {
        let standardized = (path as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: standardized).standardizedFileURL.path
        return resolved.count > 1 && resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
    }
}

/// Parallel directory walker built on getattrlistbulk(2).
public enum FileSystemScanner {
    /// Scans synchronously on dedicated threads (blocking I/O stays off the Swift concurrency pool).
    public static func scan(_ options: ScanOptions) -> ScanTree {
        let clock = ContinuousClock.now
        let queue = WorkQueue()
        let hardlinks = InodeSet()

        var seeds: [Job] = []
        for root in options.roots {
            var info = stat()
            guard lstat(root, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            seeds.append(Job(path: root, parent: -1, artifact: nil, rollup: -1, device: info.st_dev, needsNode: true,
                             vendored: ArtifactRules.isVendored(root + "/")))
        }
        queue.push(seeds)

        let workers = (0..<options.workerCount).map { _ in Worker(options: options, queue: queue, hardlinks: hardlinks) }
        let group = DispatchGroup()
        for worker in workers {
            group.enter()
            let priority = options.priority
            let thread = Thread {
                priority.applyToCurrentThread()
                worker.run()
                group.leave()
            }
            thread.stackSize = 1 << 20
            thread.qualityOfService = priority.qualityOfService
            thread.start()
        }
        group.wait()

        var tree = merge(workers: workers, nodeCount: queue.assignedNodeCount, roots: options.roots)
        tree.stats.durationSeconds = (ContinuousClock.now - clock).seconds
        return tree
    }

    public static func scan(_ options: ScanOptions) async -> ScanTree {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                options.priority.applyToCurrentThread()
                continuation.resume(returning: scan(options))
            }
        }
    }

    private static func merge(workers: [Worker], nodeCount: Int, roots: [String]) -> ScanTree {
        var slots = [DirectoryNode?](repeating: nil, count: nodeCount)
        var stats = ScanStats()
        for worker in workers {
            stats.add(worker.stats)
            for node in worker.nodes { slots[Int(node.id)] = node }
        }
        for worker in workers {
            for (target, totals) in worker.rollups { slots[Int(target)]?.own.add(totals) }
        }
        // A node whose directory could not be opened still exists (empty) so ids stay contiguous.
        let nodes = slots.enumerated().map { index, node in
            node ?? DirectoryNode(id: Int32(index), parent: -1, path: "", artifact: nil, markers: [], own: Totals(), total: Totals(), latestSourceModification: 0)
        }
        var tree = ScanTree(roots: roots, nodes: nodes, stats: stats)
        tree.aggregate()
        return tree
    }
}

struct Job {
    var path: String
    /// Node id of this directory, or -1 when it lives inside an artifact.
    var id: Int32 = -1
    var parent: Int32
    var artifact: ArtifactKind?
    /// Artifact node that collects this directory's totals, or -1.
    var rollup: Int32
    var device: dev_t
    var needsNode: Bool
    /// Inside bundled third-party code (`ArtifactRules.isVendored`), inherited from the parent.
    var vendored = false
}

/// LIFO job stack shared by workers. Depth-first order keeps the pending set small.
/// Node ids are assigned at push time, so a child's id is always greater than its parent's.
final class WorkQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private var stack: [Job] = []
    private var active = 0
    private var nextID: Int32 = 0

    var assignedNodeCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return Int(nextID)
    }

    func push(_ jobs: [Job]) {
        condition.lock()
        enqueue(jobs)
        condition.broadcast()
        condition.unlock()
    }

    /// Blocks until a job is available; returns nil once all work is done.
    func next() -> Job? {
        condition.lock()
        defer { condition.unlock() }
        while stack.isEmpty && active > 0 {
            condition.wait()
        }
        guard let job = stack.popLast() else {
            condition.broadcast()
            return nil
        }
        active += 1
        return job
    }

    func complete(children: [Job]) {
        condition.lock()
        enqueue(children)
        active -= 1
        if children.count == 1 {
            condition.signal()
        } else if !children.isEmpty || active == 0 {
            condition.broadcast()
        }
        condition.unlock()
    }

    private func enqueue(_ jobs: [Job]) {
        for var job in jobs {
            if job.needsNode {
                job.id = nextID
                nextID += 1
                if job.artifact != nil { job.rollup = job.id }
            }
            stack.append(job)
        }
    }
}

/// Inode ids of multi-link files already counted, sharded to limit lock contention.
final class InodeSet: Sendable {
    // `Mutex` owns its storage: an `os_unfair_lock` stored in a class and passed with `&` has no address
    // Swift guarantees to be stable.
    private final class Shard: Sendable {
        let ids = Mutex(Set<UInt64>())
    }

    private let shards = (0..<64).map { _ in Shard() }

    /// Returns true the first time an id is seen.
    func insert(_ id: UInt64) -> Bool {
        shards[Int(truncatingIfNeeded: (id &* 0x9E37_79B9_7F4A_7C15) >> 58)].ids.withLock { $0.insert(id).inserted }
    }
}

/// Owns a reader buffer and per-thread results, merged once all workers finish.
final class Worker: @unchecked Sendable {
    private let options: ScanOptions
    private let queue: WorkQueue
    private let hardlinks: InodeSet
    private let reader = BulkDirectoryReader()

    private(set) var nodes: [DirectoryNode] = []
    private(set) var rollups: [Int32: Totals] = [:]
    private(set) var stats = ScanStats()

    init(options: ScanOptions, queue: WorkQueue, hardlinks: InodeSet) {
        self.options = options
        self.queue = queue
        self.hardlinks = hardlinks
    }

    func run() {
        while let job = queue.next() {
            queue.complete(children: process(job))
        }
    }

    private func process(_ job: Job) -> [Job] {
        var totals = Totals()
        var markers: ProjectMarkers = []
        var childNames: [String] = []

        let fd = open(job.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            stats.errors += 1
        } else {
            defer { close(fd) }
            var info = stat()
            if options.stayOnDevice, fstat(fd, &info) == 0, info.st_dev != job.device {
                stats.skippedOtherDevice += 1
            } else {
                stats.directories += 1
                let status = reader.forEachEntry(of: fd) { entry in
                    switch entry.type {
                    case .file:
                        markers.formUnion(ProjectMarkers.match(fileName: entry.name))
                        totals.files += 1
                        totals.latestModification = max(totals.latestModification, entry.modifiedAt)
                        if entry.linkCount > 1 {
                            if hardlinks.insert(entry.fileID) {
                                totals.bytes += entry.allocatedSize
                                totals.hardlinkedBytes += entry.allocatedSize
                            }
                        } else {
                            totals.bytes += entry.allocatedSize
                        }
                    case .directory:
                        let name = String(decoding: entry.name, as: UTF8.self)
                        if name == ".git" { markers.insert(.gitDirectory) }
                        childNames.append(name)
                    case .symlink, .other:
                        break
                    }
                }
                if status != 0 { stats.errors += 1 }
                stats.files += totals.files
                options.progress?.addDirectory(files: Int(totals.files))
            }
        }

        record(job, totals: totals, markers: markers)
        guard options.progress?.isCancelled != true else { return [] }
        return children(of: job, names: childNames, markers: markers)
    }

    private func record(_ job: Job, totals: Totals, markers: ProjectMarkers) {
        if job.id >= 0 {
            nodes.append(DirectoryNode(
                id: job.id, parent: job.parent, path: job.path, artifact: job.artifact,
                markers: markers, own: totals, total: Totals(), latestSourceModification: 0
            ))
        } else if job.rollup >= 0 {
            rollups[job.rollup, default: Totals()].add(totals)
        }
    }

    private func children(of job: Job, names: [String], markers: ProjectMarkers) -> [Job] {
        let prefix = job.path == "/" ? "/" : job.path + "/"
        var jobs: [Job] = []
        jobs.reserveCapacity(names.count)
        for name in names {
            let path = prefix + name
            if !options.excludedPaths.isEmpty, options.excludedPaths.contains(path) { continue }
            if job.rollup >= 0 {
                jobs.append(Job(path: path, parent: -1, artifact: nil, rollup: job.rollup, device: job.device, needsNode: false))
            } else {
                let kind = ArtifactRules.classify(directoryName: name, parentMarkers: markers, vendored: job.vendored)
                jobs.append(Job(path: path, parent: job.id, artifact: kind, rollup: -1, device: job.device, needsNode: true,
                                vendored: job.vendored || ArtifactRules.isVendoredName(name)))
            }
        }
        return jobs
    }
}
