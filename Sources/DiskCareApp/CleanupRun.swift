import AppKit
import DiskCareCore
import SwiftUI

/// A cleanup in progress, fed by the cleaners' start and finish callbacks. Item keys: a project
/// candidate's path, "cache:<target id>", "docker:<item id>".
struct CleanupProgress {
    let total: Int
    /// Key → display title and estimated size, fixed when the cleanup starts.
    let items: [String: (title: String, bytes: Int64)]
    var running: [String] = []
    var succeeded: Set<String> = []
    var failed: [String: String] = [:]
    var freedBytes: Int64 = 0
    /// "Stop" was pressed: running items finish, the rest are skipped.
    var stopping = false

    var done: Int { succeeded.count + failed.count }

    /// A start (`error == .none`) or a finish (`.some(nil)` = succeeded, `.some(text)` = failed).
    mutating func apply(_ key: String, error: String??) {
        switch error {
        case .none:
            running.append(key)
        case .some(let failure):
            running.removeAll { $0 == key }
            if let failure {
                failed[key] = failure
            } else {
                succeeded.insert(key)
                freedBytes += items[key]?.bytes ?? 0
            }
        }
    }
    var fraction: Double { total == 0 ? 0 : Double(done) / Double(total) }
    var currentTitle: String? { running.first.flatMap { items[$0]?.title } }

    /// "Cleaning 3/12 · node_modules · 1.2 GB freed".
    var line: String {
        var parts = [L("Cleaning \(min(done + 1, total))/\(total)", "Đang dọn \(min(done + 1, total))/\(total)")]
        if let currentTitle { parts.append(currentTitle) }
        if freedBytes > 0 { parts.append(L("\(ByteFormat.string(freedBytes)) freed", "đã giải phóng \(ByteFormat.string(freedBytes))")) }
        if stopping { parts.append(L("stopping after the current item…", "sẽ dừng sau mục hiện tại…")) }
        return parts.joined(separator: " · ")
    }
}

/// How the last cleanup ended.
struct CleanupResult: Identifiable {
    let id = UUID()
    let cleaned: Int
    let total: Int
    let skipped: Int
    let freedBytes: Int64?
    let movedToTrash: Bool
    let failures: [(title: String, error: String)]

    var message: String {
        var text = L("Cleaned \(cleaned)/\(total) items", "Đã dọn \(cleaned)/\(total) mục")
        if let freedBytes, freedBytes > 0 { text += L(" · \(ByteFormat.string(freedBytes)) more free", " · trống thêm \(ByteFormat.string(freedBytes))") }
        if skipped > 0 { text += L(" · stopped, \(skipped) not started", " · đã dừng, \(skipped) mục chưa làm") }
        if movedToTrash { text += L(" · empty the Trash to get the space back", " · dọn Thùng rác để lấy lại chỗ") }
        return text
    }

    /// First failures with their reasons.
    var failureText: String? {
        guard !failures.isEmpty else { return nil }
        return L("Failed: ", "Lỗi: ") + failures.prefix(3).map { "\($0.title) – \($0.error)" }.joined(separator: "; ")
            + (failures.count > 3 ? L(" and \(failures.count - 3) more", " và \(failures.count - 3) mục khác") : "")
    }
}

/// Where a row stands in the running (or just finished) cleanup.
enum RowCleanupState {
    case running, done, failed
}

extension AppModel {
    // MARK: Running a cleanup

