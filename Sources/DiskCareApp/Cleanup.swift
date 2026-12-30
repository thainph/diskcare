import AppKit
import DiskCareCore
import SwiftUI

/// What one review sheet cleans, fixed when it opens: what it lists is exactly what gets removed.
struct ReviewRequest: Identifiable {
    /// The sheet's identity: kept when a Smart Clean review is rebuilt in place (`refreshSmartCleanReview`).
    var id = UUID()
    /// This version of the list (rows are worded once per version, `ReviewContent`).
    let contentID = UUID()
    /// The reports the list was built from (`AppModel.reviewSource`), stamped by `review(_:)`.
    var source: ReviewSource?
    var title: String
    var projects: [CleanupCandidate] = []
    var cacheTargets: [CacheCleanTarget] = []
    var docker: DockerCleanupPlan?
    /// Shown under the list, in grey.
    var note: String
    /// "Remove worktrees + builds": what happens to each picked item (the list is grouped by outcome).
    var removalPlan: WorktreeRemovalPlan?
    /// Smart Clean: the list is grouped by source (Worktrees, Build folders, Caches, Docker) with subtotals.
    var groupsBySource = false

    var dockerBytes: Int64 { docker?.items.reduce(0) { $0 + ($1.estimatedBytes ?? 0) } ?? 0 }
    var bytes: Int64 { projects.reduce(0) { $0 + $1.bytes } + cacheTargets.reduce(0) { $0 + $1.bytes } + dockerBytes }
    var isEmpty: Bool { projects.isEmpty && cacheTargets.isEmpty && (docker?.items.isEmpty ?? true) }
    /// Removes worktree folders: the confirm button is red and names them.
    var removesWorktrees: Bool { projects.contains { $0.action == .removeWorktree } }
    /// Named Docker volumes in this request: deleted for good, there is no backup.
    var namedVolumes: [DockerCleanupItem] { (docker?.items ?? []).filter { $0.action == .removeVolume && !$0.isAnonymousVolume } }
}

extension ReviewRequest {
    /// Smart Clean review lines (in the order of `projects`, `cacheTargets`, Docker items) regrouped as
    /// Worktrees, Build folders, Caches, Docker, each group headed by its count and subtotal.
    func groupedBySource(projectLines: [ReviewLine], cacheLines: [ReviewLine], dockerLines: [ReviewLine]) -> [ReviewLine] {
        let removals = projects.indices.filter { projects[$0].action != .deleteArtifact }
        let builds = projects.indices.filter { projects[$0].action == .deleteArtifact }
        func bytes(_ indices: [Int]) -> Int64 { indices.reduce(0) { $0 + projects[$1].bytes } }
        let groups: [(title: String, bytes: Int64, lines: [ReviewLine])] = [
            (L("Worktrees", "Worktree"), bytes(removals), removals.map { projectLines[$0] }),
            (L("Build folders", "Thư mục build"), bytes(builds), builds.map { projectLines[$0] }),
            (L("Caches", "Cache"), cacheTargets.reduce(0) { $0 + $1.bytes }, cacheLines),
            ("Docker", dockerBytes, dockerLines),
        ]
        return groups.filter { !$0.lines.isEmpty }.flatMap { group in
            group.lines.enumerated().map { index, line in
                ReviewLine(id: line.id, name: line.name, what: line.what, size: line.size,
                           group: index == 0 ? "\(group.title) (\(group.lines.count)) · \(ByteFormat.string(group.bytes))" : nil)
            }
        }
    }
}

/// The reports a review list was built from (`AppModel.reviewSource`).
struct ReviewSource: Equatable {
    var report: Int
    var projects: Int
    var caches: Date?
    var docker: Date?
}

/// The selection on one page, for the bar pinned to the bottom of the window.
struct PageSelection {
    var title: String
    var cleanTitle: String
    var cleanBytes: Int64
    /// Projects: "Remove worktrees + builds · N", N picked worktrees (nil with none picked and on the other pages).
    var removeTitle: String?
    /// Hover hint of the clean button.
    var cleanHelp: String?
}

extension AppModel {
    // MARK: Opening the review

    func review(_ request: ReviewRequest) {
        guard !request.isEmpty, !isCleaning else { return }
        if let refusal = SupportDirectory.destructiveActionsRefusal() {
            activity.post(.refusal(refusal))
            return
        }
        var request = request
        request.source = reviewSource
        reviewRequest = request
    }

    /// Which reports a review list comes from. Observed: reading it re-renders on a new scan, projects
    /// snapshot, cache measurement or Docker report.
    var reviewSource: ReviewSource {
        _ = report  // `reportRevision` itself is not observed
        return ReviewSource(report: reportRevision, projects: projects.key.revision,
                            caches: caches.report?.scannedAt, docker: dockerReport?.scannedAt)
    }

    /// The open review still lists what the current reports say (`false` after a scan finished under it).
    func isCurrent(_ request: ReviewRequest) -> Bool {
        request.source.map { $0 == reviewSource } ?? true
    }

