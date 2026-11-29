import AppKit
import DiskCareCore
import SwiftUI

/// Projects & worktrees: one card per repository, the ones with worktrees first. Worktrees can be picked
/// to clean their builds or be removed; repositories without worktrees show their build folders.
struct ProjectsPage: View {
    @Bindable var model: AppModel

    var body: some View {
        let groups = model.repositories
        let plain = model.plainRepositories
        let staleCount = groups.reduce(0) { $0 + $1.staleWorktrees(idleDays: model.settings.idleDays).count }
        ScrollViewReader { proxy in
            Page(title: MainSection.projects.title, subtitle: summary(groups, stale: staleCount)) {
                let idleBuilds = model.idleBuildPaths.intersection(model.visibleBuilds.map(\.path))
                if staleCount > 0 || !idleBuilds.isEmpty {
                    HStack(spacing: 10) {
                        if staleCount > 0 {
                            Button(L("Select all stale worktrees (\(staleCount))", "Chọn tất cả worktree cũ (\(staleCount))")) {
                                model.selectAllStaleWorktrees()
                            }
                        }
                        if !idleBuilds.isEmpty {
                            Button(L("Select stale build folders (\(idleBuilds.count))", "Chọn thư mục build cũ (\(idleBuilds.count))")) {
                                model.selectedPlanPaths.formUnion(idleBuilds)
                            }
                            .help(L("Build folders of repositories untouched for \(model.settings.idleDays)+ days",
                                    "Thư mục build của repo không đụng tới hơn \(model.settings.idleDays) ngày"))
                        }
                    }
                    .secondaryActionStyle()
                    .disabled(model.isCleaning)
                }
                ForEach(model.pageHints(.projects), id: \.checkID) { hint in
                    PreventionHint(model: model, text: hint.text, checkID: hint.checkID, fallbackTitle: hint.fallbackTitle)
                }
                if model.report == nil {
                    Card {
                        Label(model.isScanning ? L("Scanning your home folder…", "Đang quét thư mục nhà…") : L("Projects appear after the first scan.", "Dự án sẽ hiện sau lần quét đầu tiên."),
                              systemImage: model.isScanning ? "hourglass" : "folder")
                            .foregroundStyle(.secondary)
                    }
                }
                LazyVStack(spacing: 12) {
                    ForEach(groups) { group in
                        RepositoryCard(model: model, group: group).id(group.id)
                    }
                    ForEach(plain) { repository in
                        PlainRepositoryCard(model: model, repository: repository).id(repository.id)
                    }
                    let loose = model.looseBuilds
                    if !loose.isEmpty { LooseBuildsCard(model: model, builds: loose).id("loose-builds") }
                }
            }
            .onAppear { scroll(proxy) }
            .onChange(of: model.worktreeFocus) { scroll(proxy) }
        }
    }

    /// "67.3 GB · 6 repos with worktrees · 166 worktrees, 29 stale".
    private func summary(_ groups: [RepositoryGroup], stale: Int) -> String {
        var parts: [String] = []
        if let bytes = model.size(of: .projects) { parts.append(ByteFormat.string(bytes)) }
        if !groups.isEmpty {
            let worktrees = groups.reduce(0) { $0 + $1.linkedCount }
            parts.append(L("\(groups.count) repos with worktrees", "\(groups.count) repo có worktree"))
            parts.append(L("\(worktrees) worktrees, \(stale) stale", "\(worktrees) worktree, \(stale) cũ"))
        }
        return parts.joined(separator: " · ")
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let focus = model.worktreeFocus else { return }
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(focus, anchor: .top) }
            model.worktreeFocus = nil
        }
    }
}

// MARK: Repository with worktrees

private struct RepositoryCard: View {
    @Bindable var model: AppModel
    let group: RepositoryGroup

    private var isExpanded: Bool { model.expandedRepositories.contains(group.id) }

