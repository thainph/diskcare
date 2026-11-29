import DiskCareCore
import SwiftUI

/// Stale-worktree cleanup actions for the review sheet (`WorktreeCleanup`).
struct WorktreeCandidates {
    /// Build folders of stale worktrees (code, branch and changes stay).
    var staleArtifacts: [CleanupCandidate] = []
    /// `git worktree remove` of clean stale worktrees (branch kept).
    var removals: [CleanupCandidate] = []
    /// `git worktree prune` per repository with missing worktree directories.
    var prunes: [CleanupCandidate] = []
    /// Per linked worktree: its build folders and, where nothing would be lost, its removal (picked by hand).
    var manual: [String: WorktreeCleanup.ManualActions] = [:]

    /// Everything the review sheet may be asked for; suggestions first.
    var all: [CleanupCandidate] {
        staleArtifacts + removals + prunes + manual.values.flatMap { $0.artifacts + [$0.removal].compactMap { $0 } }
    }
}

struct WorktreeKey: Equatable {
    let scannedAt: Date
    let idleDays: Int
    let ignored: Set<String>
}

extension AppModel {
    var repositories: [RepositoryGroup] { report?.repositories ?? [] }

    /// Memoized per scan and idle-days setting; ignored projects are left out.
    var worktreeCandidates: WorktreeCandidates {
        guard let report else { return WorktreeCandidates() }
        let key = WorktreeKey(scannedAt: report.scannedAt, idleDays: settings.idleDays, ignored: settings.ignoredProjects)
        if let cached = worktreeCache, cached.key == key { return cached.value }
        let value = WorktreeCandidates(
            staleArtifacts: WorktreeCleanup.staleArtifactCandidates(report, idleDays: key.idleDays, excludedWorkspaces: key.ignored),
            removals: WorktreeCleanup.removalCandidates(report, idleDays: key.idleDays, excludedWorkspaces: key.ignored),
            prunes: WorktreeCleanup.pruneCandidates(report),
            manual: WorktreeCleanup.manualActions(report)
        )
        worktreeCache = (key, value)
        return value
    }

    subscript(worktreeSelected path: String) -> Bool {
        get { worktreeSelection.contains(path) }
        set { if newValue { worktreeSelection.insert(path) } else { worktreeSelection.remove(path) } }
    }

    /// Selected worktrees that still exist in the latest scan.
    var selectedWorktrees: [WorktreeInfo] {
        repositories.flatMap(\.linkedWorktrees).filter { worktreeSelection.contains($0.path) }
    }

    /// Build folders of the selected worktrees.
    var selectedWorktreeBuilds: [CleanupCandidate] {
        selectedWorktrees.flatMap { worktreeCandidates.manual[$0.path]?.artifacts ?? [] }
    }

    /// Removals of the selected worktrees that are allowed.
    var selectedWorktreeRemovals: [CleanupCandidate] {
        selectedWorktrees.compactMap { worktreeCandidates.manual[$0.path]?.removal }
    }

    /// Selects the stale worktrees of one repository (or all) and shows them.
    func selectStaleWorktrees(in group: RepositoryGroup) {
        worktreeSelection.formUnion(group.staleWorktrees(idleDays: settings.idleDays).filter { $0.unavailableReason == nil }.map(\.path))
        expandedRepositories.insert(group.id)
    }

    /// Details › Worktrees with one repository expanded and scrolled to.
    func showWorktrees(of mainPath: String?) {
        if let mainPath {
            expandedRepositories.insert(mainPath)
            worktreeFocus = mainPath
        }
        showDetails(.worktrees)
    }

    func staleArtifacts(in group: RepositoryGroup) -> [CleanupCandidate] {
        worktreeCandidates.staleArtifacts.filter { $0.mainRepositoryPath == group.mainPath }
    }

    func removals(in group: RepositoryGroup) -> [CleanupCandidate] {
        worktreeCandidates.removals.filter { $0.mainRepositoryPath == group.mainPath }
    }

