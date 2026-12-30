import AppKit
import DiskCareCore
import SwiftUI

/// What one review sheet cleans, fixed when it opens: what it lists is exactly what gets removed.
struct ReviewRequest: Identifiable {
    let id = UUID()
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
    /// Smart Clean review lines (name, what, size, in the order of `projects`, `cacheTargets`, Docker items):
    /// Worktrees, Build folders, Caches, Docker, each group headed by its count and subtotal.
    func groupedBySource(projectLines: [(String, String, String)], cacheLines: [(String, String, String)],
                         dockerLines: [(String, String, String)]) -> [(name: String, what: String, size: String, group: String?)] {
        let removals = projects.indices.filter { projects[$0].action != .deleteArtifact }
        let builds = projects.indices.filter { projects[$0].action == .deleteArtifact }
        func bytes(_ indices: [Int]) -> Int64 { indices.reduce(0) { $0 + projects[$1].bytes } }
        let groups: [(title: String, bytes: Int64, lines: [(String, String, String)])] = [
            (L("Worktrees", "Worktree"), bytes(removals), removals.map { projectLines[$0] }),
            (L("Build folders", "Thư mục build"), bytes(builds), builds.map { projectLines[$0] }),
            (L("Caches", "Cache"), cacheTargets.reduce(0) { $0 + $1.bytes }, cacheLines),
            ("Docker", dockerBytes, dockerLines),
        ]
        return groups.filter { !$0.lines.isEmpty }.flatMap { group in
            group.lines.enumerated().map { index, line in
                (name: line.0, what: line.1, size: line.2,
                 group: index == 0 ? "\(group.title) (\(group.lines.count)) · \(ByteFormat.string(group.bytes))" : nil)
            }
        }
    }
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
            cleanupResult = CleanupResult(cleaned: 0, total: 0, skipped: 0, freedBytes: nil, movedToTrash: false,
                                          failures: [(title: "DiskCare", error: refusal)])
            return
        }
        reviewRequest = request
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

    /// Smart Clean: one review of everything safe enough by the existing rules, grouped by source.
    func reviewSmartClean() {
        projectsNow()
        let plan = smartCleanPlan
        var request = ReviewRequest(
            title: L("Smart Clean · \(ByteFormat.string(plan.bytes))", "Dọn thông minh · \(ByteFormat.string(plan.bytes))"),
            projects: plan.projectCandidates,
            cacheTargets: plan.cacheTargets,
            docker: plan.docker,
            note: L("Only what comes back by itself: caches, unused Docker images and build cache, build folders of projects idle for \(settings.idleDays)+ days without uncommitted changes\(plan.worktrees == nil ? "" : ", and merged worktrees without changes (branches stay)"). Named Docker volumes are never included.",
                    "Chỉ những gì tự có lại: cache, image và build cache Docker không dùng, thư mục build của dự án không đụng \(settings.idleDays)+ ngày và không có thay đổi chưa commit\(plan.worktrees == nil ? "" : ", và worktree đã merge không có thay đổi (nhánh vẫn giữ)"). Không bao giờ gồm volume Docker có tên.")
        )
        request.groupsBySource = true
        review(request)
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

/// One confirmation for one request: the list, warnings, a note, Cancel and the action.
struct ReviewSheet: View {
    @Bindable var model: AppModel
    let request: ReviewRequest
    @Environment(\.dismiss) private var dismiss
    /// Ignored files beyond build folders in each worktree to remove, read again when the sheet opens
    /// (worktree name → files, nil = git could not tell); nil while reading.
    @State private var ignoredNow: [(name: String, files: [String]?)]?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title).font(Theme.font(15, .bold))
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        if index > 0 { Rectangle().fill(Theme.glassBorder).frame(height: 1) }
                        if let group = line.group {
                            // An outcome of "Remove worktrees + builds": its title, count and space.
                            SectionHeader(group)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 2)
                                .background(Theme.muted.opacity(0.35))
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(line.name).font(Theme.font(13, .semibold)).lineLimit(1).truncationMode(.middle)
                                Text(line.what).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).lineLimit(2).truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            Text(line.size).font(Theme.mono(12, .semibold))
                        }
                        .font(Theme.font(13))
                        .padding(.vertical, 8)
                        .padding(.horizontal, 12)
                    }
                }
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: lines.count < 7)
            .contentSurface(cornerRadius: 12)
            ForEach(volumeWarnings, id: \.self) { warning in
                // Permanent data loss: red, above everything else.
                Label(warning, systemImage: "exclamationmark.octagon.fill")
                    .font(Theme.font(13, .semibold))
                    .foregroundStyle(Theme.destructive)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.destructiveSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.destructive.opacity(0.45), lineWidth: 1))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(warnings + ignoredWarnings, id: \.self) { warning in
                Text(warning)
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.abnormalText)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.abnormalSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if removedWorktrees.count > 0, ignoredNow == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("Listing ignored files in the worktrees…", "Đang liệt kê file bị ignore trong worktree…"))
                        .font(Theme.font(13)).foregroundStyle(Theme.mutedForeground)
                }
            }
            Text(note).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L("Cancel", "Huỷ")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .secondaryActionStyle()
                Button(confirmTitle, role: .destructive) {
                    model.cleanReviewed(projects: request.projects, caches: request.cacheTargets, docker: request.docker)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(ThemeButtonStyle(kind: request.removesWorktrees || !request.namedVolumes.isEmpty ? .destructive : .primary))
                // Like the selection bar: nothing is cleaned while a scan is changing what is listed.
                .disabled(model.isScanning || model.isCleaning)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 560)
        .foregroundStyle(Theme.foreground)
        .background(AuroraBackground(drifts: false))
        .task { await readIgnoredFiles() }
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
        if request.groupsBySource {
            return L("Clean \(ByteFormat.string(request.bytes))", "Dọn \(ByteFormat.string(request.bytes))")
        }
        if request.removesWorktrees { return L("Remove \(request.projects.count) worktrees", "Xoá \(request.projects.count) worktree") }
        if !request.namedVolumes.isEmpty {
            return L("Delete for good · \(ByteFormat.string(request.bytes))", "Xoá vĩnh viễn · \(ByteFormat.string(request.bytes))")
        }
        return L("Clean \(ByteFormat.string(request.bytes))", "Dọn \(ByteFormat.string(request.bytes))")
    }

    private var lines: [(name: String, what: String, size: String, group: String?)] {
        if let plan = request.removalPlan { return planLines(plan) }
        let worktrees = model.projects.linkedByPath
        let projectLines = request.projects.map { candidate -> (String, String, String) in
            let owner = URL(fileURLWithPath: candidate.workspacePath ?? candidate.path).lastPathComponent
            switch candidate.action {
            case .removeWorktree:
                let branch = worktrees[candidate.path]?.branch ?? "?"
                return (owner, L("git worktree remove · keeps branch \(branch)", "git worktree remove · giữ nhánh \(branch)"), ByteFormat.string(candidate.bytes))
            case .pruneWorktrees:
                return (owner, "git worktree prune", "—")
            case .deleteArtifact:
                let name = candidate.kind?.displayName ?? URL(fileURLWithPath: candidate.path).lastPathComponent
                let relative = candidate.workspacePath.map { String(candidate.path.dropFirst($0.count + 1)) } ?? candidate.path.abbreviatingHome
                return ("\(owner): \(name)", relative + (candidate.kind.map { L(" · restore: \($0.restoreHint)", " · khôi phục: \($0.restoreHint)") } ?? ""),
                        ByteFormat.string(candidate.bytes))
            }
        }
        let cacheLines = request.cacheTargets.map { target -> (String, String, String) in
            let safe = Set(model.caches.report?.allSafeIDs ?? []).contains(target.id)
            return (target.title, safe ? L("Cache · re-created automatically", "Cache · tự tạo lại") : L("Cache · downloaded again when needed", "Cache · tải lại khi cần"),
                    ByteFormat.string(target.bytes))
        }
        let dockerLines = (request.docker?.items ?? []).map { item -> (String, String, String) in
            let what = switch item.action {
            case .pruneBuildCache: L("Build cache · re-created on the next build", "Build cache · tạo lại ở lần build sau")
            case .removeImage: L("Image · pulled again when needed", "Image · tải lại khi cần")
            case .removeContainer: L("Stopped container", "Container đã dừng")
            case .removeVolume: item.isAnonymousVolume ? L("Anonymous volume · scratch data", "Volume ẩn danh · dữ liệu tạm")
                : L("Named volume · deleted for good, no backup", "Volume có tên · xoá vĩnh viễn, không sao lưu")
            }
            return (item.label, what, item.estimatedBytes.map(ByteFormat.string) ?? "—")
        }
        guard request.groupsBySource else {
            return (projectLines + cacheLines + dockerLines).map { (name: $0.0, what: $0.1, size: $0.2, group: nil) }
        }
        return request.groupedBySource(projectLines: projectLines, cacheLines: cacheLines, dockerLines: dockerLines)
    }

    /// "Remove worktrees + builds", grouped by outcome, each item with why it ends that way.
    private func planLines(_ plan: WorktreeRemovalPlan) -> [(name: String, what: String, size: String, group: String?)] {
        let worktrees = model.projects.linkedByPath
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        var lines: [(name: String, what: String, size: String, group: String?)] = []
        func add(_ entries: [WorktreeRemovalPlan.Entry], title: String, what: (WorktreeRemovalPlan.Entry) -> String, size: (WorktreeRemovalPlan.Entry) -> String) {
            for (index, entry) in entries.enumerated() {
                lines.append((name: name(entry.path), what: what(entry), size: size(entry), group: index == 0 ? title : nil))
            }
        }
        let removals = plan.removals, forgotten = plan.forgotten, buildsOnly = plan.buildsOnly
        add(removals, title: L("Remove worktree (\(removals.count)) · \(ByteFormat.string(removals.reduce(0) { $0 + $1.bytes }))",
                               "Xoá worktree (\(removals.count)) · \(ByteFormat.string(removals.reduce(0) { $0 + $1.bytes }))"),
            what: { L("git worktree remove · keeps branch \(worktrees[$0.path]?.branch ?? "?")", "git worktree remove · giữ nhánh \(worktrees[$0.path]?.branch ?? "?")") },
            size: { ByteFormat.string($0.bytes) })
        add(forgotten, title: L("Forget missing worktrees (\(forgotten.count)) · frees no space", "Gỡ worktree đã mất thư mục (\(forgotten.count)) · không tốn chỗ"),
            what: { _ in L("git worktree prune · the folder is already gone", "git worktree prune · thư mục đã không còn") }, size: { _ in "—" })
        add(buildsOnly, title: L("Builds only (\(buildsOnly.count)) · \(ByteFormat.string(buildsOnly.reduce(0) { $0 + $1.bytes }))",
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
        return lines
    }

    private var warnings: [String] {
        var warnings: [String] = []
        let worktrees = model.projects.linkedByPath
        let removed = request.projects.filter { $0.action == .removeWorktree }.compactMap { worktrees[$0.path] }
        let unmerged = removed.filter { !$0.isFinished }
        if !unmerged.isEmpty {
            let names = unmerged.prefix(3).map { "\(($0.path as NSString).lastPathComponent) (\($0.branch ?? "?"))" }.joined(separator: ", ")
            warnings.append(L("\(unmerged.count) worktrees have an unmerged branch: \(names). Their commits stay on the branch; only the working folder is deleted.",
                              "\(unmerged.count) worktree có nhánh chưa merge: \(names). Commit vẫn còn trên nhánh, chỉ thư mục làm việc bị xoá."))
        }
        return warnings
    }

    /// One red line per named volume: its data is deleted for good.
    private var volumeWarnings: [String] {
        request.namedVolumes.map { item in
            let size = item.estimatedBytes.map(ByteFormat.string) ?? "?"
            return L("Permanently deletes the data in volume \(item.label) (\(size)). It cannot be recovered.",
                     "Xoá vĩnh viễn dữ liệu trong volume \(item.label) (\(size)), không khôi phục được.")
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
            warnings.append(L("Could not list ignored files (\(unknown.joined(separator: ", "))): everything in the folder will be deleted.",
                              "Không liệt kê được file bị ignore (\(unknown.joined(separator: ", "))): mọi thứ trong thư mục sẽ bị xoá."))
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