    var body: some View {
        let stale = group.staleWorktrees(idleDays: model.settings.idleDays)
        VStack(alignment: .leading, spacing: 0) {
            CardHeaderRow(
                model: model, key: group.id, name: group.name,
                chips: [(L("\(group.linkedCount) worktrees", "\(group.linkedCount) worktree"), .info)]
                    + (stale.isEmpty ? [] : [(L("\(stale.count) stale", "\(stale.count) cũ"), .stale)]),
                detail: L("\(group.mainPath.abbreviatingHome) · build folders \(ByteFormat.string(group.artifactBytes))",
                          "\(group.mainPath.abbreviatingHome) · thư mục build \(ByteFormat.string(group.artifactBytes))"),
                total: group.totalBytes, growth: model.growth(of: group), abnormal: model.isGrowingAbnormally(group),
                selectTitle: stale.isEmpty ? nil : L("Select stale worktrees", "Chọn worktree cũ")
            ) {
                model.selectStaleWorktrees(in: group)
            }
            if let duplication = model.duplication(of: group) {
                DuplicationHint(model: model, finding: duplication)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(sorted) { worktree in
                        Divider()
                        WorktreeRow(model: model, group: group, worktree: worktree)
                    }
                }
            }
        }
        .contentSurface(cornerRadius: 14)
    }

    /// Main checkout first, then stale worktrees, then by size.
    private var sorted: [WorktreeInfo] {
        let idleDays = model.settings.idleDays, now = Date()
        return group.worktrees.sorted { lhs, rhs in
            if lhs.isMain != rhs.isMain { return lhs.isMain }
            let l = lhs.staleness(idleDays: idleDays, now: now).isStale, r = rhs.staleness(idleDays: idleDays, now: now).isStale
            return l != r ? l : lhs.totalBytes > rhs.totalBytes
        }
    }
}

/// Chevron, name, chips, path, size with 7-day growth, and the card's "select" button.
private struct CardHeaderRow: View {
    @Bindable var model: AppModel
    let key: String
    let name: String
    let chips: [(String, ChipStyle)]
    let detail: String
    let total: Int64
    let growth: Int64?
    let abnormal: Bool
    let selectTitle: String?
    let select: () -> Void

    private var isExpanded: Bool { model.expandedRepositories.contains(key) }

    private func toggle() {
        if isExpanded { model.expandedRepositories.remove(key) } else { model.expandedRepositories.insert(key) }
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: toggle) {
                Image(systemName: "chevron.right")
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isExpanded ? L("Hide", "Ẩn") : L("Show", "Hiện"))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(name).fontWeight(.bold).lineLimit(1)
                    ForEach(chips, id: \.0) { Chip(text: $0.0, style: $0.1) }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(ByteFormat.string(total)).fontWeight(.bold).monospacedDigit()
                if let growth, growth != 0 {
                    Text(L("\(signedBytes(growth)) / \(model.growth.days) days", "\(signedBytes(growth)) / \(model.growth.days) ngày"))
                        .font(.caption.weight(abnormal ? .semibold : .regular)).monospacedDigit()
                        .foregroundStyle(abnormal ? Color.orange : .secondary)
                }
            }
            if let selectTitle {
                Button(selectTitle, action: select)
                    .controlSize(.small)
                    .secondaryActionStyle()
                    .disabled(model.isCleaning)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
    }
}

/// "2.9 GB duplicated: 2 identical src-tauri/target between worktrees. Turn on sccache…" with the fix.
private struct DuplicationHint: View {
    let model: AppModel
    let finding: WorktreeDuplicationCheck.Finding

    var body: some View {
        let cargo = finding.duplicates.contains { $0.kind == .cargoTarget }
        let top = finding.duplicates[0]
        let fact = L("\(ByteFormat.string(finding.duplicateBytes)) duplicated: \(top.copies) identical \(top.relativePath) between worktrees. ",
                     "\(ByteFormat.string(finding.duplicateBytes)) bị nhân bản: \(top.copies) bản \(top.relativePath) giống nhau giữa các worktree. ")
        PreventionHint(
            model: model,
            text: fact + (cargo ? L("Turn on sccache so worktrees share build results.", "Bật sccache để các worktree dùng chung kết quả build.")
                                : L("pnpm lets worktrees share one dependency store.", "Dùng pnpm để các worktree dùng chung kho dependency.")),
            checkID: cargo ? "cargo-build-cache" : "npm-to-pnpm",
            fallbackTitle: cargo ? L("Turn on sccache", "Bật sccache") : L("How to switch to pnpm", "Cách chuyển sang pnpm"),
            okText: fact + (cargo ? L("sccache is on: each worktree still keeps its own target; clean the builds of worktrees you are done with.",
                                      "sccache đã bật: mỗi worktree vẫn giữ target riêng; hãy dọn build của worktree đã xong.")
                                  : L("Clean the builds of worktrees you are done with.", "Hãy dọn build của worktree đã xong."))
        )
    }
}

