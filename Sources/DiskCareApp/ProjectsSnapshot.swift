import DiskCareCore
import Foundation

/// What the Projects page and the project cleanup flows derive from one scan report and the settings,
/// built once off the main thread (`AppModel.refreshProjects`) instead of in view bodies: cleanup
/// candidates, the cards in display order and every row's wording.
struct ProjectsSnapshot: Sendable {
    /// What a snapshot was built from. `revision` changes with every new report, including the
    /// cleanup's local patch (which keeps `scannedAt`).
    struct Key: Equatable, Sendable {
        var revision = -1
        var idleDays = 0
        var minimumMB = 0
        var removeMergedWorktrees = false
        var ignored: Set<String> = []
        var language = AppLanguage.english
    }

    var key = Key()
    var hasReport = false
    /// `ScanReport.projectBytes` (walks every workspace path, too slow for the breakdown on every render).
    var projectBytes: Int64 = 0
    /// `stats.bytes` of the same report, so the breakdown never mixes two reports.
    var scannedBytes: Int64 = 0
    /// Suggested cleanup (idle repositories, leftovers).
    var plan: [CleanupCandidate] = []
    /// What can be cleaned by hand in each workspace.
    var manualCandidates: [String: [CleanupCandidate]] = [:]
    var worktreeCandidates = WorktreeCandidates()
    var repositories: [RepositoryGroup] = []
    /// Linked worktrees of every repository, in card order.
    var linkedWorktrees: [WorktreeInfo] = []
    var plainRepositories: [PlainRepository] = []
    /// Build folders outside any git repository.
    var looseBuilds: [CleanupCandidate] = []
    /// Every build folder the page shows a checkbox for (plain repositories and loose ones).
    var visibleBuilds: [CleanupCandidate] = []
    /// Visible build folders the plan suggests: marked stale.
    var idleBuildPaths: Set<String> = []
    var staleWorktreeCount = 0
    /// Quick selections over every repository ("Select quickly" menu).
    var mergedSelectable: [String] = []
    var removableSelectable: [String] = []
    var staleSelectable: [String] = []
    /// Every worktree that may be picked on the page (⌘A).
    var allSelectable: [String] = []
    var duplications: [String: WorktreeDuplicationCheck.Finding] = [:]
    /// Repositories with worktrees, then plain repositories and loose build folders.
    var repositoryCards: [RepositoryCardData] = []
    var buildCards: [BuildCardData] = []