    /// A Smart Clean review whose reports changed while open is rebuilt in place (same sheet), once the
    /// projects snapshot caught up with the new scan; with nothing left, it closes with a notice.
    func refreshSmartCleanReview() {
        guard let current = reviewRequest, current.groupsBySource, !isCurrent(current),
              !isScanning, !isCleaning, projects.key == projectsKey else { return }
        var fresh = smartCleanRequest()
        guard !fresh.isEmpty else {
            reviewRequest = nil
            activity.post(ActivityNotice(style: .success, title: L("Smart Clean: nothing left to clean", "Dọn thông minh: không còn gì để dọn")))
            return
        }
        fresh.id = current.id
        fresh.source = reviewSource
        reviewRequest = fresh
    }

    /// Everything Smart Clean would take now: the projects part from the snapshot (built off the main thread),
    /// Safe caches and Docker from the latest reports.
    var smartCleanPlan: SmartCleanPlan {
        var plan = projects.smartProjects.excluding(folders: settings.excludedFolders)
        plan.cacheTargets = SmartCleanPlanner.safeCacheTargets(caches.report)
        plan.docker = SmartCleanPlanner.dockerPlan(dockerReport)
        return plan
    }

    /// What the Smart Clean buttons show, without building cache targets on every render.
    var smartCleanBytes: Int64 {
        let projectsPart = projects.smartProjects.excluding(folders: settings.excludedFolders)
        return projectsPart.bytes + (caches.report?.safeReclaimableBytes ?? 0) + (SmartCleanPlanner.dockerPlan(dockerReport)?.estimatedBytes ?? 0)
    }