    /// Cleans what the review listed: Docker, then projects, then caches, off the main thread. Progress is
    /// shown live; "Stop" skips what has not started. Afterwards the reports are updated locally and only
    /// what was cleaned is measured again (no full rescan: the schedule keeps doing those).
    func cleanReviewed(projects: [CleanupCandidate], caches targets: [CacheCleanTarget], docker dockerPlan: DockerCleanupPlan? = nil) {
        let socketPath = dockerReport?.socketPath
        let dockerItems = socketPath == nil ? [] : dockerPlan?.items ?? []
        // Never while a scan runs: it would replace the report with what it measured before the deletions.
        guard !isCleaning, !isScanning, !(projects.isEmpty && targets.isEmpty && dockerItems.isEmpty),
              SupportDirectory.destructiveActionsRefusal() == nil else { return }
        cleanupResult = nil

        var items: [String: (title: String, bytes: Int64)] = [:]
        for candidate in projects {
            let owner = URL(fileURLWithPath: candidate.workspacePath ?? candidate.path).lastPathComponent
            let name = URL(fileURLWithPath: candidate.path).lastPathComponent
            items[candidate.path] = (candidate.action == .deleteArtifact && owner != name ? "\(owner)/\(name)" : owner, candidate.bytes)
        }
        for target in targets { items["cache:" + target.id] = (target.title, target.bytes) }
        for item in dockerItems { items["docker:" + item.id] = (item.label, item.estimatedBytes ?? 0) }
        cleanupProgress = CleanupProgress(total: items.count, items: items)

        // Callbacks arrive on cleaner threads, possibly thousands a second (many small caches): they are
        // buffered in order and applied on the main thread at most ten times a second.
        let events = CleanupEventBuffer { [weak self] batch in
            guard let self, var progress = cleanupProgress else { return }
            for (key, error) in batch { progress.apply(key, error: error) }
            cleanupProgress = progress
        }
        let emit: @Sendable (_ key: String, _ error: String??) -> Void = { key, error in events.add(key, error) }
        let controls = ["", "cache:", "docker:"].map { prefix in CleanupControl { emit(prefix + $0, .none) } }
        cleanupControls = controls
        let roots = report?.cleanupRoots ?? [NSHomeDirectory()]
        let mode: CleanupMode = settings.moveToTrash ? .trash : .delete
        let before = space?.availableBytes
        Task {
            let (outcomes, cacheResult, dockerOutcomes) = await Task.detached(priority: .userInitiated) {
                let docker = socketPath.flatMap { path in
                    dockerPlan.map { DockerCleaner(socketPath: path).execute($0, control: controls[2]) { emit("docker:" + $0.item.id, .some($0.error)) } }
                } ?? []
                let projects = Cleaner.execute(projects, roots: roots, mode: mode, control: controls[0]) {
                    emit($0.candidate.path, .some($0.succeeded ? nil : $0.error ?? "error"))
                }
                let caches = CacheCleaner.clean(targets, mode: mode, control: controls[1]) {
                    emit("cache:" + $0.target.id, .some($0.succeeded ? nil : $0.error ?? "error"))
                }
                return (projects, caches, docker)
            }.value
            events.flush()
            await finishCleanup(projects: outcomes, caches: cacheResult.outcomes, docker: dockerOutcomes, total: items.count, mode: mode, freeBefore: before)
        }
    }

    /// "Stop": finishes the items being deleted, skips the rest.
    func stopCleanup() {
        cleanupControls.forEach { $0.cancel() }
        cleanupProgress?.stopping = true
    }

    private func finishCleanup(
        projects: [CleanupOutcome], caches: [CacheCleanOutcome], docker: [DockerCleanupOutcome], total: Int, mode: CleanupMode, freeBefore: Int64?
    ) async {
        // Show the cleaned state right away: drop what is gone from the reports, measure free space.
        if !projects.isEmpty {
            lastCleanup = (Date(), projects)
        }
        if !projects.isEmpty, let current = report {
            report = current.applyingCleanup(projects)
            let removed = Set(projects.filter { $0.succeeded && $0.candidate.action != .pruneWorktrees }.map(\.candidate.path))
            if !removed.isEmpty { recentlyCleaned = (removed, reportRevision) }
            growth.didClean(paths: Set(projects.filter { $0.succeeded && $0.candidate.action != .pruneWorktrees }.map(\.candidate.path)))
            if let report { growth.startWatching(report, excludedPaths: scanScope?.excludedPaths ?? settings.scanScope().excludedPaths) }
        }
        refreshFreeSpace()
        let failures = projects.filter { !$0.succeeded }.map { (URL(fileURLWithPath: $0.candidate.path).lastPathComponent, $0.error ?? "error") }
            + caches.filter { !$0.succeeded }.map { ($0.target.title, $0.error ?? "error") }
            + docker.filter { !$0.succeeded }.map { ($0.item.label, $0.error ?? "error") }
        let attempted = projects.count + caches.count + docker.count
        let freed = freeBefore.flatMap { before in space.map { $0.availableBytes - before } }
        cleanupResult = CleanupResult(
            cleaned: attempted - failures.count, total: total, skipped: total - attempted, freedBytes: freed,
            movedToTrash: mode == .trash, failures: failures.map { (title: $0.0, error: $0.1) }
        )
        cleanupProgress = nil
        cleanupControls = []
        if let id = cleanupResult?.id {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if self?.cleanupResult?.id == id { self?.cleanupResult = nil }
            }
        }