/// One checkout: checkbox, name and chips, branch and activity, why it cannot be removed, sizes and actions.
private struct WorktreeRow: View {
    @Bindable var model: AppModel
    let group: RepositoryGroup
    let worktree: WorktreeInfo

    var body: some View {
        let staleness = worktree.staleness(idleDays: model.settings.idleDays)
        let actions = worktree.isMain ? mainActions : model.worktreeCandidates.manual[worktree.path]
        let selected = model.worktreeSelection.contains(worktree.path)
        HStack(alignment: .center, spacing: 12) {
            if worktree.isMain || model.worktreeCandidates.manual[worktree.path] == nil {
                Color.clear.frame(width: 16, height: 16)
            } else {
                Toggle(isOn: $model[worktreeSelected: worktree.path]) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .accessibilityLabel(L("Select \(name)", "Chọn \(name)"))
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    ForEach(chips(staleness), id: \.0) { Chip(text: $0.0, style: $0.1) }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(worktree.path)
                if let reason = blockerText, !worktree.isMain, !worktree.isPrunable {
                    Text(L("Cannot remove the worktree: \(reason) · its builds can still be cleaned",
                           "Không xoá được worktree: \(reason) · vẫn dọn build được"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(worktree.isPrunable ? "—" : ByteFormat.string(worktree.totalBytes)).fontWeight(.semibold).monospacedDigit()
                Text(L("build \(ByteFormat.string(worktree.artifactBytes))", "build \(ByteFormat.string(worktree.artifactBytes))"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(minWidth: 84, alignment: .trailing)
            // While it is being cleaned the row says so instead of offering actions.
            if let state = model.cleanupState(under: worktree.isMain ? (actions?.artifacts ?? []).map(\.path) : [worktree.path]) {
                RowCleanupBadge(state: state)
            } else {
                HStack(spacing: 6) {
                    Button(L("Clean build", "Dọn build")) { model.reviewProjectBuilds(actions?.artifacts ?? []) }
                        .disabled((actions?.artifacts ?? []).isEmpty)
                        .secondaryActionStyle()
                    removeButton(actions)
                }
                .controlSize(.small)
                .disabled(model.isCleaning || model.isScanning)
            }
        }
        .padding(.vertical, 10)
        .padding(.leading, 52).padding(.trailing, 16)
        .background(selected ? Color.accentColor.opacity(0.08) : (staleness.isStale ? Color.orange.opacity(0.05) : .clear))
    }

    @ViewBuilder
    private func removeButton(_ actions: WorktreeCleanup.ManualActions?) -> some View {
        if worktree.isPrunable {
            let prune = model.worktreeCandidates.prunes.filter { $0.mainRepositoryPath == group.mainPath }
            Button(L("Remove", "Xoá")) { model.reviewPrunes(prune) }
                .tint(.red).secondaryActionStyle()
                .disabled(prune.isEmpty)
                .help(L("git worktree prune: forgets the missing folder", "git worktree prune: bỏ bản ghi của thư mục đã mất"))
        } else {
            Button(L("Remove", "Xoá")) { if let removal = actions?.removal { model.reviewWorktreeRemovals([removal]) } }
                .tint(.red).secondaryActionStyle()
                .disabled(actions?.removal == nil)
                .help(actions?.removal == nil ? (blockerText ?? "") : L("git worktree remove: the branch is kept", "git worktree remove: nhánh được giữ"))
        }
    }

    /// The main checkout's own build folders (not those of worktrees kept inside it); it is never removed.
    private var mainActions: WorktreeCleanup.ManualActions {
        let others = group.linkedWorktrees.map(\.path)
        var actions = WorktreeCleanup.ManualActions()
        actions.artifacts = (model.manualCandidates[worktree.path] ?? []).filter { candidate in
            candidate.action == .deleteArtifact && !others.contains { candidate.path.hasPrefix($0 + "/") }
        }
        return actions
    }

    private var name: String { (worktree.path as NSString).lastPathComponent }

    private var detail: String {
        if worktree.isPrunable { return L("folder is gone · git still keeps its entry", "thư mục không còn · git vẫn giữ bản ghi") }
        let branch = worktree.branch ?? (worktree.isDetached ? L("(detached)", "(tách rời)") : "—")
        let last = worktree.lastActivityAt.map(relative) ?? "—"
        return "\(branch) · " + L("active \(last)", "hoạt động \(last)")
    }

    /// Why removal is not allowed, in the interface language.
    private var blockerText: String? {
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

    private func chips(_ staleness: WorktreeStaleness) -> [(String, ChipStyle)] {
        var chips: [(String, ChipStyle)] = []
        if worktree.isMain { chips.append((L("main worktree", "worktree chính"), .muted)) }
        if staleness.isStale { chips.append((L("stale", "cũ"), .stale)) }
        let state = worktree.branchState
        if worktree.isPrunable {
            chips.append((L("folder missing", "mất thư mục"), .warn))
        } else if state.mergedInto != nil {
            chips.append((L("merged", "đã merge"), .ok))
        } else if state.squashMergedInto != nil {
            chips.append((L("squash-merged", "squash-merge"), .ok))
        } else if !worktree.isMain, worktree.unavailableReason == nil {
            chips.append((L("not merged", "chưa merge"), .info))
        }
        if state.upstreamGone != nil { chips.append((L("remote branch deleted", "nhánh remote đã xoá"), .ok)) }
        if let changes = worktree.uncommittedChanges, changes > 0 {
            chips.append((L("\(changes) uncommitted changes", "\(changes) thay đổi chưa commit"), .warn))
        }
        if worktree.isLocked { chips.append((L("locked", "đã khoá"), .muted)) }
        switch worktree.unavailableReason {
        case "excluded": chips.append((L("excluded by you", "bạn đã loại trừ"), .muted))
        case "unreachable": chips.append((L("missing: drive unplugged?", "không thấy: ổ ngoài chưa cắm?"), .muted))
        case "unreadable": chips.append((L("needs Full Disk Access", "cần Full Disk Access"), .muted))
        default: break
        }
        // Outside the repository's folder (agents' worktree folders, another volume).
        let repositoryFolder = (group.mainPath as NSString).deletingLastPathComponent
        if !worktree.isMain, !worktree.path.hasPrefix(repositoryFolder + "/") {
            chips.append((L("outside the repo: ", "ngoài repo: ") + (worktree.path as NSString).deletingLastPathComponent.abbreviatingHome, .muted))
        }
        return chips
    }
}

// MARK: Repository without worktrees

private struct PlainRepositoryCard: View {
    @Bindable var model: AppModel
    let repository: PlainRepository

    var body: some View {
        BuildFoldersCard(
            model: model, key: repository.id, name: repository.name, base: repository.id, builds: repository.builds,
            detail: L("\(repository.workspace.path.abbreviatingHome) · build folders \(ByteFormat.string(repository.buildBytes))",
                      "\(repository.workspace.path.abbreviatingHome) · thư mục build \(ByteFormat.string(repository.buildBytes))"),
            total: repository.workspace.totals.bytes
        )
    }
}

/// Build folders outside any git repository (a loose node_modules, a project without git).
private struct LooseBuildsCard: View {
    @Bindable var model: AppModel
    let builds: [CleanupCandidate]

    var body: some View {
        let bytes = builds.reduce(Int64(0)) { $0 + $1.bytes }
        BuildFoldersCard(
            model: model, key: "loose-builds", name: L("Outside repositories", "Ngoài repository"), base: nil, builds: builds,
            detail: L("Build folders that belong to no git repository · \(ByteFormat.string(bytes))",
                      "Thư mục build không thuộc kho git nào · \(ByteFormat.string(bytes))"),
            total: bytes
        )
    }
}

/// A card of build folders with checkboxes: idle ones (the cleanup plan) are marked stale and can be
/// picked together.
private struct BuildFoldersCard: View {
    @Bindable var model: AppModel
    let key: String
    let name: String
    /// Rows show paths relative to this folder; nil shows them from home.
    let base: String?
    let builds: [CleanupCandidate]
    let detail: String
    let total: Int64

    var body: some View {
        let idle = model.idleBuildPaths.intersection(builds.map(\.path))
        VStack(alignment: .leading, spacing: 0) {
            CardHeaderRow(
                model: model, key: key, name: name,
                chips: idle.isEmpty ? [] : [(builds.count == idle.count ? L("stale", "cũ") : L("\(idle.count) stale", "\(idle.count) cũ"), .stale)],
                detail: detail, total: total, growth: base.flatMap { model.growth(ofPath: $0) }, abnormal: false,
                selectTitle: idle.isEmpty ? nil : L("Select stale build folders", "Chọn thư mục build cũ")
            ) {
                model.selectedPlanPaths.formUnion(idle)
                model.expandedRepositories.insert(key)
            }
            if model.expandedRepositories.contains(key) {
                VStack(spacing: 0) {
                    ForEach(builds) { build in
                        Divider()
                        BuildFolderRow(model: model, base: base, build: build, isStale: idle.contains(build.path))
                    }
                }
            }
        }
        .contentSurface(cornerRadius: 14)
    }
}

private struct BuildFolderRow: View {
    @Bindable var model: AppModel
    let base: String?
    let build: CleanupCandidate
    let isStale: Bool

    var body: some View {
        let name = base.map { String(build.path.dropFirst($0.count + 1)) } ?? build.path.abbreviatingHome
        HStack(spacing: 12) {
            Toggle(isOn: $model[planSelected: build.path]) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel(name)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    if isStale, let days = build.idleDays { Chip(text: L("idle \(days)d", "\(days) ngày không dùng"), style: .stale) }
                }
                Text([build.kind?.displayName, build.kind.map { L("restore: \($0.restoreHint)", "khôi phục: \($0.restoreHint)") }]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(ByteFormat.string(build.bytes)).fontWeight(.semibold).monospacedDigit()
            if let state = model.cleanupState(under: [build.path]) {
                RowCleanupBadge(state: state)
            } else {
                Button(L("Clean", "Dọn")) { model.reviewProjectBuilds([build]) }
                    .controlSize(.small)
                    .secondaryActionStyle()
                    .disabled(model.isCleaning)
            }
        }
        .padding(.vertical, 10)
        .padding(.leading, 52).padding(.trailing, 16)
        .background(model.selectedPlanPaths.contains(build.path) ? Color.accentColor.opacity(0.08) : (isStale ? Color.orange.opacity(0.05) : .clear))
    }
}

// MARK: Chips

enum ChipStyle {
    case stale, ok, info, muted, warn

    var colors: (background: Color, foreground: Color) {
        switch self {
        case .stale: (Color.orange.opacity(0.15), Color(red: 0.6, green: 0.27, blue: 0.03))
        case .ok: (Color.green.opacity(0.14), Color(red: 0.08, green: 0.33, blue: 0.18))
        case .info: (Color.accentColor.opacity(0.12), Color(red: 0.04, green: 0.29, blue: 0.6))
        case .muted: (Color.secondary.opacity(0.12), Color.primary.opacity(0.8))
        case .warn: (Color.red.opacity(0.12), Color(red: 0.62, green: 0.11, blue: 0.11))
        }
    }
}

struct Chip: View {
    let text: String
    let style: ChipStyle

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(style.colors.foreground)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .background(style.colors.background, in: Capsule())
            .lineLimit(1)
    }
}

/// "3 days ago" in the interface language.
func relative(_ date: Date) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = AppLanguage.resolved.locale
    return formatter.localizedString(for: date, relativeTo: Date())
}
