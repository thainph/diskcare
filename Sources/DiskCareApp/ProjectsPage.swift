import AppKit
import DiskCareCore
import SwiftUI

/// Projects & worktrees: one card per repository, the ones with worktrees first. Worktrees can be picked
/// to clean their builds or be removed; repositories without worktrees show their build folders.
///
/// Everything shown comes from `model.projects`, built off the main thread once per report. The cards are
/// flattened into one lazy stack (header, then one item per row) so only the rows on screen are built,
/// and each row re-renders only when its own selection or cleanup state changes.
struct ProjectsPage: View {
    @Bindable var model: AppModel

    var body: some View {
        ShownValue(read: { model.projects }) { content(projects: $0) }
    }

    private func content(projects: ProjectsSnapshot) -> some View {
        let expanded = model.expandedRepositories
        let openSections = model.expandedWorktreeSections
        return ScrollViewReader { proxy in
            Page(model: model, section: .projects) {
                QuickSelectBar(model: model, projects: projects)
                // A check a repository card already shows with its numbers is not repeated here.
                let cardChecks = Set(projects.repositoryCards.compactMap(\.duplication?.checkID))
                ForEach(model.pageHints(.projects).filter { !cardChecks.contains($0.checkID) }, id: \.checkID) { hint in
                    PreventionHint(model: model, text: hint.text, checkID: hint.checkID, fallbackTitle: hint.fallbackTitle)
                }
                if !projects.hasReport {
                    if model.isScanning {
                        EmptyState(icon: "hourglass", title: L("Scanning your home folder…", "Đang quét thư mục nhà…"))
                    } else {
                        EmptyState(icon: "folder", title: L("Projects appear after the first scan.", "Dự án sẽ hiện sau lần quét đầu tiên."))
                    }
                } else if projects.repositoryCards.isEmpty && projects.buildCards.isEmpty {
                    EmptyState(icon: "checkmark.circle", title: L("Nothing to clean", "Không có gì cần dọn"))
                }
                LazyVStack(spacing: 0) {
                    ForEach(projects.repositoryCards) { card in
                        let isExpanded = expanded.contains(card.id)
                        RepositoryHeader(model: model, card: card, isExpanded: isExpanded)
                            .cardPiece(top: true, bottom: !isExpanded || card.rows.isEmpty)
                            .id(card.id)
                        if isExpanded {
                            // Main checkout, then each section's header and rows (long ones show their first rows).
                            let items = card.listItems(openSections: openSections)
                            ForEach(items) { item in
                                switch item.kind {
                                case .row(let row):
                                    WorktreeRowContainer(model: model, row: row, isLast: item.isLast)
                                case .section(let section):
                                    WorktreeSectionHeader(model: model, section: section, isOpen: openSections.contains(section.id), isLast: item.isLast)
                                case .more(let section, let hidden):
                                    ShowMoreRow(model: model, section: section, hidden: hidden, isLast: item.isLast)
                                }
                            }
                        }
                        CardGap()
                    }
                    ForEach(projects.buildCards) { card in
                        let isExpanded = expanded.contains(card.id)
                        BuildCardHeader(model: model, card: card, isExpanded: isExpanded)
                            .cardPiece(top: true, bottom: !isExpanded || card.rows.isEmpty)
                            .id(card.id)
                        if isExpanded {
                            ForEach(card.rows) { row in
                                BuildFolderRowContainer(model: model, row: row, isLast: row.id == card.rows.last?.id)
                            }
                        }
                        CardGap()
                    }
                }
            }
            .onAppear { scroll(proxy) }
            .onChange(of: model.worktreeFocus) { scroll(proxy) }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let focus = model.worktreeFocus else { return }
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(focus, anchor: .top) }
            model.worktreeFocus = nil
        }
    }
}

/// "Select all", "Select quickly ▾" (all merged, all stale or all removable worktrees), "Select by kind ▾" and
/// "Select stale build folders (4)". Also ⌘A (select all) and Esc (clear) while the page is shown.
private struct QuickSelectBar: View {
    let model: AppModel
    let projects: ProjectsSnapshot
    @Environment(\.isPageVisible) private var isVisible