    var linkedByPath: [String: WorktreeInfo] {
        Dictionary(linkedWorktrees.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Thread-safe; reads files (`WorktreeDuplicationCheck`), so never on the main thread except as a fallback.
    static func build(_ report: ScanReport?, key: Key, now: Date = Date()) -> ProjectsSnapshot {
        var snapshot = ProjectsSnapshot(key: key)
        guard let report else { return snapshot }
        snapshot.hasReport = true
        snapshot.projectBytes = report.projectBytes
        snapshot.scannedBytes = report.stats.bytes
        let criteria = CleanupCriteria(
            minimumIdleDays: key.idleDays, minimumBytes: Int64(key.minimumMB) * 1_000_000,
            removeMergedWorktrees: key.removeMergedWorktrees, excludedWorkspaces: key.ignored
        )
        snapshot.plan = CleanupPlanner.plan(report, criteria: criteria, now: now)
        snapshot.manualCandidates = CleanupPlanner.manualCandidates(report, now: now)
        snapshot.worktreeCandidates = WorktreeCandidates(
            staleArtifacts: WorktreeCleanup.staleArtifactCandidates(report, idleDays: key.idleDays, excludedWorkspaces: key.ignored, now: now),
            removals: WorktreeCleanup.removalCandidates(report, idleDays: key.idleDays, excludedWorkspaces: key.ignored, now: now),
            prunes: WorktreeCleanup.pruneCandidates(report),
            manual: WorktreeCleanup.manualActions(report, now: now)
        )
        let groups = report.repositories ?? []
        snapshot.repositories = groups
        snapshot.linkedWorktrees = groups.flatMap(\.linkedWorktrees)
        snapshot.staleWorktreeCount = groups.reduce(0) { $0 + $1.staleWorktrees(idleDays: key.idleDays, now: now).count }
        snapshot.duplications = Dictionary(
            WorktreeDuplicationCheck.findings(in: report).map { ($0.group.mainPath, $0) }, uniquingKeysWith: { first, _ in first }
        )

        let grouped = Set(groups.flatMap { $0.worktrees.map(\.path) })
        snapshot.plainRepositories = report.workspaces.filter { $0.kind == .repository && !grouped.contains($0.path) }
            .compactMap { workspace -> PlainRepository? in
                let builds = (snapshot.manualCandidates[workspace.path] ?? []).filter { $0.action == .deleteArtifact }
                return builds.isEmpty ? nil : PlainRepository(workspace: workspace, builds: builds)
            }
            .sorted { $0.buildBytes > $1.buildBytes }
        snapshot.looseBuilds = CleanupPlanner.looseCandidates(report, now: now)
        snapshot.visibleBuilds = snapshot.plainRepositories.flatMap(\.builds) + snapshot.looseBuilds
        snapshot.idleBuildPaths = Set(snapshot.plan.filter { $0.action == .deleteArtifact }.map(\.path))
            .intersection(snapshot.visibleBuilds.map(\.path))

        snapshot.repositoryCards = groups.map { RepositoryCardData(group: $0, snapshot: snapshot, now: now) }
        for card in snapshot.repositoryCards {
            snapshot.mergedSelectable += card.selection.filters[.merged] ?? []
            snapshot.removableSelectable += card.selection.filters[.removable] ?? []
            snapshot.staleSelectable += card.staleSelectable
            snapshot.allSelectable += card.selection.selectable
        }
        snapshot.buildCards = snapshot.plainRepositories.map { repository in
            BuildCardData(
                id: repository.id, name: repository.name, base: repository.id, builds: repository.builds, idle: snapshot.idleBuildPaths,
                detail: L("\(repository.workspace.path.abbreviatingHome) · build folders \(ByteFormat.string(repository.buildBytes))",
                          "\(repository.workspace.path.abbreviatingHome) · thư mục build \(ByteFormat.string(repository.buildBytes))"),
                total: repository.workspace.totals.bytes
            )
        }
        if !snapshot.looseBuilds.isEmpty {
            let bytes = snapshot.looseBuilds.reduce(Int64(0)) { $0 + $1.bytes }
            snapshot.buildCards.append(BuildCardData(
                id: BuildCardData.looseID, name: L("Outside repositories", "Ngoài repository"), base: nil, builds: snapshot.looseBuilds,
                idle: snapshot.idleBuildPaths,
                detail: L("Build folders that belong to no git repository · \(ByteFormat.string(bytes))",
                          "Thư mục build không thuộc kho git nào · \(ByteFormat.string(bytes))"),
                total: bytes
            ))
        }
        return snapshot
    }
}

/// Stale-worktree cleanup actions for the review sheet (`WorktreeCleanup`).
struct WorktreeCandidates: Sendable {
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

/// A repository without linked worktrees, with its build folders (the Projects page below the worktree repos).
struct PlainRepository: Identifiable, Sendable {
    var id: String { workspace.path }
    let workspace: WorkspaceEntry
    /// Its own build folders (not those of nested repositories), largest first.
    let builds: [CleanupCandidate]

    var buildBytes: Int64 { builds.reduce(0) { $0 + $1.bytes } }
    var name: String { (workspace.path as NSString).lastPathComponent }
}

struct ChipData: Hashable, Sendable {
    let text: String
    let style: ChipStyle
}

// MARK: Cards and rows, worded once per snapshot

/// A repository with linked worktrees: its header and its checkouts (main first, then stale, then by size).
struct RepositoryCardData: Identifiable, Sendable {
    let id: String
    let group: RepositoryGroup
    let chips: [ChipData]
    let detail: String
    /// Stale worktrees "Select stale worktrees" ticks (reachable ones).
    let staleSelectable: [String]
    let hasStale: Bool
    let duplication: WorktreeDuplicationCheck.Finding?
    let rows: [WorktreeRowData]
    /// Filters and sections for picking many worktrees at once.
    let selection: WorktreeSelectionGroups
    /// The main checkout's row, shown above the sections.
    let mainRow: WorktreeRowData?
    /// The linked worktrees by section ("Merged / done", "Not merged", …), non-empty ones in order.
    let sections: [WorktreeSectionData]
    /// Filter chips with something to pick, in order.
    let filterChips: [WorktreeFilterData]
    /// "Clean builds of the whole repository": every checkout's build folders (the main one's own ones too).
    let allBuilds: [CleanupCandidate]
    let allBuildBytes: Int64
    /// "Remove N merged worktrees": the merged ones `git worktree remove` accepts now.
    let mergedRemovals: [CleanupCandidate]

    /// Pickable worktrees in the order the list shows them (sections in order): shift-click ranges.
    var displayOrder: [String] { sections.flatMap(\.selectable) }

    init(group: RepositoryGroup, snapshot: ProjectsSnapshot, now: Date) {
        let idleDays = snapshot.key.idleDays
        let stale = group.staleWorktrees(idleDays: idleDays, now: now)
        id = group.id
        self.group = group
        chips = [ChipData(text: L("\(group.linkedCount) worktrees", "\(group.linkedCount) worktree"), style: .info)]
            + (stale.isEmpty ? [] : [ChipData(text: L("\(stale.count) stale", "\(stale.count) cũ"), style: .stale)])
        detail = L("\(group.mainPath.abbreviatingHome) · build folders \(ByteFormat.string(group.artifactBytes))",
                   "\(group.mainPath.abbreviatingHome) · thư mục build \(ByteFormat.string(group.artifactBytes))")
        staleSelectable = stale.filter { $0.unavailableReason == nil }.map(\.path)
        hasStale = !stale.isEmpty
        duplication = snapshot.duplications[group.mainPath]
        let prunes = snapshot.worktreeCandidates.prunes.filter { $0.mainRepositoryPath == group.mainPath }
        rows = group.worktrees
            .map { ($0, $0.staleness(idleDays: idleDays, now: now).isStale) }
            .sorted { lhs, rhs in
                if lhs.0.isMain != rhs.0.isMain { return lhs.0.isMain }
                return lhs.1 != rhs.1 ? lhs.1 : lhs.0.totalBytes > rhs.0.totalBytes
            }
            .map { WorktreeRowData(worktree: $0.0, isStale: $0.1, group: group, snapshot: snapshot, prunes: prunes, now: now) }

        let allRows = rows
        let byPath = Dictionary(allRows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let groups = WorktreeSelectionGroups(
            group: group, pickable: Set(allRows.filter(\.isSelectable).map(\.id)), removable: Set(allRows.compactMap { $0.removal?.path }),
            idleDays: idleDays, order: allRows.map(\.id), now: now
        )
        selection = groups
        mainRow = allRows.first(where: \.isMain)
        let pickable = Set(groups.selectable)
        sections = WorktreeSelectionGroups.Section.allCases.compactMap { section in
            guard let paths = groups.sections[section], !paths.isEmpty else { return nil }
            return WorktreeSectionData(repository: group.id, section: section, rows: paths.compactMap { byPath[$0] },
                                       selectable: paths.filter(pickable.contains))
        }
        filterChips = WorktreeSelectionGroups.Filter.allCases.compactMap { filter in
            guard let paths = groups.filters[filter], !paths.isEmpty else { return nil }
            return WorktreeFilterData(filter: filter, idleDays: idleDays, paths: paths)
        }
        let builds = allRows.flatMap(\.artifacts)
        allBuilds = builds
        allBuildBytes = builds.reduce(0) { $0 + $1.bytes }
        let merged = Set(groups.filters[.merged] ?? [])
        mergedRemovals = allRows.filter { merged.contains($0.id) }.compactMap(\.removal)
    }
}

/// One section of an expanded repository ("Merged / done", "Not merged", "Uncommitted changes", "Folder missing").
struct WorktreeSectionData: Identifiable, Sendable {
    let id: String
    let section: WorktreeSelectionGroups.Section
    let title: String
    let rows: [WorktreeRowData]
    /// Its worktrees that may be picked (the section checkbox).
    let selectable: [String]

    /// Above this many rows a section starts collapsed, showing `collapsedCount` of them.
    static let collapseAbove = 10
    static let collapsedCount = 5

    init(repository: String, section: WorktreeSelectionGroups.Section, rows: [WorktreeRowData], selectable: [String]) {
        id = repository + "#" + section.rawValue
        self.section = section
        self.rows = rows
        self.selectable = selectable
        title = switch section {
        case .finished: L("Merged / done", "Đã merge / xong")
        case .unmerged: L("Not merged", "Chưa merge")
        case .uncommitted: L("Uncommitted changes", "Có thay đổi chưa commit")
        case .missing: L("Folder missing", "Mất thư mục")
        }
    }
}

/// A quick filter of a repository header: one click picks exactly these worktrees.
struct WorktreeFilterData: Identifiable, Sendable {
    var id: WorktreeSelectionGroups.Filter { filter }
    let filter: WorktreeSelectionGroups.Filter
    let title: String
    let paths: [String]

    init(filter: WorktreeSelectionGroups.Filter, idleDays: Int, paths: [String]) {
        self.filter = filter
        self.paths = paths
        title = switch filter {
        case .merged: L("Merged", "Đã merge")
        case .upstreamGone: L("Remote branch deleted", "Nhánh remote đã xoá")
        case .idle: L("Untouched > \(idleDays) days", "Không đụng > \(idleDays) ngày")
        case .missing: L("Folder missing", "Mất thư mục")
        case .removable: L("Removable", "Có thể xoá")
        }
    }
}

/// One checkout row, with its wording and cleanup actions.
struct WorktreeRowData: Identifiable, Sendable, Equatable {
    let id: String
    /// Identity in the Projects list, distinct from the card's (a main checkout's path is its repository's id).
    var listID: String { "worktree:" + id }
    let name: String
    let detail: String
    /// "Cannot remove the worktree: …" (linked, reachable worktrees that cannot be removed).
    let blockerLine: String?
    let removeHelp: String
    let chips: [ChipData]
    let sizeText: String
    let buildText: String
    let isMain: Bool
    let isPrunable: Bool
    let isStale: Bool
    /// Has a checkbox (a linked worktree DiskCare can act on).
    let isSelectable: Bool
    /// Its build folders ("Clean build"); for the main checkout, its own ones only.
    let artifacts: [CleanupCandidate]
    let removal: CleanupCandidate?
    /// `git worktree prune` of the repository (missing folders).
    let prunes: [CleanupCandidate]
    /// Cleanup progress keys this row follows.
    let cleanupPaths: [String]

    init(worktree: WorktreeInfo, isStale: Bool, group: RepositoryGroup, snapshot: ProjectsSnapshot, prunes: [CleanupCandidate], now: Date) {
        id = worktree.path
        name = (worktree.path as NSString).lastPathComponent
        isMain = worktree.isMain
        isPrunable = worktree.isPrunable
        self.isStale = isStale
        let actions: WorktreeCleanup.ManualActions?
        if worktree.isMain {
            // The main checkout's own build folders (not those of worktrees kept inside it); it is never removed.
            let others = group.linkedWorktrees.map(\.path)
            var own = WorktreeCleanup.ManualActions()
            own.artifacts = (snapshot.manualCandidates[worktree.path] ?? []).filter { candidate in
                candidate.action == .deleteArtifact && !others.contains { candidate.path.hasPrefix($0 + "/") }
            }
            actions = own
        } else {
            actions = snapshot.worktreeCandidates.manual[worktree.path]
        }
        isSelectable = !worktree.isMain && actions != nil
        artifacts = actions?.artifacts ?? []
        removal = actions?.removal
        self.prunes = worktree.isPrunable ? prunes : []
        cleanupPaths = worktree.isMain ? artifacts.map(\.path) : [worktree.path]
        sizeText = worktree.isPrunable ? "—" : ByteFormat.string(worktree.totalBytes)
        buildText = L("build \(ByteFormat.string(worktree.artifactBytes))", "build \(ByteFormat.string(worktree.artifactBytes))")

        if worktree.isPrunable {
            detail = L("folder is gone · git still keeps its entry", "thư mục không còn · git vẫn giữ bản ghi")
        } else {
            let branch = worktree.branch ?? (worktree.isDetached ? L("(detached)", "(tách rời)") : "—")
            let last = worktree.lastActivityAt.map { Formatters.relative($0, to: now) } ?? "—"
            detail = "\(branch) · " + L("active \(last)", "hoạt động \(last)")
        }
        let blocker = Self.blockerText(worktree)
        blockerLine = blocker.flatMap { reason in
            worktree.isMain || worktree.isPrunable ? nil
                : L("Cannot remove the worktree: \(reason) · its builds can still be cleaned", "Không xoá được worktree: \(reason) · vẫn dọn build được")
        }
        removeHelp = worktree.isPrunable
            ? L("git worktree prune: forgets the missing folder", "git worktree prune: bỏ bản ghi của thư mục đã mất")
            : (removal == nil ? (blocker ?? "") : L("git worktree remove: the branch is kept", "git worktree remove: nhánh được giữ"))
        chips = Self.chips(worktree, isStale: isStale, group: group)
    }

    /// Why removal is not allowed, in the interface language.
    private static func blockerText(_ worktree: WorktreeInfo) -> String? {
        switch worktree.manualRemovalBlocker {
        case .mainCheckout, .missing, nil: nil
        case .unavailable("excluded"): L("in a folder you excluded", "nằm trong thư mục bạn đã loại trừ")
        case .unavailable: L("not reachable now", "hiện không truy cập được")
        case .locked: L("locked", "đã khoá")
        case .unknownState: L("git state unknown", "chưa đọc được trạng thái git")
        case .uncommittedChanges(let count): L("\(count) uncommitted changes", "có \(count) thay đổi chưa commit")
        case .detachedUnmerged: L("detached HEAD with unmerged commits", "HEAD tách rời có commit chưa merge")
        }
    }

    private static func chips(_ worktree: WorktreeInfo, isStale: Bool, group: RepositoryGroup) -> [ChipData] {
        var chips: [ChipData] = []
        func add(_ text: String, _ style: ChipStyle) { chips.append(ChipData(text: text, style: style)) }
        if worktree.isMain { add(L("main worktree", "worktree chính"), .muted) }
        if isStale { add(L("stale", "cũ"), .stale) }
        let state = worktree.branchState
        if worktree.isPrunable {
            add(L("folder missing", "mất thư mục"), .warn)
        } else if state.mergedInto != nil {
            add(L("merged", "đã merge"), .ok)
        } else if state.squashMergedInto != nil {
            add(L("squash-merged", "squash-merge"), .ok)
        } else if !worktree.isMain, worktree.unavailableReason == nil {
            add(L("not merged", "chưa merge"), .info)
        }
        if state.upstreamGone != nil { add(L("remote branch deleted", "nhánh remote đã xoá"), .ok) }
        if let changes = worktree.uncommittedChanges, changes > 0 {
            add(L("\(changes) uncommitted changes", "\(changes) thay đổi chưa commit"), .warn)
        }
        if worktree.isLocked { add(L("locked", "đã khoá"), .muted) }
        switch worktree.unavailableReason {
        case "excluded": add(L("excluded by you", "bạn đã loại trừ"), .muted)
        case "unreachable": add(L("missing: drive unplugged?", "không thấy: ổ ngoài chưa cắm?"), .muted)
        case "unreadable": add(L("needs Full Disk Access", "cần Full Disk Access"), .muted)
        default: break
        }
        // Outside the repository's folder (agents' worktree folders, another volume).
        let repositoryFolder = (group.mainPath as NSString).deletingLastPathComponent
        if !worktree.isMain, !worktree.path.hasPrefix(repositoryFolder + "/") {
            add(L("outside the repo: ", "ngoài repo: ") + (worktree.path as NSString).deletingLastPathComponent.abbreviatingHome, .muted)
        }
        return chips
    }
}

/// A card of build folders with checkboxes (a repository without worktrees, or the loose ones).
struct BuildCardData: Identifiable, Sendable {
    static let looseID = "loose-builds"

    let id: String
    let name: String
    /// Rows show paths relative to this folder; nil shows them from home.
    let base: String?
    let chips: [ChipData]
    let detail: String
    let total: Int64
    /// Its idle build folders (the cleanup plan): marked stale, picked together.
    let idle: [String]
    let rows: [BuildRowData]

    init(id: String, name: String, base: String?, builds: [CleanupCandidate], idle allIdle: Set<String>, detail: String, total: Int64) {
        self.id = id
        self.name = name
        self.base = base
        self.detail = detail
        self.total = total
        let idle = builds.map(\.path).filter(allIdle.contains)
        self.idle = idle
        chips = idle.isEmpty ? [] : [ChipData(text: builds.count == idle.count ? L("stale", "cũ") : L("\(idle.count) stale", "\(idle.count) cũ"), style: .stale)]
        rows = builds.map { BuildRowData(build: $0, base: base, isStale: allIdle.contains($0.path)) }
    }
}

struct BuildRowData: Identifiable, Sendable, Equatable {
    var id: String { build.path }
    let build: CleanupCandidate
    let name: String
    let detail: String
    let sizeText: String
    let isStale: Bool
    /// "idle 40d" on stale rows.
    let idleChip: String?

    init(build: CleanupCandidate, base: String?, isStale: Bool) {
        self.build = build
        self.isStale = isStale
        name = base.map { String(build.path.dropFirst($0.count + 1)) } ?? build.path.abbreviatingHome
        detail = [build.kind?.displayName, build.kind.map { L("restore: \($0.restoreHint)", "khôi phục: \($0.restoreHint)") }]
            .compactMap { $0 }.joined(separator: " · ")
        sizeText = ByteFormat.string(build.bytes)
        idleChip = isStale ? build.idleDays.map { L("idle \($0)d", "\($0) ngày không dùng") } : nil
    }
}