    /// Smart Clean: one review of everything safe enough by the existing rules, grouped by source. When the
    /// projects snapshot is behind (e.g. a low-space notification clicked right after a scan), it waits for
    /// the background build instead of building it on the main thread.
    func reviewSmartClean() {
        guard projects.key != projectsKey else { return review(smartCleanRequest()) }
        refreshProjects()
        Task { [weak self] in
            for _ in 0..<600 {
                guard let self else { return }
                if projects.key == projectsKey { return review(smartCleanRequest()) }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func smartCleanRequest() -> ReviewRequest {
        let plan = smartCleanPlan
        var request = ReviewRequest(
            title: L("Smart Clean · \(ByteFormat.string(plan.bytes))", "Dọn thông minh · \(ByteFormat.string(plan.bytes))"),
            projects: plan.projectCandidates,
            cacheTargets: plan.cacheTargets,
            docker: plan.docker,
            note: L("Only what comes back by itself: caches, unused Docker images and build cache, build folders of projects idle for \(settings.idleDays)+ days without uncommitted changes\(plan.worktrees == nil ? "" : ", and merged worktrees without changes (branches stay)"). Docker containers and volumes are never included.",
                    "Chỉ những gì tự có lại: cache, image và build cache Docker không dùng, thư mục build của dự án không đụng \(settings.idleDays)+ ngày và không có thay đổi chưa commit\(plan.worktrees == nil ? "" : ", và worktree đã merge không có thay đổi (nhánh vẫn giữ)"). Không bao giờ gồm container hay volume Docker.")
        )
        request.groupsBySource = true
        return request
    }

    /// Overview "Safe caches only": only Safe items (safe caches and the Docker build cache).
    func reviewQuickClean() {
        var request = ReviewRequest(
            title: L("Safe items only", "Chỉ mục An toàn"),
            note: L("Only caches that are re-created automatically. Your code, projects and data are not touched.",
                    "Chỉ cache tự tạo lại. Không đụng tới code, dự án hay dữ liệu của bạn.")
        )
        request.cacheTargets = cacheTargets(caches.report?.allSafeIDs ?? [])
        if dockerBuildCacheBytes > 0, let report = dockerReport {
            request.docker = DockerCleanupPlanner.plan(report, selection: DockerCleanupSelection(buildCache: true))
        }
        review(request)
    }

    /// Build folders of the picked worktrees plus build folders picked in repositories without worktrees.
    func reviewProjectBuilds(_ candidates: [CleanupCandidate]? = nil) {
        projectsNow()
        let items = candidates ?? (selectedWorktreeBuilds + selectedRepositoryBuilds)
        let worktrees = Set(items.compactMap(\.workspacePath)).count
        review(ReviewRequest(
            title: L("Clean build folders of \(worktrees) projects", "Dọn thư mục build của \(worktrees) dự án"),
            projects: items,
            note: L("Code, branches and uncommitted changes stay. Build folders come back with the next install or build.",
                    "Code, nhánh và thay đổi chưa commit được giữ nguyên. Thư mục build có lại ở lần cài hoặc build sau.")
        ))
    }

    /// "Remove worktrees + builds" of these worktrees and build folders (the picked ones by default): removable
    /// worktrees are removed (never `--force`), missing ones forgotten, the others only lose their build folders.
    func reviewRemoval(worktrees: [WorktreeInfo]? = nil, builds: [CleanupCandidate]? = nil) {
        projectsNow()
        let plan = removalPlan(worktrees: worktrees ?? selectedWorktrees, builds: builds ?? (worktrees == nil ? selectedRepositoryBuilds : []))
        let removed = plan.removals.count, forgotten = plan.forgotten.count
        var request = ReviewRequest(
            title: removed > 0 ? L("Remove \(removed) worktrees + builds", "Xoá \(removed) worktree + build")
                : forgotten > 0 ? L("Forget \(forgotten) missing worktrees + builds", "Gỡ \(forgotten) worktree đã mất + build")
                : L("Clean build folders", "Dọn thư mục build"),
            projects: plan.candidates,
            note: L("Never uses --force: worktrees with changes, locked ones and the main checkout keep their folder and only lose their build folders. Branches and their commits stay.",
                    "Không bao giờ dùng --force: worktree có thay đổi, đang khoá và worktree chính giữ nguyên thư mục, chỉ dọn build. Nhánh và commit vẫn còn.")
        )
        request.removalPlan = plan
        review(request)
    }

    /// Caches ticked on the Caches page (or one row).
    func reviewCaches(_ ids: [String]? = nil) {
        let targets = cacheTargets(ids ?? caches.selection.sorted())
        review(ReviewRequest(
            title: L("Clean \(targets.count) caches", "Dọn \(targets.count) mục"),
            cacheTargets: targets,
            note: L("“Re-download” items are downloaded or rebuilt the next time they are used.",
                    "Mục “Cần tải lại” sẽ được tải hoặc build lại ở lần dùng sau.")
        ))
    }

    /// Docker parts ticked on the Docker page (or one row).
    func reviewDocker(_ selection: DockerCleanupSelection? = nil) {
        guard let report = dockerReport, report.available else { return }
        let plan = DockerCleanupPlanner.plan(report, selection: selection ?? dockerSelection)
        let onlyVolumes = plan.items.allSatisfy { $0.action == .removeVolume }
        review(ReviewRequest(
            title: L("Clean \(plan.items.count) Docker items", "Dọn \(plan.items.count) mục Docker"),
            docker: plan,
            note: onlyVolumes
                ? L("Docker refuses any volume a container still uses; that one is kept.", "Docker từ chối xoá volume còn container dùng; volume đó được giữ lại.")
                : L("Images are pulled again and the build cache refills when needed. Docker refuses anything still in use.",
                    "Image được tải lại và build cache tự đầy lại khi cần. Docker từ chối xoá thứ còn đang dùng.")
        ))
    }

    private func cacheTargets(_ ids: [String]) -> [CacheCleanTarget] {
        guard let report = caches.report else { return [] }
        let valid = ids.filter { report.entry(id: $0) != nil || report.item(id: $0) != nil }
        return (try? CacheCleaner.targets(ids: valid.sorted(), in: report)) ?? []
    }

    // MARK: Selections per page

    /// Build folders picked on the Projects page that it still shows (repositories without worktrees, loose ones).
    var selectedRepositoryBuilds: [CleanupCandidate] {
        visibleBuilds.filter { selectedPlanPaths.contains($0.path) }
    }

    func pageSelection(_ section: MainSection) -> PageSelection? {
        switch section {
        case .projects:
            let worktrees = selectedWorktrees.count, folders = selectedRepositoryBuilds.count
            guard worktrees + folders > 0 else { return nil }
            var parts: [String] = []
            if worktrees > 0 { parts.append(L("\(worktrees) worktrees", "\(worktrees) worktree")) }
            if folders > 0 { parts.append(L("\(folders) build folders", "\(folders) thư mục build")) }
            let builds = (selectedWorktreeBuilds + selectedRepositoryBuilds).reduce(Int64(0)) { $0 + $1.bytes }
            // "Selected 9 worktrees": the size is on the clean button only.
            return PageSelection(
                title: L("Selected ", "Đã chọn ") + parts.joined(separator: " · "),
                cleanTitle: L("Builds only · \(ByteFormat.string(builds))", "Chỉ dọn build · \(ByteFormat.string(builds))"),
                cleanBytes: builds,
                removeTitle: worktrees > 0 ? L("Remove worktrees + builds · \(worktrees)", "Xoá worktree + build · \(worktrees)") : nil,
                cleanHelp: L("Keeps the worktrees, code and branches", "Giữ worktree, code và nhánh")
            )
        case .caches:
            let targets = caches.selectedTargets
            guard !targets.isEmpty else { return nil }
            let bytes = targets.reduce(Int64(0)) { $0 + $1.bytes }
            return PageSelection(title: L("Selected \(targets.count) items", "Đã chọn \(targets.count) mục"),
                                 cleanTitle: L("Clean \(ByteFormat.string(bytes))", "Dọn \(ByteFormat.string(bytes))"), cleanBytes: bytes)
        case .docker:
            guard let report = dockerReport, report.available, !dockerSelection.isEmpty else { return nil }
            let plan = DockerCleanupPlanner.plan(report, selection: dockerSelection)
            guard !plan.items.isEmpty else { return nil }
            let bytes = plan.items.reduce(Int64(0)) { $0 + ($1.estimatedBytes ?? 0) }
            return PageSelection(title: L("Selected \(plan.items.count) items", "Đã chọn \(plan.items.count) mục"),
                                 cleanTitle: L("Clean \(ByteFormat.string(bytes))", "Dọn \(ByteFormat.string(bytes))"), cleanBytes: bytes)
        case .overview, .rest:
            return nil
        }
    }

    func reviewPage(_ section: MainSection) {
        switch section {
        case .projects: reviewProjectBuilds()
        case .caches: reviewCaches()
        case .docker: reviewDocker()
        case .overview, .rest: break
        }
    }

    func clearSelection(_ section: MainSection) {
        switch section {
        case .projects:
            worktreeSelection.removeAll()
            selectedPlanPaths.removeAll()
        case .caches: caches.selection.removeAll()
        case .docker: dockerSelection = DockerCleanupSelection()
        case .overview, .rest: break
        }
    }

    // MARK: Docker selection as key paths

    var dockerBuildCacheSelected: Bool {
        get { dockerSelection.buildCache }
        set { dockerSelection.buildCache = newValue }
    }

    /// Unused images and stopped containers go together.
    var dockerImagesSelected: Bool {
        get { dockerSelection.images }
        set {
            dockerSelection.images = newValue
            dockerSelection.containers = newValue
        }
    }

    var dockerAnonymousVolumesSelected: Bool {
        get { dockerSelection.anonymousVolumes }
        set { dockerSelection.anonymousVolumes = newValue }
    }

    subscript(dockerVolume name: String) -> Bool {
        get { dockerSelection.volumes.contains(name) }
        set {
            dockerSelection.volumes.removeAll { $0 == name }
            if newValue { dockerSelection.volumes.append(name) }
        }
    }

    // MARK: Navigation

    /// Shows the page an abnormal row belongs to, with the repository expanded when there is one.
    func open(_ item: GrowthFeedItem) {
        switch item.kind {
        case .repository, .worktree, .artifact, .otherProjectFiles:
            showProjects(focus: item.repository?.mainPath ?? item.path.flatMap(repositoryKey(containing:)))
        case .cache:
            selectedSection = item.category == .appData ? .rest : .caches
        case .dockerImage, .dockerVolume, .dockerBuildCache, .dockerContainers, .dockerImages, .otherDocker:
            selectedSection = .docker
        case .app, .otherAppData, .homeFolder, .homeFolderRest, .otherHome, .otherScannedFiles, nil:
            selectedSection = .rest
        }
    }

    /// The Projects page with one repository card expanded and scrolled to.
    func showProjects(focus key: String?) {
        if let key {
            expandedRepositories.insert(key)
            worktreeFocus = key
        }
        selectedSection = .projects
    }

    /// The card a path belongs to: its repository group, else its workspace.
    func repositoryKey(containing path: String) -> String? {
        if let group = repositories.first(where: { $0.worktree(containing: path) != nil }) { return group.id }
        return report?.workspaces.filter { path == $0.path || path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }?.path
    }

    /// The Rest page, exploring the home folder right away.
    func explainTheRest() {
        selectedSection = .rest
        guard !explain.isRunning else { return }
        Task { await explainDiskUsage(priority: .userInitiated) }
    }

    // MARK: Abnormal rows

    /// One row on the Overview and in the menu: an abnormal growth item, or a large unknown source.
    struct AbnormalRow: Identifiable {
        let id: String
        let title: String
        let detail: String
        let delta: Int64
        let item: GrowthFeedItem?
    }

    /// Every shown abnormal item (repository rows included), plus the unknown source when it is large.
    var abnormalRows: [AbnormalRow] {
        let sensitivity = settings.growthSensitivity
        var rows = (growth.visible(at: sensitivity)?.shown ?? []).filter { $0.isAbnormal(at: sensitivity) }.map { item in
            AbnormalRow(id: item.id, title: item.displayTitle, detail: item.abnormalDetail, delta: item.delta, item: item)
        }
        if let unknown = growth.unknownSourceBytes(at: sensitivity) {
            rows.append(AbnormalRow(
                id: GrowthModel.unknownSourceID, title: L("Unknown source", "Không rõ nguồn"),
                detail: L("Free space lost that no scanned item explains", "Dung lượng trống mất mà không mục đã quét nào giải thích"),
                delta: unknown, item: nil
            ))
        }
        return rows.sorted { $0.delta > $1.delta }
    }

    func show(_ row: AbnormalRow) {
        if let item = row.item { open(item) } else { explainTheRest() }
    }

    func ignore(_ row: AbnormalRow) {
        if let item = row.item { growth.acknowledge(item) } else { growth.acknowledgeUnknownSource(row.delta) }
    }
}

extension GrowthFeedItem {
    /// Second line of an abnormal row: why it is flagged, and what it is.
    var abnormalDetail: String {
        if let growth = repository, kind == .repository {
            let builds = growth.children.reduce(Int64(0)) { $0 + $1.delta }
            return growth.worktreesAdded > 0
                ? L("each new worktree has its own build folders · \(ByteFormat.string(builds)) of builds grew",
                    "mỗi worktree có thư mục build riêng · build tăng \(ByteFormat.string(builds))")
                : L("\(growth.children.count) build folders grew", "\(growth.children.count) thư mục build tăng")
        }
        return [reasonText, displayDetail].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: Selection bar

/// Pinned to the bottom of the window on Projects, Caches and Docker: what is ticked and one review.
struct SelectionBar: View {
    @Bindable var model: AppModel
    let section: MainSection
    let selection: PageSelection

    var body: some View {
        HStack(spacing: 8) {
            Text(selection.title).font(Theme.font(13, .semibold)).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(L("Clear", "Bỏ chọn")) { model.clearSelection(section) }
                .buttonStyle(ThemeButtonStyle(kind: .ghost))
            if section == .projects {
                // Projects: builds only, and removing the picked worktrees when there are some.
                Button(selection.cleanTitle) { model.reviewPage(section) }
                    .buttonStyle(ThemeButtonStyle(kind: selection.removeTitle == nil ? .primary : .secondary))
                    .disabled(selection.cleanBytes == 0)
                    .help(selection.cleanHelp ?? "")
                if let removeTitle = selection.removeTitle {
                    Button(removeTitle) { model.reviewRemoval() }
                        .buttonStyle(ThemeButtonStyle(kind: .destructive))
                        .help(L("Deletes the worktree folders; branches stay. Worktrees with changes only lose their builds.",
                                "Xoá thư mục worktree, nhánh vẫn còn. Worktree có thay đổi chỉ bị dọn build."))
                }
            } else {
                Button(selection.cleanTitle) { model.reviewPage(section) }
                    .buttonStyle(ThemeButtonStyle(kind: .primary))
                    .disabled(selection.cleanBytes == 0)
            }
        }
        .disabled(model.isCleaning || model.isScanning)
        .bottomBarSurface()
    }
}

// MARK: Review sheet

/// One row of the review list.
struct ReviewLine: Identifiable {
    let id: String
    let name: String
    let what: String
    let size: String
    /// Title above the first row of a group: an outcome of "Remove worktrees + builds", or a Smart Clean source.
    let group: String?
}

/// What the review sheet shows, worded once when it opens: a list of thousands of rows is not rebuilt on
/// every render (the request is fixed for the sheet's lifetime).
@MainActor
final class ReviewContent {
    private(set) var lines: [ReviewLine] = []
    private(set) var unmergedWarning: String?
    private var resolvedID: UUID?

    func resolve(_ request: ReviewRequest, model: AppModel) -> ReviewContent {
        guard resolvedID != request.contentID else { return self }
        resolvedID = request.contentID
        unmergedWarning = nil
        let worktrees = model.projects.linkedByPath
        lines = request.removalPlan.map { Self.planLines($0, worktrees: worktrees) }
            ?? Self.lines(request, worktrees: worktrees, safeCaches: Set(model.caches.report?.allSafeIDs ?? []))
        let unmerged = request.projects.filter { $0.action == .removeWorktree }.compactMap { worktrees[$0.path] }.filter { !$0.isFinished }
        if !unmerged.isEmpty {
            let names = unmerged.prefix(3).map { "\(($0.path as NSString).lastPathComponent) (\($0.branch ?? "?"))" }.joined(separator: ", ")
                + (unmerged.count > 3 ? L(" and \(unmerged.count - 3) more", " và \(unmerged.count - 3) worktree khác") : "")
            unmergedWarning = L("\(unmerged.count) worktrees have an unmerged branch: \(names). Their commits stay on the branch; only the working folder is deleted.",
                                "\(unmerged.count) worktree có nhánh chưa merge: \(names). Commit vẫn còn trên nhánh, chỉ thư mục làm việc bị xoá.")
        }
        return self
    }

    private static func lines(_ request: ReviewRequest, worktrees: [String: WorktreeInfo], safeCaches: Set<String>) -> [ReviewLine] {
        let projectLines = request.projects.map { candidate -> ReviewLine in
            let owner = URL(fileURLWithPath: candidate.workspacePath ?? candidate.path).lastPathComponent
            let id = "project:" + candidate.path + ":\(candidate.action)"
            switch candidate.action {
            case .removeWorktree:
                let branch = worktrees[candidate.path]?.branch ?? "?"
                return ReviewLine(id: id, name: owner, what: L("git worktree remove · keeps branch \(branch)", "git worktree remove · giữ nhánh \(branch)"),
                                  size: ByteFormat.string(candidate.bytes), group: nil)
            case .pruneWorktrees:
                return ReviewLine(id: id, name: owner, what: "git worktree prune", size: "—", group: nil)
            case .deleteArtifact:
                let name = candidate.kind?.displayName ?? URL(fileURLWithPath: candidate.path).lastPathComponent
                let relative = candidate.workspacePath.map { String(candidate.path.dropFirst($0.count + 1)) } ?? candidate.path.abbreviatingHome
                return ReviewLine(id: id, name: "\(owner): \(name)",
                                  what: relative + (candidate.kind.map { L(" · restore: \($0.restoreHint)", " · khôi phục: \($0.restoreHint)") } ?? ""),
                                  size: ByteFormat.string(candidate.bytes), group: nil)
            }
        }
        let cacheLines = request.cacheTargets.map { target in
            ReviewLine(id: "cache:" + target.id, name: target.title,
                       what: safeCaches.contains(target.id) ? L("Cache · re-created automatically", "Cache · tự tạo lại") : L("Cache · downloaded again when needed", "Cache · tải lại khi cần"),
                       size: ByteFormat.string(target.bytes), group: nil)
        }
        let dockerLines = (request.docker?.items ?? []).map { item -> ReviewLine in
            let what = switch item.action {
            case .pruneBuildCache: L("Build cache · re-created on the next build", "Build cache · tạo lại ở lần build sau")
            case .removeImage: L("Image · pulled again when needed", "Image · tải lại khi cần")
            case .removeContainer: L("Stopped container", "Container đã dừng")
            case .removeVolume: item.isAnonymousVolume ? L("Anonymous volume · scratch data", "Volume ẩn danh · dữ liệu tạm")
                : L("Named volume · deleted for good, no backup", "Volume có tên · xoá vĩnh viễn, không sao lưu")
            }
            return ReviewLine(id: "docker:" + item.id, name: item.label, what: what, size: item.estimatedBytes.map(ByteFormat.string) ?? "—", group: nil)
        }
        guard request.groupsBySource else { return unique(projectLines + cacheLines + dockerLines) }
        return unique(request.groupedBySource(projectLines: projectLines, cacheLines: cacheLines, dockerLines: dockerLines))
    }

    /// "Remove worktrees + builds", grouped by outcome, each item with why it ends that way.
    private static func planLines(_ plan: WorktreeRemovalPlan, worktrees: [String: WorktreeInfo]) -> [ReviewLine] {
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        var lines: [ReviewLine] = []
        func add(_ entries: [WorktreeRemovalPlan.Entry], key: String, title: String, what: (WorktreeRemovalPlan.Entry) -> String, size: (WorktreeRemovalPlan.Entry) -> String) {
            for (index, entry) in entries.enumerated() {
                lines.append(ReviewLine(id: key + ":" + entry.path, name: name(entry.path), what: what(entry), size: size(entry), group: index == 0 ? title : nil))
            }
        }
        let removals = plan.removals, forgotten = plan.forgotten, buildsOnly = plan.buildsOnly
        add(removals, key: "remove", title: L("Remove worktree (\(removals.count)) · \(ByteFormat.string(removals.reduce(0) { $0 + $1.bytes }))",
                                              "Xoá worktree (\(removals.count)) · \(ByteFormat.string(removals.reduce(0) { $0 + $1.bytes }))"),
            what: { L("git worktree remove · keeps branch \(worktrees[$0.path]?.branch ?? "?")", "git worktree remove · giữ nhánh \(worktrees[$0.path]?.branch ?? "?")") },
            size: { ByteFormat.string($0.bytes) })
        add(forgotten, key: "forget", title: L("Forget missing worktrees (\(forgotten.count)) · frees no space", "Gỡ worktree đã mất thư mục (\(forgotten.count)) · không tốn chỗ"),
            what: { _ in L("git worktree prune · the folder is already gone", "git worktree prune · thư mục đã không còn") }, size: { _ in "—" })
        add(buildsOnly, key: "builds", title: L("Builds only (\(buildsOnly.count)) · \(ByteFormat.string(buildsOnly.reduce(0) { $0 + $1.bytes }))",
                                                "Chỉ dọn build (\(buildsOnly.count)) · \(ByteFormat.string(buildsOnly.reduce(0) { $0 + $1.bytes }))"),
            what: { entry in
                guard case .buildsOnly(let reason) = entry.outcome else { return "" }
                let why: String = switch reason {
                case .uncommittedChanges(let count): L("\(count) uncommitted changes", "có \(count) thay đổi chưa commit")
                case .locked: L("locked", "đang khoá")
                case .mainCheckout: L("main worktree", "worktree chính")
                case .notAWorktree: L("build folder, not a worktree", "thư mục build, không phải worktree")
                case .unreachable: L("not reachable now", "hiện không truy cập được")
                case .unknownState: L("git state unknown", "chưa đọc được trạng thái git")
                case .detachedUnmerged: L("detached HEAD with unmerged commits", "HEAD tách rời có commit chưa merge")
                }
                let what = entry.candidates.isEmpty ? L("no build folder to clean", "không có thư mục build để dọn")
                    : entry.candidates.count == 1 ? (entry.candidates[0].kind?.displayName ?? L("1 build folder", "1 thư mục build"))
                    : L("\(entry.candidates.count) build folders", "\(entry.candidates.count) thư mục build")
                return why + " · " + what
            },
            size: { $0.candidates.isEmpty ? "—" : ByteFormat.string($0.bytes) })
        return unique(lines)
    }

    /// Ids stay unique even if a path is listed twice (ForEach needs it).
    private static func unique(_ lines: [ReviewLine]) -> [ReviewLine] {
        var seen: [String: Int] = [:]
        return lines.map { line in
            let count = seen[line.id, default: 0]
            seen[line.id] = count + 1
            return count == 0 ? line : ReviewLine(id: line.id + "#\(count)", name: line.name, what: line.what, size: line.size, group: line.group)
        }
    }
}

/// One confirmation for one request: the title and the buttons always show; warnings (red first) and the
/// list scroll between them, and the sheet never grows past the window.
struct ReviewSheet: View {
    @Bindable var model: AppModel
    let request: ReviewRequest
    @Environment(\.dismiss) private var dismiss
    /// Ignored files beyond build folders in each worktree to remove, read again when the sheet opens
    /// (worktree name → files, nil = git could not tell); nil while reading.
    @State private var ignoredNow: [(name: String, files: [String]?)]?
    @State private var content = ReviewContent()
    @State private var showsVolumes = false

    var body: some View {
        let content = content.resolve(request, model: model)
        ActionSheetLayout(title: request.title, subtitle: subtitle) {
            volumeWarning
            ForEach([content.unmergedWarning].compactMap { $0 } + ignoredWarnings, id: \.self) { warning in
                Text(warning)
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.abnormalText)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.abnormalSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !removedWorktrees.isEmpty, ignoredNow == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("Listing ignored files in the worktrees…", "Đang liệt kê file bị ignore trong worktree…"))
                        .font(Theme.font(13)).foregroundStyle(Theme.mutedForeground)
                }
            }
            LazyVStack(spacing: 0) {
                ForEach(content.lines) { line in
                    ReviewLineRow(line: line, isFirst: line.id == content.lines.first?.id)
                }
            }
            .contentSurface(cornerRadius: 12)
        } footer: {
            let current = model.isCurrent(request)
            VStack(alignment: .leading, spacing: 6) {
                if !current {
                    // A scan (or cache or Docker measurement) finished under the open review.
                    HStack(spacing: 6) {
                        if request.groupsBySource {
                            ProgressView().controlSize(.small)
                            Text(L("New scan results: updating the list…", "Có kết quả quét mới: đang cập nhật danh sách…"))
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text(L("The list changed since this review opened. Close it and open it again.",
                                   "Danh sách đã thay đổi kể từ lúc mở. Đóng và mở lại để xem bản mới."))
                        }
                    }
                    .font(Theme.font(11, .semibold))
                    .foregroundStyle(Theme.abnormalText)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Text(note).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            Button(L("Cancel", "Huỷ")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .secondaryActionStyle()
            Button(confirmTitle, role: .destructive) {
                model.cleanReviewed(projects: request.projects, caches: request.cacheTargets, docker: request.docker)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(ThemeButtonStyle(kind: request.removesWorktrees || !request.namedVolumes.isEmpty ? .destructive : .primary))
            .lineLimit(1)
            // Like the selection bar: nothing is cleaned while a scan is changing what is listed, nor from a
            // list older than the reports.
            .disabled(model.isScanning || model.isCleaning || !model.isCurrent(request))
        }
        // Read again for each version of the list (a Smart Clean review rebuilt in place).
        .task(id: request.contentID) {
            ignoredNow = nil
            await readIgnoredFiles()
        }
        .onChange(of: model.reviewSource) { model.refreshSmartCleanReview() }
        .onChange(of: model.isScanning) { model.refreshSmartCleanReview() }
    }

    /// "214 items · 38.2 GB".
    private var subtitle: String {
        let count = request.projects.count + request.cacheTargets.count + (request.docker?.items.count ?? 0)
        return L("\(count) items · \(ByteFormat.string(request.bytes))", "\(count) mục · \(ByteFormat.string(request.bytes))")
    }

    private var confirmTitle: String {
        if let plan = request.removalPlan {
            let removed = plan.removals.count, forgotten = plan.forgotten.count
            let builds = plan.buildsOnly.contains { !$0.candidates.isEmpty }
            if removed > 0 {
                return builds ? L("Remove \(removed) worktrees + clean builds", "Xoá \(removed) worktree + dọn build") : L("Remove \(removed) worktrees", "Xoá \(removed) worktree")
            }
            if forgotten > 0 {
                return builds ? L("Forget \(forgotten) missing + clean builds", "Gỡ \(forgotten) worktree đã mất + dọn build") : L("Forget \(forgotten) missing worktrees", "Gỡ \(forgotten) worktree đã mất")
            }
        }
        // Smart Clean: a mix of sources, only what comes back by itself.
        if request.groupsBySource {
            return L("Clean \(ByteFormat.string(request.bytes))", "Dọn \(ByteFormat.string(request.bytes))")
        }
        if request.removesWorktrees { return L("Remove \(removedWorktrees.count) worktrees", "Xoá \(removedWorktrees.count) worktree") }
        if !request.namedVolumes.isEmpty {
            return L("Delete for good · \(ByteFormat.string(request.bytes))", "Xoá vĩnh viễn · \(ByteFormat.string(request.bytes))")
        }
        return L("Clean \(ByteFormat.string(request.bytes))", "Dọn \(ByteFormat.string(request.bytes))")
    }

    /// Permanent data loss: one red box above everything else, however many named volumes; with several,
    /// their names and sizes fold out.
    @ViewBuilder
    private var volumeWarning: some View {
        let volumes = request.namedVolumes
        if !volumes.isEmpty {
            let total = volumes.reduce(Int64(0)) { $0 + ($1.estimatedBytes ?? 0) }
            VStack(alignment: .leading, spacing: 8) {
                Label(volumes.count == 1
                      ? L("Permanently deletes the data in volume \(volumes[0].label) (\(volumes[0].estimatedBytes.map(ByteFormat.string) ?? "?")). It cannot be recovered.",
                          "Xoá vĩnh viễn dữ liệu trong volume \(volumes[0].label) (\(volumes[0].estimatedBytes.map(ByteFormat.string) ?? "?")), không khôi phục được.")
                      : L("Permanently deletes the data in \(volumes.count) named volumes (\(ByteFormat.string(total))). It cannot be recovered.",
                          "Xoá vĩnh viễn dữ liệu trong \(volumes.count) volume có tên (\(ByteFormat.string(total))), không khôi phục được."),
                      systemImage: "exclamationmark.octagon.fill")
                    .font(Theme.font(13, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if volumes.count > 1 {
                    Button {
                        showsVolumes.toggle()
                    } label: {
                        Label(showsVolumes ? L("Hide volumes", "Ẩn danh sách volume") : L("Show \(volumes.count) volumes", "Xem \(volumes.count) volume"),
                              systemImage: showsVolumes ? "chevron.down" : "chevron.right")
                            .font(Theme.font(11, .semibold))
                    }
                    .buttonStyle(.plain)
                    if showsVolumes {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(volumes, id: \.id) { volume in
                                HStack {
                                    Text(volume.label).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 8)
                                    Text(volume.estimatedBytes.map(ByteFormat.string) ?? "?").font(Theme.mono(11, .semibold))
                                }
                                .font(Theme.font(11))
                            }
                        }
                        .padding(.leading, 22)
                    }
                }
            }
            .foregroundStyle(Theme.destructive)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.destructiveSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.destructive.opacity(0.45), lineWidth: 1))
        }
    }

    /// Paths of the worktrees this request removes.
    private var removedWorktrees: [String] {
        request.projects.filter { $0.action == .removeWorktree }.map(\.path)
    }

    /// Ignored files read now, not at scan time: files created since are listed too.
    private var ignoredWarnings: [String] {
        guard let ignoredNow else { return [] }
        let unknown = ignoredNow.filter { $0.files == nil }.map(\.name)
        let listed = ignoredNow.compactMap { entry -> String? in
            guard let files = entry.files, !files.isEmpty else { return nil }
            return "\(entry.name): " + files.prefix(4).joined(separator: ", ")
                + (files.count > 4 ? L(" and \(files.count - 4) more", " và \(files.count - 4) mục khác") : "")
        }
        var warnings: [String] = []
        if !listed.isEmpty {
            warnings.append(L("Ignored files deleted with the worktrees (not via the Trash): ", "File bị ignore sẽ bị xoá cùng worktree (không qua Thùng rác): ")
                + listed.prefix(4).joined(separator: "; ") + (listed.count > 4 ? L("; and \(listed.count - 4) more worktrees", "; và \(listed.count - 4) worktree khác") : ""))
        }
        if !unknown.isEmpty {
            let names = unknown.prefix(3).joined(separator: ", ") + (unknown.count > 3 ? L(" and \(unknown.count - 3) more", " và \(unknown.count - 3) worktree khác") : "")
            warnings.append(L("Could not list ignored files (\(names)): everything in the folder will be deleted.",
                              "Không liệt kê được file bị ignore (\(names)): mọi thứ trong thư mục sẽ bị xoá."))
        }
        return warnings
    }

    /// Reads ignored files of the worktrees to remove, off the main thread.
    private func readIgnoredFiles() async {
        let paths = removedWorktrees
        guard !paths.isEmpty else { return }
        let read = await Task.detached(priority: .userInitiated) {
            paths.map { path in ((path as NSString).lastPathComponent, WorktreeGit.ignoredUserFiles(path)) }
        }.value
        ignoredNow = read.map { (name: $0.0, files: $0.1) }
    }

    private var note: String {
        var text = request.note
        if let plan = request.removalPlan {
            text = L("Frees about \(ByteFormat.string(plan.bytes)). ", "Giải phóng khoảng \(ByteFormat.string(plan.bytes)). ") + text
        }
        let movesToTrash = request.projects.contains { $0.action == .deleteArtifact } || !request.cacheTargets.isEmpty
        if model.settings.moveToTrash, movesToTrash {
            text += L(" Moved to the Trash: space returns when you empty it.", " Chuyển vào Thùng rác: chỉ lấy lại chỗ khi dọn Thùng rác.")
        }
        return text
    }
}

/// One review row: name and what happens on the left (truncated, never widening the sheet), size right.
private struct ReviewLineRow: View {
    let line: ReviewLine
    let isFirst: Bool

    var body: some View {
        VStack(spacing: 0) {
            if !isFirst { Rectangle().fill(Theme.glassBorder).frame(height: 1) }
            if let group = line.group {
                // An outcome of "Remove worktrees + builds": its title, count and space.
                SectionHeader(group)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 2)
                    .background(Theme.muted.opacity(0.35))
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.name).font(Theme.font(13, .semibold)).lineLimit(1).truncationMode(.middle)
                    Text(line.what).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).lineLimit(2).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(line.size).font(Theme.mono(12, .semibold)).fixedSize()
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
        }
    }
}