    var body: some View {
        let idleBuilds = projects.idleBuildPaths
        HStack(spacing: 10) {
            if !projects.allSelectable.isEmpty || !projects.visibleBuilds.isEmpty {
                ProjectsSelectAll(model: model)
            }
            if !projects.allSelectable.isEmpty {
                Menu {
                    Button(L("All merged worktrees (\(projects.mergedSelectable.count))", "Tất cả worktree đã merge (\(projects.mergedSelectable.count))")) {
                        model.quickSelect(projects.mergedSelectable)
                    }
                    .disabled(projects.mergedSelectable.isEmpty)
                    Button(L("All stale worktrees (\(projects.staleSelectable.count))", "Tất cả worktree cũ (\(projects.staleSelectable.count))")) {
                        model.quickSelect(projects.staleSelectable)
                    }
                    .disabled(projects.staleSelectable.isEmpty)
                    Button(L("All removable now (\(projects.removableSelectable.count))", "Tất cả có thể xoá (\(projects.removableSelectable.count))")) {
                        model.quickSelect(projects.removableSelectable)
                    }
                    .disabled(projects.removableSelectable.isEmpty)
                } label: {
                    Label(L("Select quickly", "Chọn nhanh"), systemImage: "checklist")
                }
                .menuStyle(.button)
                .buttonStyle(ThemeButtonStyle(kind: .secondary))
                .fixedSize()
            }
            if !projects.buildKinds.isEmpty {
                Menu {
                    ForEach(projects.buildKinds) { group in
                        Button(L("All \(group.name) (\(group.paths.count) · \(ByteFormat.string(group.bytes)))",
                                 "Tất cả \(group.name) (\(group.paths.count) · \(ByteFormat.string(group.bytes)))")) {
                            model.selectedPlanPaths.formUnion(group.paths)
                        }
                    }
                } label: {
                    Label(L("Select by kind", "Chọn theo loại"), systemImage: "square.stack.3d.up")
                }
                .menuStyle(.button)
                .buttonStyle(ThemeButtonStyle(kind: .secondary))
                .fixedSize()
            }
            if !idleBuilds.isEmpty {
                Button(L("Select stale build folders (\(idleBuilds.count))", "Chọn thư mục build cũ (\(idleBuilds.count))")) {
                    model.selectedPlanPaths.formUnion(idleBuilds)
                }
                .secondaryActionStyle()
                .help(L("Build folders of repositories untouched for \(model.settings.idleDays)+ days",
                        "Thư mục build của kho git không đụng tới hơn \(model.settings.idleDays) ngày"))
            }
        }
        .disabled(model.isCleaning)
        .background {
            // Keyboard shortcuts of the page, only while it is the one shown.
            if isVisible {
                Group {
                    Button("") { model.selectAllWorktreesOnPage() }.keyboardShortcut("a", modifiers: .command)
                    Button("") { model.clearSelection(.projects) }.keyboardShortcut(.escape, modifiers: [])
                }
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
    }
}

/// "Select all" (every worktree that may be picked and every build folder) / "Deselect all", also ⌘A / Esc.
/// Its own view so only it follows the selection.
private struct ProjectsSelectAll: View {
    let model: AppModel

    var body: some View {
        SelectAllButton(isAll: model.allProjectsSelected, select: { model.selectAllWorktreesOnPage() }, deselect: { model.clearSelection(.projects) })
            .help(model.allProjectsSelected ? L("Deselect all (Esc)", "Bỏ chọn tất cả (Esc)") : L("Select all (⌘A)", "Chọn tất cả (⌘A)"))
    }
}

/// Space between two cards of the flattened list.
private struct CardGap: View {
    var body: some View { Color.clear.frame(height: 12) }
}

private extension View {
    /// One piece of a card split into lazy items: the card surface, rounded at the card's top and bottom.
    /// Adjacent pieces' borders form the separator between rows.
    func cardPiece(top: Bool, bottom: Bool) -> some View {
        let radius: CGFloat = 14
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: top ? radius : 0, bottomLeadingRadius: bottom ? radius : 0,
            bottomTrailingRadius: bottom ? radius : 0, topTrailingRadius: top ? radius : 0, style: .continuous
        )
        return glassSurface(shape)
    }
}

// MARK: Card headers

/// A repository with worktrees: header and duplication hint. Growth comes from the feed, read here.
private struct RepositoryHeader: View {
    let model: AppModel
    let card: RepositoryCardData
    let isExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeaderRow(
                model: model, key: card.id, isExpanded: isExpanded, name: card.group.name, chips: card.chips, detail: "",
                total: card.group.totalBytes, buildBytes: card.group.artifactBytes,
                growth: model.isGrowingAbnormally(card.group) ? model.growth(of: card.group) : nil, abnormal: true,
                selectTitle: nil, leading: { RepositoryCheckbox(model: model, card: card) }
            ) {}
            .help(card.detail)
            RepositorySelectionBar(model: model, card: card)
            if let duplication = card.duplication {
                DuplicationHint(model: model, finding: duplication)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
    }
}

/// A card of build folders: header with the stale chip and "Select stale (3)".
private struct BuildCardHeader: View {
    let model: AppModel
    let card: BuildCardData
    let isExpanded: Bool