        // Only the cleaned page's picks go; cleaned safe items are ticked again when they come back.
        if !projects.isEmpty {
            selectedPlanPaths.removeAll()
            worktreeSelection.removeAll()
        }
        let cleanedCaches = Set(caches.map(\.target.id))
        self.caches.selection.subtract(cleanedCaches)
        seenSafeCacheIDs.subtract(cleanedCaches)
        if !docker.isEmpty {
            dockerSelection = DockerCleanupSelection()
            sawDockerBuildCache = false
        }

        // Measure again only what was cleaned: those caches and Docker (one API call).
        if !caches.isEmpty {
            await self.caches.remeasure(Set(caches.map { $0.target.id.split(separator: "/").first.map(String.init) ?? $0.target.id }))
        }
        if !docker.isEmpty {
            let fresh = await DockerScanner.scan()
            if fresh != dockerReport { dockerReport = fresh }
            growth.didScanDocker(fresh)
        }
        preselectSafe()
        saveSnapshot()
    }

    // MARK: Row states

    /// The state of a row whose items are these keys or lie below them (a worktree and its build folders).
    func cleanupState(under paths: [String]) -> RowCleanupState? {
        guard let progress = cleanupProgress else {
            // Just cleaned, until the projects snapshot without these rows is applied.
            guard let cleaned = recentlyCleaned?.paths else { return nil }
            return paths.contains { path in cleaned.contains { path == $0 || path.hasPrefix($0 + "/") } } ? .done : nil
        }
        func matches(_ key: String) -> Bool { paths.contains { key == $0 || key.hasPrefix($0 + "/") } }
        if progress.running.contains(where: matches) { return .running }
        if progress.failed.keys.contains(where: matches) { return .failed }
        if progress.succeeded.contains(where: matches) { return .done }
        return nil
    }

    func cleanupState(cacheIDs: [String]) -> RowCleanupState? {
        cleanupState(keys: cacheIDs.map { "cache:" + $0 })
    }

    /// Docker rows by item id prefix ("removeImage:", "pruneBuildCache:", "removeVolume:<name>").
    func cleanupState(dockerPrefix prefix: String) -> RowCleanupState? {
        guard let progress = cleanupProgress else { return nil }
        let key = "docker:" + prefix
        if progress.running.contains(where: { $0.hasPrefix(key) }) { return .running }
        if progress.failed.keys.contains(where: { $0.hasPrefix(key) }) { return .failed }
        if progress.succeeded.contains(where: { $0.hasPrefix(key) }) { return .done }
        return nil
    }

    private func cleanupState(keys: [String]) -> RowCleanupState? {
        guard let progress = cleanupProgress else { return nil }
        if keys.contains(where: progress.running.contains) { return .running }
        if keys.contains(where: { progress.failed[$0] != nil }) { return .failed }
        if keys.contains(where: progress.succeeded.contains) { return .done }
        return nil
    }
}

/// Cleaner callbacks, from any thread, delivered to the main thread in order and at most every 100 ms.
final class CleanupEventBuffer: @unchecked Sendable {
    typealias Event = (key: String, error: String??)

    private let lock = NSLock()
    private var events: [Event] = []
    private var scheduled = false
    private let deliver: @MainActor ([Event]) -> Void

