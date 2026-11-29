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
        return ScrollViewReader { proxy in
            Page(model: model, section: .projects, detail: summary(projects)) {
                SelectStaleButtons(model: model, staleCount: projects.staleWorktreeCount, idleBuilds: projects.idleBuildPaths)
                ForEach(model.pageHints(.projects), id: \.checkID) { hint in
                    PreventionHint(model: model, text: hint.text, checkID: hint.checkID, fallbackTitle: hint.fallbackTitle)
                }
                if !projects.hasReport {
                    Card {
                        Label(model.isScanning ? L("Scanning your home folder…", "Đang quét thư mục nhà…") : L("Projects appear after the first scan.", "Dự án sẽ hiện sau lần quét đầu tiên."),
                              systemImage: model.isScanning ? "hourglass" : "folder")
                            .foregroundStyle(.secondary)
                    }
                }
                LazyVStack(spacing: 0) {
                    ForEach(projects.repositoryCards) { card in
                        let isExpanded = expanded.contains(card.id)
                        RepositoryHeader(model: model, card: card, isExpanded: isExpanded)
                            .cardPiece(top: true, bottom: !isExpanded || card.rows.isEmpty)
                            .id(card.id)
                        if isExpanded {
                            // Not `row.id`: the main checkout's path is also the card's id (scroll target), and two
                            // items with one id in a lazy stack leave one of them blank.
                            ForEach(card.rows, id: \.listID) { row in
                                WorktreeRowContainer(model: model, row: row, isLast: row.id == card.rows.last?.id)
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

    /// "6 repos with worktrees · 166 worktrees, 29 stale" (after the size); nil without worktrees.
    private func summary(_ projects: ProjectsSnapshot) -> String? {
        var parts: [String] = []
        let groups = projects.repositories
        if !groups.isEmpty {
            parts.append(L("\(groups.count) repos with worktrees", "\(groups.count) repo có worktree"))
            parts.append(L("\(projects.linkedWorktrees.count) worktrees, \(projects.staleWorktreeCount) stale",
                           "\(projects.linkedWorktrees.count) worktree, \(projects.staleWorktreeCount) cũ"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let focus = model.worktreeFocus else { return }
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(focus, anchor: .top) }
            model.worktreeFocus = nil
        }
    }
}

/// "Select all stale worktrees (12)" and "Select stale build folders (4)".
private struct SelectStaleButtons: View {
    let model: AppModel
    let staleCount: Int
    let idleBuilds: Set<String>

    var body: some View {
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
        return background(Palette.card, in: shape)
            .overlay(shape.strokeBorder(.separator.opacity(0.5), lineWidth: 0.5))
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
                model: model, key: card.id, isExpanded: isExpanded, name: card.group.name, chips: card.chips, detail: card.detail,
                total: card.group.totalBytes, growth: model.growth(of: card.group), abnormal: model.isGrowingAbnormally(card.group),
                selectTitle: card.hasStale ? L("Select stale worktrees", "Chọn worktree cũ") : nil
            ) {
                model.selectStaleWorktrees(in: card.group)
            }
            if let duplication = card.duplication {
                DuplicationHint(model: model, finding: duplication)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
    }
}

/// A card of build folders: header with the stale chip and "Select stale build folders".
private struct BuildCardHeader: View {
    let model: AppModel
    let card: BuildCardData
    let isExpanded: Bool

    var body: some View {
        CardHeaderRow(
            model: model, key: card.id, isExpanded: isExpanded, name: card.name, chips: card.chips, detail: card.detail, total: card.total,
            growth: card.base.flatMap { model.growth(ofPath: $0) }, abnormal: false,
            selectTitle: card.idle.isEmpty ? nil : L("Select stale build folders", "Chọn thư mục build cũ")
        ) {
            model.selectedPlanPaths.formUnion(card.idle)
            model.expandedRepositories.insert(card.id)
        }
    }
}

/// Chevron, name, chips, path, size with 7-day growth, and the card's "select" button.
private struct CardHeaderRow: View {
    let model: AppModel
    let key: String
    let isExpanded: Bool
    let name: String
    let chips: [ChipData]
    let detail: String
    let total: Int64
    let growth: Int64?
    let abnormal: Bool
    let selectTitle: String?
    let select: () -> Void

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
                    ForEach(chips, id: \.text) { Chip(text: $0.text, style: $0.style) }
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

// MARK: Rows

/// Reads what changes often (selection, cleanup state, busy flags) and hands it to the row as values: a
/// checkbox re-renders this container for each row on screen, but only the ticked row's content. Row
/// actions stay enabled during a scan: the review they open cannot be confirmed until it ends.
private struct WorktreeRowContainer: View {
    let model: AppModel
    @Environment(\.isPageVisible) private var isVisible
    let row: WorktreeRowData
    let isLast: Bool

    var body: some View {
        WorktreeRow(
            model: model, row: row, isSelected: model.worktreeSelection.contains(row.id),
            cleanupState: isVisible ? model.cleanupState(under: row.cleanupPaths) : nil, actionsDisabled: isVisible && model.isCleaning
        )
        .equatable()
        .cardPiece(top: false, bottom: isLast)
    }
}

/// One checkout: checkbox, name and chips, branch and activity, why it cannot be removed, sizes and actions.
private struct WorktreeRow: View, Equatable {
    @Bindable var model: AppModel
    let row: WorktreeRowData
    let isSelected: Bool
    let cleanupState: RowCleanupState?
    let actionsDisabled: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isSelected == rhs.isSelected
            && lhs.cleanupState == rhs.cleanupState && lhs.actionsDisabled == rhs.actionsDisabled
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if row.isSelectable {
                Toggle(isOn: $model[worktreeSelected: row.id]) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    // Being deleted, or deleted and about to leave the list.
                    .disabled(cleanupState != nil)
                    .accessibilityLabel(L("Select \(row.name)", "Chọn \(row.name)"))
            } else {
                Color.clear.frame(width: 16, height: 16)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    ForEach(row.chips, id: \.text) { Chip(text: $0.text, style: $0.style) }
                }
                Text(row.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(row.id)
                if let blocker = row.blockerLine {
                    Text(blocker).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(row.sizeText).fontWeight(.semibold).monospacedDigit()
                Text(row.buildText).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(minWidth: 84, alignment: .trailing)
            // While it is being cleaned the row says so instead of offering actions.
            if let cleanupState {
                RowCleanupBadge(state: cleanupState)
            } else {
                HStack(spacing: 6) {
                    Button(L("Clean build", "Dọn build")) { model.reviewProjectBuilds(row.artifacts) }
                        .disabled(row.artifacts.isEmpty)
                        .secondaryActionStyle()
                    removeButton
                }
                .controlSize(.small)
                .disabled(actionsDisabled)
            }
        }
        .padding(.vertical, 10)
        .padding(.leading, 52).padding(.trailing, 16)
        .background(isSelected ? Color.accentColor.opacity(0.08) : (row.isStale ? Color.orange.opacity(0.05) : .clear))
    }

    @ViewBuilder
    private var removeButton: some View {
        if row.isPrunable {
            Button(L("Remove", "Xoá")) { model.reviewPrunes(row.prunes) }
                .tint(.red).secondaryActionStyle()
                .disabled(row.prunes.isEmpty)
                .help(row.removeHelp)
        } else {
            Button(L("Remove", "Xoá")) { if let removal = row.removal { model.reviewWorktreeRemovals([removal]) } }
                .tint(.red).secondaryActionStyle()
                .disabled(row.removal == nil)
                .help(row.removeHelp)
        }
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
            cleanupState: isVisible ? model.cleanupState(under: [row.id]) : nil, actionsDisabled: isVisible && model.isCleaning
        )
        .equatable()
        .cardPiece(top: false, bottom: isLast)
    }
}

private struct BuildFolderRow: View, Equatable {
    @Bindable var model: AppModel
    let row: BuildRowData
    let isSelected: Bool
    let cleanupState: RowCleanupState?
    let actionsDisabled: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.isSelected == rhs.isSelected
            && lhs.cleanupState == rhs.cleanupState && lhs.actionsDisabled == rhs.actionsDisabled
    }

    var body: some View {
        HStack(spacing: 12) {
            Toggle(isOn: $model[planSelected: row.id]) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(cleanupState != nil)
                .accessibilityLabel(row.name)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    if let idle = row.idleChip { Chip(text: idle, style: .stale) }
                }
                Text(row.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(row.sizeText).fontWeight(.semibold).monospacedDigit()
            if let cleanupState {
                RowCleanupBadge(state: cleanupState)
            } else {
                Button(L("Clean", "Dọn")) { model.reviewProjectBuilds([row.build]) }
                    .controlSize(.small)
                    .secondaryActionStyle()
                    .disabled(actionsDisabled)
            }
        }
        .padding(.vertical, 10)
        .padding(.leading, 52).padding(.trailing, 16)
        .background(isSelected ? Color.accentColor.opacity(0.08) : (row.isStale ? Color.orange.opacity(0.05) : .clear))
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
    Formatters.relative(date)
}