    var body: some View {
        CardHeaderRow(
            model: model, key: card.id, isExpanded: isExpanded, name: card.name, chips: card.chips, detail: card.detail,
            total: card.total, buildBytes: card.buildBytes,
            growth: card.base.flatMap { model.growth(ofPath: $0) }, abnormal: false,
            selectTitle: card.idle.isEmpty ? nil : L("Select stale builds (\(card.idle.count))", "Chọn build cũ (\(card.idle.count))"),
            leading: { BuildCardCheckbox(model: model, card: card) }
        ) {
            model.selectedPlanPaths.formUnion(card.idle)
            model.expandedRepositories.insert(card.id)
        }
    }
}

/// Chevron, name, chips, path, size ("18 GB total · 3 GB build") with 7-day growth, and the card's "select" button.
private struct CardHeaderRow<Leading: View>: View {
    let model: AppModel
    let key: String
    let isExpanded: Bool
    let name: String
    let chips: [ChipData]
    let detail: String
    let total: Int64
    /// Labels `total` as the whole repository next to its build folders, the number its space-map tile shows.
    let buildBytes: Int64?
    let growth: Int64?
    let abnormal: Bool
    let selectTitle: String?
    /// Before the chevron (the repository checkbox).
    var leading: () -> Leading
    let select: () -> Void

    private func toggle() {
        if isExpanded { model.expandedRepositories.remove(key) } else { model.expandedRepositories.insert(key) }
    }

    var body: some View {
        HStack(spacing: 10) {
            leading()
            Button(action: toggle) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 16, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? L("Hide", "Ẩn") : L("Show", "Hiện"))
            Text(name).font(Theme.font(14, .semibold)).lineLimit(1)
            ForEach(chips, id: \.text) { Chip(text: $0.text, style: $0.style) }
            if !detail.isEmpty {
                Text(detail).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).lineLimit(1).truncationMode(.middle)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 8)
            if let growth, growth != 0 {
                Text(L("\(growth > 0 ? "▲" : "▼") \(ByteFormat.string(abs(growth))) / \(model.growth.days) days",
                       "\(growth > 0 ? "▲" : "▼") \(ByteFormat.string(abs(growth))) / \(model.growth.days) ngày"))
                    .font(Theme.font(11, .semibold)).monospacedDigit()
                    .foregroundStyle(abnormal ? Theme.abnormalText : Theme.mutedForeground)
                    .fixedSize()
            }
            Text(ByteFormat.string(total)).font(Theme.mono(13, .semibold)).frame(minWidth: 72, alignment: .trailing)
            if let buildBytes {
                Text(L("total · \(ByteFormat.string(buildBytes)) build", "tổng · \(ByteFormat.string(buildBytes)) build"))
                    .font(Theme.font(11)).monospacedDigit().foregroundStyle(Theme.mutedForeground)
                    .fixedSize()
            }
            if let selectTitle {
                Button(selectTitle, action: select)
                    .controlSize(.small)
                    .secondaryActionStyle()
                    .disabled(model.isCleaning)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
    }
}

/// "2.9 GB duplicated: 2 identical src-tauri/target between worktrees. Turn on sccache…" with the fix.
private struct DuplicationHint: View {
    let model: AppModel
    let finding: WorktreeDuplicationCheck.Finding