    init(deliver: @escaping @MainActor ([Event]) -> Void) {
        self.deliver = deliver
    }

    func add(_ key: String, _ error: String??) {
        let schedule = lock.withLock {
            events.append((key, error))
            defer { scheduled = true }
            return !scheduled
        }
        guard schedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { self.drain() } }
    }

    /// Delivers what is buffered now (the cleaners finished).
    @MainActor
    func flush() { drain() }

    @MainActor
    private func drain() {
        let batch = lock.withLock {
            defer { events.removeAll(); scheduled = false }
            return events
        }
        if !batch.isEmpty { deliver(batch) }
    }
}

// MARK: Views

/// Replaces a row's actions while it is part of the running cleanup.
struct RowCleanupBadge: View {
    let state: RowCleanupState

    var body: some View {
        HStack(spacing: 6) {
            switch state {
            case .running:
                ProgressView().controlSize(.small)
                Text(L("Deleting…", "Đang xoá…"))
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
                Text(L("Deleted", "Đã xoá"))
            case .failed:
                Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.destructive)
                Text(L("Failed", "Lỗi"))
            }
        }
        .font(Theme.font(11))
        .foregroundStyle(Theme.mutedForeground)
        .frame(minWidth: 120, alignment: .trailing)
    }
}

/// The bottom bar while cleaning: progress, the current item, what was freed, and Stop.
struct CleanupProgressBar: View {
    let model: AppModel
    let progress: CleanupProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(progress.line).font(Theme.font(13, .medium)).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(progress.stopping ? L("Stopping…", "Đang dừng…") : L("Stop", "Dừng")) { model.stopCleanup() }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.mutedForeground)
                    .disabled(progress.stopping)
                    .help(L("Stops after the items being deleted now", "Dừng sau các mục đang xoá"))
            }
            ProgressView(value: progress.fraction)
        }
        .bottomBarSurface()
    }
}

/// The bottom bar after a cleanup: how it went, on whatever page the user is.
struct CleanupResultBar: View {
    let model: AppModel
    let result: CleanupResult

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: result.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(result.failures.isEmpty ? Theme.success : Theme.abnormal)
            VStack(alignment: .leading, spacing: 3) {
                Text(result.message).font(Theme.font(13, .medium))
                if let failures = result.failureText {
                    Text(failures).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).lineLimit(3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(L("Close", "Đóng")) { model.cleanupResult = nil }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.mutedForeground)
        }
        .bottomBarSurface()
    }
}

extension View {
    /// The floating glass toolbar pinned to the bottom of the window (nearly opaque: it floats over lists).
    func bottomBarSurface() -> some View {
        modifier(BottomBarSurface())
    }
}

private struct BottomBarSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .padding(.vertical, 8)
            .padding(.leading, 16).padding(.trailing, 8)
            .frame(minHeight: 48)
            .background(reduceTransparency ? Theme.cardSolid : Theme.bar, in: shape)
            .overlay(shape.strokeBorder(Theme.glassBorder, lineWidth: 1))
            .shadow(color: .black.opacity(0.18), radius: 15, y: 10)
            .padding(.horizontal, Metrics.pagePadding)
            .padding(.bottom, 18)
    }
}

/// One line of cleanup progress or result, for the Overview card and the menu popover.
struct CleanupStatusLine: View {
    let model: AppModel
    @Environment(\.isPageVisible) private var isVisible

    var body: some View {
        if !isVisible {
            EmptyView()
        } else if let progress = model.cleanupProgress {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(progress.line).font(Theme.font(13)).lineLimit(1).truncationMode(.middle)
                }
                ProgressView(value: progress.fraction)
            }
        } else if let result = model.cleanupResult {
            Label(result.message + (result.failureText.map { " · " + $0 } ?? ""),
                  systemImage: result.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(Theme.font(13))
                .foregroundStyle(result.failures.isEmpty ? Theme.success : Theme.abnormal)
                .lineLimit(2)
        }
    }
}