    /// Growth of everything in the repository's checkouts over the feed's period (its repository row, or
    /// its separate artifact rows when it has no group row).
    func growth(of group: RepositoryGroup) -> Int64? {
        guard let feed = growth.feed else { return nil }
        if let row = feed.items.first(where: { $0.id == "repo:" + group.mainPath }) { return row.delta }
        let inside = feed.items.filter { item in
            item.kind == .artifact && item.path.map { path in group.worktrees.contains { path.hasPrefix($0.path + "/") } } == true
        }
        return inside.reduce(0) { $0 + $1.delta }
    }

    /// "Build folders in stale worktrees" for the Overview "Clean up" list (rebuild tier, never preselected).
    /// Paths already in the idle-project rows are left to those.
    var staleWorktreeSuggestion: CleanupSuggestion? {
        let planned = Set(plan.map(\.path))
        let items = worktreeCandidates.staleArtifacts.filter { !planned.contains($0.path) }
        guard !items.isEmpty else { return nil }
        let worktrees = Set(items.compactMap(\.workspacePath)).count
        let repositories = Self.shortList(
            Dictionary(grouping: items) { ($0.mainRepositoryPath ?? "") as NSString }
                .sorted { $0.value.reduce(0) { $0 + $1.bytes } > $1.value.reduce(0) { $0 + $1.bytes } }
                .map { $0.key.lastPathComponent },
            limit: 3
        )
        return CleanupSuggestion(
            id: "stale-worktree-builds", title: L("Builds in \(worktrees) stale worktrees", "Build trong \(worktrees) worktree cũ"),
            detail: L("\(repositories) · merged, gone or idle · code and branches stay", "\(repositories) · đã merge, mất upstream hoặc lâu không dùng · giữ code và nhánh"),
            tier: .rebuild, bytes: items.reduce(0) { $0 + $1.bytes }, projectPaths: items.map(\.path),
            growthIDs: Set(items.map { "artifact:\($0.path)" } + items.compactMap(\.mainRepositoryPath).map { "repo:\($0)" }),
            opensReview: true
        )
    }
}

/// Details › Worktrees: every repository with linked worktrees, what they take, which look finished. Any
/// worktree can be picked: its build folders cleaned, or (when nothing would be lost) the worktree removed.
struct WorktreesTab: View {
    @Bindable var model: AppModel