    var body: some View {
        let cargo = finding.checkID == WorktreeDuplicationCheck.Finding.cargoCheckID
        let top = finding.duplicates[0]
        let fact = L("\(ByteFormat.string(finding.duplicateBytes)) duplicated: \(top.copies) identical \(top.relativePath) between worktrees. ",
                     "\(ByteFormat.string(finding.duplicateBytes)) bị nhân bản: \(top.copies) bản \(top.relativePath) giống nhau giữa các worktree. ")
        PreventionHint(
            model: model,
            text: fact + (cargo ? L("Turn on sccache so worktrees share build results.", "Bật sccache để các worktree dùng chung kết quả build.")
                                : L("pnpm lets worktrees share one dependency store.", "Dùng pnpm để các worktree dùng chung kho dependency.")),
            checkID: finding.checkID,
            fallbackTitle: cargo ? L("Turn on sccache", "Bật sccache") : L("How to switch to pnpm", "Hướng dẫn chuyển sang pnpm"),
            okText: fact + (cargo ? L("sccache is on: each worktree still keeps its own target; clean the builds of worktrees you are done with.",
                                      "sccache đã bật: mỗi worktree vẫn giữ target riêng; hãy dọn build của worktree đã xong.")
                                  : L("Clean the builds of worktrees you are done with.", "Hãy dọn build của worktree đã xong."))
        )
    }
}

extension WorktreeDuplicationCheck.Finding {
    static let cargoCheckID = "cargo-build-cache"

    /// The Doctor check that prevents this duplication: sccache for Rust targets, else pnpm.
    var checkID: String { duplicates.contains { $0.kind == .cargoTarget } ? Self.cargoCheckID : "npm-to-pnpm" }
}

// MARK: Picking many worktrees

/// Tri-state checkbox: all, some or none of `paths` ticked.
struct TriStateCheckbox: View {
    enum State { case none, some, all }
    let state: State
    let label: String
    let action: () -> Void

    init(selected: Int, of total: Int, label: String, action: @escaping () -> Void) {
        state = selected == 0 ? .none : (selected >= total ? .all : .some)
        self.label = label
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(state == .none ? Theme.card : Theme.primary)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(state == .none ? Theme.mutedForeground.opacity(0.6) : Theme.primary, lineWidth: 1.2)
                if state != .none {
                    Image(systemName: state == .all ? "checkmark" : "minus")
                        .font(.system(size: 9, weight: .heavy)).foregroundStyle(Theme.primaryForeground)
                }
            }
            .frame(width: 15, height: 15)
            .contentShape(Rectangle().inset(by: -6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(state == .all ? L("all selected", "đã chọn tất cả") : state == .some ? L("some selected", "đã chọn một phần") : L("none selected", "chưa chọn"))
    }
}

/// The repository's checkbox: every worktree that may be picked (never the main or a locked one).
private struct RepositoryCheckbox: View {
    let model: AppModel
    let card: RepositoryCardData

    var body: some View {
        let paths = card.selection.selectable
        if !paths.isEmpty {
            let selected = paths.count(where: model.worktreeSelection.contains)
            TriStateCheckbox(selected: selected, of: paths.count, label: L("Select every worktree of \(card.group.name)", "Chọn mọi worktree của \(card.group.name)")) {
                model.toggleAll(paths)
            }
            .disabled(model.isCleaning)
        } else {
            Color.clear.frame(width: 15, height: 15)
        }
    }
}

/// The build card's checkbox: every build folder of the card (the "Outside repositories" one too).
private struct BuildCardCheckbox: View {
    let model: AppModel
    let card: BuildCardData

    var body: some View {
        let paths = card.rows.map(\.id)
        let selected = paths.count(where: model.selectedPlanPaths.contains)
        TriStateCheckbox(selected: selected, of: paths.count, label: L("Select every build folder of \(card.name)", "Chọn mọi thư mục build của \(card.name)")) {
            if selected == paths.count { model.selectedPlanPaths.subtract(paths) } else { model.selectedPlanPaths.formUnion(paths) }
        }
        .disabled(model.isCleaning || paths.isEmpty)
    }
}

/// Filter chips ("Merged (40)"): one click picks exactly that group, again to untick. The repository has no
/// one-click actions: cleaning goes through the selection bar.
private struct RepositorySelectionBar: View {
    let model: AppModel
    let card: RepositoryCardData

    var body: some View {
        if !card.filterChips.isEmpty {
            let selection = model.worktreeSelection
            let picked = Set(card.selection.selectable.filter(selection.contains))
            // Wraps onto a second line rather than growing wider than the card.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { chips(picked) }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) { chips(picked, range: 0..<min(3, card.filterChips.count)) }
                    HStack(spacing: 6) { chips(picked, range: min(3, card.filterChips.count)..<card.filterChips.count) }
                }
            }
            .disabled(model.isCleaning)
            .padding(.leading, 41).padding(.trailing, 16).padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private func chips(_ picked: Set<String>, range: Range<Int>? = nil) -> some View {
        ForEach(Array(card.filterChips[range ?? 0..<card.filterChips.count])) { chip in
            let selected = chip.paths.count(where: picked.contains)
            FilterChip(title: chip.title, total: chip.paths.count, selected: selected,
                       isExact: selected == chip.paths.count && picked.count == selected) {
                model.selectExactly(chip.paths, in: card)
            }
        }
    }
}

/// "Merged (40)": plain when none of them is picked, soft when some are, filled when it is exactly what is picked.
/// It counts the filter, not the selection: how many are picked is in the selection bar.
private struct FilterChip: View {
    let title: String
    let total: Int
    let selected: Int
    let isExact: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("\(title) (\(total))")
                .font(Theme.font(11, .semibold)).monospacedDigit()
                .lineLimit(1)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .foregroundStyle(isExact ? Theme.primaryForeground : (selected > 0 ? Theme.primary : Theme.foreground))
                .background(isExact ? Theme.primary : (selected > 0 ? Theme.primarySoft : Theme.muted), in: Capsule())
                .overlay(Capsule().strokeBorder(selected > 0 ? Theme.primary.opacity(0.4) : Theme.glassBorder, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(isExact ? L("Click again to untick them", "Bấm lần nữa để bỏ chọn") : L("Select exactly these worktrees", "Chọn đúng các worktree này"))
        .accessibilityValue(L("\(selected) of \(total) selected", "đã chọn \(selected)/\(total)"))
    }
}

/// A section header inside an expanded repository: checkbox, title, count.
private struct WorktreeSectionHeader: View {
    let model: AppModel
    let section: WorktreeSectionData
    let isOpen: Bool
    let isLast: Bool