    var body: some View {
        let groups = model.repositories
        ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let message = model.lastCleanupMessage {
                            StatusBanner(message: message, isError: message.contains(L("Failed", "Lỗi"))) { model.dismissCleanupMessage() }
                        }
                        if groups.isEmpty {
                            Card {
                                Label(model.report?.repositories == nil
                                      ? (model.isScanning ? L("Looking for worktrees…", "Đang tìm worktree…")
                                                          : L("Worktrees appear after the next scan.", "Worktree sẽ hiện sau lần quét tới."))
                                      : L("No repository has linked worktrees.", "Không repository nào có worktree phụ."),
                                      systemImage: model.isScanning ? "hourglass" : "arrow.triangle.branch")
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            summary(groups)
                            ForEach(groups) { group in
                                RepositoryCard(model: model, group: group).id(group.id)
                            }
                        }
                    }
                    .padding(Metrics.pagePadding)
                    .padding(.bottom, model.worktreeSelection.isEmpty ? 0 : 96)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onAppear { scroll(proxy) }
                .onChange(of: model.worktreeFocus) { scroll(proxy) }
            }
            if !model.selectedWorktrees.isEmpty {
                WorktreeSelectionBar(model: model)
                    .padding(.horizontal, Metrics.pagePadding)
                    .padding(.bottom, 18)
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let focus = model.worktreeFocus else { return }
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(focus, anchor: .top) }
            model.worktreeFocus = nil
        }
    }

    private func summary(_ groups: [RepositoryGroup]) -> some View {
        let candidates = model.worktreeCandidates
        let staleWorktrees = Set(candidates.staleArtifacts.compactMap(\.workspacePath)).count
        let staleBytes = candidates.staleArtifacts.reduce(Int64(0)) { $0 + $1.bytes }
        let worktrees = groups.reduce(0) { $0 + $1.linkedCount }
        let total = groups.reduce(Int64(0)) { $0 + $1.totalBytes }
        let build = groups.reduce(Int64(0)) { $0 + $1.linkedArtifactBytes }
        let outside = groups.flatMap(\.linkedWorktrees).count(where: \.isOutsideScanRoots)
        return Card {
            CardHeader(title: L("\(worktrees) worktrees in \(groups.count) repositories", "\(worktrees) worktree trong \(groups.count) repository"),
                       systemImage: "arrow.triangle.branch", caption: ByteFormat.string(total)) { EmptyView() }
            Text(L("Each worktree has its own copy of node_modules, target and .terraform: \(ByteFormat.string(build)) of build folders in linked worktrees. Tick worktrees below to clean their builds or remove them.",
                   "Mỗi worktree có bản riêng của node_modules, target và .terraform: \(ByteFormat.string(build)) thư mục build trong các worktree phụ. Tick các worktree bên dưới để dọn build hoặc xoá chúng."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if outside > 0 {
                Text(L("\(outside) worktrees are outside the home scan (another volume, or an excluded folder); DiskCare measured them separately.",
                       "\(outside) worktree nằm ngoài phạm vi quét thư mục nhà (ổ khác hoặc thư mục đã loại trừ); DiskCare đo riêng chúng."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                if staleBytes > 0 {
                    Button(L("Clean builds of \(staleWorktrees) stale worktrees · \(ByteFormat.string(staleBytes))",
                             "Dọn build của \(staleWorktrees) worktree cũ · \(ByteFormat.string(staleBytes))")) {
                        model.reviewProjects(candidates.staleArtifacts.map(\.path))
                    }
                    .primaryActionStyle()
                }
                if !candidates.prunes.isEmpty {
                    let count = groups.flatMap(\.linkedWorktrees).count(where: \.isPrunable)
                    Button(L("Prune \(count) missing worktrees", "Prune \(count) worktree đã mất thư mục")) {
                        model.reviewProjects(candidates.prunes.map(\.path))
                    }
                    .secondaryActionStyle()
                    .help(L("Forgets worktrees whose folder is gone (never ones on an unplugged drive). Frees no space.",
                            "Bỏ các worktree đã mất thư mục (không đụng tới worktree trên ổ ngoài chưa cắm). Không giải phóng dung lượng."))
                }
                Spacer(minLength: 0)
            }
            .disabled(model.isCleaning || model.isScanning)
            Text(L("Stale: folder gone, idle \(model.settings.idleDays)+ days, or merged / squash-merged / upstream gone and idle \(WorktreeInfo.mergedGraceDays)+ days. Read from local git only. Build folders come back with the next install or build; removing a worktree keeps its branch.",
                   "Cũ: mất thư mục, không dùng \(model.settings.idleDays)+ ngày, hoặc đã merge / squash-merge / mất upstream và không dùng \(WorktreeInfo.mergedGraceDays)+ ngày. Chỉ đọc git cục bộ. Thư mục build sẽ có lại ở lần cài hoặc build sau; xoá worktree vẫn giữ nhánh."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "3 worktrees selected · Clean builds 2.1 GB · Remove 2 worktrees": one review sheet per action.
private struct WorktreeSelectionBar: View {
    @Bindable var model: AppModel

    var body: some View {
        let selected = model.selectedWorktrees
        let builds = model.selectedWorktreeBuilds
        let removals = model.selectedWorktreeRemovals
        let buildBytes = builds.reduce(Int64(0)) { $0 + $1.bytes }
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("\(selected.count) worktrees selected", "Đã chọn \(selected.count) worktree")).font(.headline).monospacedDigit()
                Text(removals.count < selected.count
                     ? L("\(selected.count - removals.count) cannot be removed (see each row); their builds can still be cleaned",
                         "\(selected.count - removals.count) worktree không xoá được (xem từng dòng); vẫn dọn được build")
                     : L("Removing keeps every branch and its commits", "Xoá vẫn giữ mọi nhánh và commit"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("Clear", "Bỏ chọn")) { model.worktreeSelection.removeAll() }
                .buttonStyle(.borderless)
            Button(L("Clean builds · \(ByteFormat.string(buildBytes))", "Dọn build · \(ByteFormat.string(buildBytes))")) {
                model.reviewProjects(builds.map(\.path))
            }
            .secondaryActionStyle()
            .fixedSize()
            .disabled(builds.isEmpty)
            Button(removals.isEmpty ? L("Remove worktrees…", "Xoá worktree…") : L("Remove \(removals.count) worktrees…", "Xoá \(removals.count) worktree…")) {
                model.reviewProjects(removals.map(\.path))
            }
            .primaryActionStyle()
            .fixedSize()
            .disabled(removals.isEmpty)
        }
        .controlSize(.large)
        .disabled(model.isCleaning || model.isScanning)
        .padding(.vertical, 12)
        .padding(.horizontal, 20)
        .glassSurface(cornerRadius: 22)
    }
}

/// One repository: totals, growth, stale count and its actions (also when collapsed); expands to its worktrees.
private struct RepositoryCard: View {
    @Bindable var model: AppModel
    let group: RepositoryGroup

    private var isExpanded: Bool { model.expandedRepositories.contains(group.id) }

    private func toggle() {
        if isExpanded { model.expandedRepositories.remove(group.id) } else { model.expandedRepositories.insert(group.id) }
    }

    var body: some View {
        let idleDays = model.settings.idleDays
        let stale = model.staleArtifacts(in: group)
        let staleWorktrees = Set(stale.compactMap(\.workspacePath)).count
        let staleBytes = stale.reduce(Int64(0)) { $0 + $1.bytes }
        let removals = model.removals(in: group)
        let staleCount = group.staleWorktrees(idleDays: idleDays).count
        Card {
            HStack(alignment: .center, spacing: 12) {
                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isExpanded ? L("Hide worktrees", "Ẩn worktree") : L("Show worktrees", "Hiện worktree"))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(group.name).font(.body.weight(.semibold)).lineLimit(1)
                        Badge(text: L("\(group.linkedCount) worktrees", "\(group.linkedCount) worktree"), color: SpaceSource.projects.color)
                        if staleCount > 0 { Badge(text: L("\(staleCount) stale", "\(staleCount) cũ"), color: .orange) }
                    }
                    Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .lineLimit(1).truncationMode(.middle).help(group.mainPath)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(ByteFormat.string(group.totalBytes)).font(.body.weight(.bold)).monospacedDigit()
                    if let growth = model.growth(of: group), growth != 0 {
                        Text(L("\(signedBytes(growth)) in \(model.growth.days) days", "\(signedBytes(growth)) trong \(model.growth.days) ngày"))
                            .font(.caption).monospacedDigit().foregroundStyle(growth > 0 ? Color.orange : .secondary)
                    }
                }
                RevealInFinderButton(path: group.mainPath)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)
            HStack(spacing: 10) {
                if staleBytes > 0 {
                    Button(L("Clean builds of \(staleWorktrees) stale worktrees · \(ByteFormat.string(staleBytes))",
                             "Dọn build của \(staleWorktrees) worktree cũ · \(ByteFormat.string(staleBytes))")) {
                        model.reviewProjects(stale.map(\.path))
                    }
                    .secondaryActionStyle()
                }
                if !removals.isEmpty {
                    Button(L("Remove \(removals.count) finished worktrees", "Xoá \(removals.count) worktree đã xong")) {
                        model.reviewProjects(removals.map(\.path))
                    }
                    .secondaryActionStyle()
                    .help(L("Merged, squash-merged or upstream gone, clean, no ignored files beyond build folders. git worktree remove (never --force): the branch and its commits stay.",
                            "Đã merge, squash-merge hoặc mất upstream, sạch, không có file bị ignore ngoài thư mục build. git worktree remove (không --force): nhánh và commit được giữ."))
                }
                if staleCount > 0 {
                    Button(L("Select all stale worktrees", "Chọn tất cả worktree cũ")) { model.selectStaleWorktrees(in: group) }
                        .buttonStyle(.link)
                }
                Spacer(minLength: 0)
                Button(isExpanded ? L("Hide worktrees", "Ẩn worktree") : L("Show \(group.linkedCount) worktrees", "Xem \(group.linkedCount) worktree"),
                       action: toggle)
                    .buttonStyle(.link)
            }
            .controlSize(.small)
            .disabled(model.isCleaning || model.isScanning)
            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(sorted(idleDays: idleDays)) { worktree in
                        Divider()
                        WorktreeRow(model: model, worktree: worktree)
                    }
                }
            }
        }
    }

    /// Stale first, then by size.
    private func sorted(idleDays: Int) -> [WorktreeInfo] {
        let now = Date()
        return group.worktrees.sorted { lhs, rhs in
            let l = lhs.staleness(idleDays: idleDays, now: now).isStale, r = rhs.staleness(idleDays: idleDays, now: now).isStale
            return l != r ? l : lhs.totalBytes > rhs.totalBytes
        }
    }

    private var detail: String {
        let build = ByteFormat.string(group.artifactBytes)
        let last = group.lastActivityAt.map(relative) ?? "—"
        return L("\(group.mainPath.abbreviatingHome) · build folders \(build) · active \(last)",
                 "\(group.mainPath.abbreviatingHome) · thư mục build \(build) · hoạt động \(last)")
    }
}

/// One checkout: checkbox, folder, branch, last activity, size, state chips and its actions.
private struct WorktreeRow: View {
    @Bindable var model: AppModel
    let worktree: WorktreeInfo

    var body: some View {
        let staleness = worktree.staleness(idleDays: model.settings.idleDays)
        let actions = model.worktreeCandidates.manual[worktree.path]
        let selectable = !worktree.isMain && actions != nil
        HStack(alignment: .center, spacing: 10) {
            Toggle(isOn: $model[worktreeSelected: worktree.path]) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!selectable)
                .opacity(selectable ? 1 : 0.3)
                .accessibilityLabel(L("Select \((worktree.path as NSString).lastPathComponent)", "Chọn \((worktree.path as NSString).lastPathComponent)"))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text((worktree.path as NSString).lastPathComponent).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    ForEach(chips(staleness), id: \.text) { chip in Badge(text: chip.text, color: chip.color) }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(worktree.path)
            }
            Spacer(minLength: 8)
            if !worktree.isPrunable {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(ByteFormat.string(worktree.totalBytes)).font(.callout.weight(.semibold)).monospacedDigit()
                    if worktree.artifactBytes > 0 {
                        Text(L("build \(ByteFormat.string(worktree.artifactBytes))", "build \(ByteFormat.string(worktree.artifactBytes))"))
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            Menu {
                let builds = actions?.artifacts ?? []
                Button(builds.isEmpty
                       ? L("Clean builds: no build folders", "Dọn build: không có thư mục build")
                       : L("Clean builds (\(ByteFormat.string(actions?.artifactBytes ?? 0)))", "Dọn build (\(ByteFormat.string(actions?.artifactBytes ?? 0)))")) {
                    model.reviewProjects(builds.map(\.path))
                }
                .disabled(builds.isEmpty)
                if let removal = actions?.removal {
                    Button(worktree.isFinished ? L("Remove worktree", "Xoá worktree")
                                               : L("Remove worktree (branch \(worktree.branch ?? "?") not merged, kept)",
                                                   "Xoá worktree (nhánh \(worktree.branch ?? "?") chưa merge, vẫn giữ)")) {
                        model.reviewProjects([removal.path])
                    }
                } else {
                    Button(L("Remove worktree: ", "Xoá worktree: ") + blockerText) {}
                        .disabled(true)
                }
                Divider()
                Button(L("Reveal in Finder", "Hiện trong Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: worktree.path)])
                }
                .disabled(worktree.isPrunable)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(model.isCleaning || model.isScanning)
            .help(L("Clean this worktree's builds or remove it", "Dọn build hoặc xoá worktree này"))
        }
        .padding(.vertical, 8)
        .padding(.leading, 4)
    }

    /// Why removal is not offered, in the interface language.
    private var blockerText: String {
        switch worktree.manualRemovalBlocker {
        case .mainCheckout: L("it is the main checkout", "đang là worktree chính")
        case .unavailable("excluded"): L("in a folder you excluded", "nằm trong thư mục bạn đã loại trừ")
        case .unavailable: L("not reachable now", "hiện không truy cập được")
        case .missing: L("folder missing, prune it instead", "mất thư mục, hãy prune")
        case .locked: L("locked", "đã khoá")
        case .unknownState: L("git state unknown", "chưa đọc được trạng thái git")
        case .uncommittedChanges(let count): L("\(count) uncommitted changes", "có \(count) thay đổi chưa commit")
        case .ignoredUserFiles(let files):
            L("ignored files: ", "có file bị ignore: ") + files.prefix(2).joined(separator: ", ") + (files.count > 2 ? "…" : "")
        case .detachedUnmerged: L("detached HEAD with unmerged commits", "HEAD tách rời có commit chưa merge")
        case nil: ""
        }
    }

    private var detail: String {
        let branch = worktree.branch ?? (worktree.isDetached ? L("detached HEAD", "HEAD tách rời") : "—")
        let last = worktree.lastActivityAt.map(relative) ?? "—"
        return "\(worktree.path.abbreviatingHome) · \(branch) · " + L("active \(last)", "hoạt động \(last)")
    }

    private func chips(_ staleness: WorktreeStaleness) -> [(text: String, color: Color)] {
        var chips: [(String, Color)] = []
        if worktree.isMain { chips.append((L("main", "chính"), .secondary)) }
        if staleness.isStale { chips.append((L("stale", "cũ"), .orange)) }
        for reason in staleness.reasons {
            switch reason {
            case .merged: chips.append((L("merged", "đã merge"), .green))
            case .squashMerged: chips.append((L("squash-merged", "đã squash-merge"), .green))
            case .upstreamGone: chips.append((L("upstream gone", "mất upstream"), .purple))
            case .prunable: chips.append((L("folder missing", "mất thư mục"), .red))
            case .idle(let days): chips.append((L("idle \(days)d", "\(days) ngày không dùng"), .secondary))
            }
        }
        if worktree.isDirty { chips.append((L("uncommitted changes", "có thay đổi chưa commit"), .blue)) }
        if worktree.isLocked { chips.append((L("locked", "bị khoá"), .secondary)) }
        switch worktree.unavailableReason {
        case "excluded": chips.append((L("excluded by you", "bạn đã loại trừ"), .secondary))
        case "unreachable": chips.append((L("missing: drive unplugged?", "không thấy: ổ ngoài chưa cắm?"), .secondary))
        case "unreadable": chips.append((L("needs Full Disk Access", "cần quyền Truy cập toàn bộ ổ đĩa"), .secondary))
        default: break
        }
        if worktree.isBlockedByIgnoredFiles, let files = worktree.ignoredUserFiles {
            let shown = files.prefix(2).joined(separator: ", ") + (files.count > 2 ? "…" : "")
            chips.append((L("kept: ignored files \(shown)", "giữ lại: file bị ignore \(shown)"), .purple))
        }
        if worktree.isOutsideScanRoots { chips.append((L("outside the home scan", "ngoài phạm vi quét"), .secondary)) }
        return chips
    }
}

/// "3 days ago" in the interface language.
private func relative(_ date: Date) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = AppLanguage.resolved.locale
    return formatter.localizedString(for: date, relativeTo: Date())
}