    var body: some View {
        let selected = section.selectable.count(where: model.worktreeSelection.contains)
        HStack(spacing: 10) {
            if section.selectable.isEmpty {
                Color.clear.frame(width: 15, height: 15)
            } else {
                TriStateCheckbox(selected: selected, of: section.selectable.count, label: L("Select \(section.title)", "Chọn \(section.title)")) {
                    model.toggleAll(section.selectable)
                }
                .disabled(model.isCleaning)
            }
            SectionHeader(section.title)
            Text("\(section.rows.count)").font(Theme.font(11, .semibold)).monospacedDigit().foregroundStyle(Theme.mutedForeground)
            Spacer()
            if section.rows.count > WorktreeSectionData.collapseAbove, isOpen {
                Button(L("Show less", "Thu gọn")) { model.expandedWorktreeSections.remove(section.id) }
                    .buttonStyle(.plain).font(Theme.font(11, .medium)).foregroundStyle(Theme.primary)
            }
        }
        .padding(.vertical, 7)
        .padding(.leading, 41).padding(.trailing, 16)
        .background(Theme.muted.opacity(0.35))
        .cardPiece(top: false, bottom: isLast)
    }
}

/// "Show 77 more" under the first rows of a long section.
private struct ShowMoreRow: View {
    let model: AppModel
    let section: WorktreeSectionData
    let hidden: Int
    let isLast: Bool

    var body: some View {
        Button {
            model.expandedWorktreeSections.insert(section.id)
        } label: {
            Text(L("Show \(hidden) more", "Xem thêm \(hidden)"))
                .font(Theme.font(12, .medium)).foregroundStyle(Theme.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 9).padding(.leading, 66)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cardPiece(top: false, bottom: isLast)
    }
}

/// One item of an expanded repository in the lazy list.
struct ProjectsListItem: Identifiable {
    enum Kind {
        case row(WorktreeRowData)
        case section(WorktreeSectionData)
        case more(WorktreeSectionData, hidden: Int)
    }

    let id: String
    let kind: Kind
    var isLast = false
}

extension RepositoryCardData {
    /// The main checkout, then each section's header and rows; a section of more than
    /// `WorktreeSectionData.collapseAbove` rows shows its first ones and "Show N more" until opened.
    func listItems(openSections: Set<String>) -> [ProjectsListItem] {
        var items: [ProjectsListItem] = []
        if let mainRow { items.append(ProjectsListItem(id: mainRow.listID, kind: .row(mainRow))) }
        for section in sections {
            items.append(ProjectsListItem(id: section.id, kind: .section(section)))
            let collapsed = section.rows.count > WorktreeSectionData.collapseAbove && !openSections.contains(section.id)
            let shown = collapsed ? Array(section.rows.prefix(WorktreeSectionData.collapsedCount)) : section.rows
            items += shown.map { ProjectsListItem(id: $0.listID, kind: .row($0)) }
            if collapsed {
                items.append(ProjectsListItem(id: section.id + "#more", kind: .more(section, hidden: section.rows.count - shown.count)))
            }
        }
        if !items.isEmpty { items[items.count - 1].isLast = true }
        return items
    }
}

// MARK: Rows

/// Reads what changes often (selection, cleanup state) and hands it to the row as values: a
/// checkbox re-renders this container for each row on screen, but only the ticked row's content.
private struct WorktreeRowContainer: View {
    let model: AppModel
    @Environment(\.isPageVisible) private var isVisible
    let row: WorktreeRowData
    let isLast: Bool

    var body: some View {
        WorktreeRow(
            model: model, row: row, isSelected: model.worktreeSelection.contains(row.id),
            cleanupState: isVisible ? model.cleanupState(under: row.cleanupPaths) : nil
        )
        .equatable()
        .cardPiece(top: false, bottom: isLast)
    }
}

/// One checkout: checkbox, name, at most two status chips, "branch · active …" and one size. No buttons:
/// a click anywhere on the row toggles it (the main worktree cannot be picked); the full path is in the tooltip.
private struct WorktreeRow: View, Equatable {
    @Bindable var model: AppModel
    let row: WorktreeRowData
    let isSelected: Bool
    let cleanupState: RowCleanupState?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isSelected == rhs.isSelected
            && lhs.cleanupState == rhs.cleanupState
    }

    /// Not while it is being deleted, or deleted and about to leave the list.
    private var canToggle: Bool { row.isSelectable && cleanupState == nil }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if row.isSelectable {
                Toggle(isOn: $model[worktreeSelected: row.id]) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(!canToggle)
                    .accessibilityLabel(L("Select \(row.name)", "Chọn \(row.name)"))
            } else {
                Color.clear.frame(width: 16, height: 16)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.name).font(Theme.font(13, .medium)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(row.isMain ? Theme.mutedForeground : Theme.foreground)
                    ForEach(row.chips, id: \.text) { Chip(text: $0.text, style: $0.style).fixedSize() }
                }
                Text(row.detail).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let cleanupState { RowCleanupBadge(state: cleanupState) }
            Text(row.sizeText).font(Theme.mono(12)).frame(minWidth: 72, alignment: .trailing)
        }
        .padding(.vertical, 9)
        .padding(.leading, 38).padding(.trailing, 16)
        .background(isSelected ? Theme.primarySoft : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            // Through the key path, so shift-click still picks a range.
            // `isCleaning` is read at click time, not while rendering: no row re-renders when a cleanup starts.
            if canToggle, !model.isCleaning { model[worktreeSelected: row.id] = !isSelected }
        }
        .help(row.help)
    }
}

/// Like `WorktreeRowContainer`, for build folder rows.
private struct BuildFolderRowContainer: View {
    let model: AppModel
    @Environment(\.isPageVisible) private var isVisible
    let row: BuildRowData
    let isLast: Bool

    var body: some View {
        BuildFolderRow(
            model: model, row: row, isSelected: model.selectedPlanPaths.contains(row.id),
            cleanupState: isVisible ? model.cleanupState(under: [row.id]) : nil
        )
        .equatable()
        .cardPiece(top: false, bottom: isLast)
    }
}

/// Checkbox, name, stale chip, where it is and its size; a click anywhere toggles it.
private struct BuildFolderRow: View, Equatable {
    @Bindable var model: AppModel
    let row: BuildRowData
    let isSelected: Bool
    let cleanupState: RowCleanupState?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isSelected == rhs.isSelected
            && lhs.cleanupState == rhs.cleanupState
    }

    private var canToggle: Bool { cleanupState == nil }

    var body: some View {
        HStack(spacing: 12) {
            Toggle(isOn: $model[planSelected: row.id]) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!canToggle)
                .accessibilityLabel(row.name)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.name).font(Theme.font(13, .medium)).lineLimit(1).truncationMode(.middle)
                    if let idle = row.idleChip { Chip(text: idle, style: .stale) }
                }
                Text(row.detail).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let cleanupState { RowCleanupBadge(state: cleanupState) }
            Text(row.sizeText).font(Theme.mono(12)).frame(minWidth: 72, alignment: .trailing)
        }
        .padding(.vertical, 9)
        .padding(.leading, 38).padding(.trailing, 16)
        .background(isSelected ? Theme.primarySoft : .clear)
        .contentShape(Rectangle())
        .onTapGesture {
            if canToggle, !model.isCleaning { model[planSelected: row.id] = !isSelected }
        }
        .help(row.build.path.abbreviatingHome)
    }
}

// MARK: Chips

enum ChipStyle: Hashable {
    case stale, ok, info, muted, warn

    /// Badge tokens: soft fill of the color, text in the color.
    var colors: (background: Color, foreground: Color) {
        switch self {
        case .stale: (Theme.warningSoft, Theme.warning)
        case .ok: (Theme.successSoft, Theme.success)
        case .info: (Theme.primarySoft, Theme.primary)
        case .muted: (Theme.muted, Theme.mutedForeground)
        case .warn: (Theme.destructiveSoft, Theme.destructive)
        }
    }
}

/// Devdy Badge: 10 pt semibold, soft fill, small radius.
struct Chip: View {
    let text: String
    let style: ChipStyle

    var body: some View {
        Text(text)
            .font(Theme.font(10, .semibold))
            .foregroundStyle(style.colors.foreground)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(style.colors.background, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .lineLimit(1)
    }
}

/// "3 days ago" in the interface language.
func relative(_ date: Date) -> String {
    Formatters.relative(date)
}
