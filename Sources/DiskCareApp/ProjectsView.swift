import AppKit
import DiskCareCore
import SwiftUI

extension ArtifactKind {
    /// Plain-language name shown in the app (the raw value stays the CLI/JSON identifier).
    var displayName: String {
        switch self {
        case .nodeModules: L("Node packages (node_modules)", "Gói Node (node_modules)")
        case .jsFrameworkBuild: L("Framework build (.next / .nuxt)", "Build framework (.next / .nuxt)")
        case .jsToolCache: L("JS tool cache (.turbo…)", "Cache công cụ JS (.turbo…)")
        case .jsBuildOutput: L("Build output (dist / build)", "Output build (dist / build)")
        case .terraform: L("Terraform providers (.terraform)", "Provider Terraform (.terraform)")
        case .terragruntCache: L("Terragrunt cache", "Cache Terragrunt")
        case .cargoTarget: L("Rust build (target)", "Build Rust (target)")
        case .pythonVenv: L("Python virtualenv", "Virtualenv Python")
        case .pythonCache: L("Python bytecode cache", "Cache bytecode Python")
        case .composerVendor: L("PHP packages (vendor)", "Gói PHP (vendor)")
        case .cocoaPods: "CocoaPods (Pods)"
        case .gradle: L("Gradle build", "Build Gradle")
        case .dartTool: L("Dart / Flutter build", "Build Dart / Flutter")
        case .xcodeDerivedData: "Xcode DerivedData"
        case .cleanupLeftover: L("Unfinished DiskCare cleanup", "Lần dọn dở của DiskCare")
        case .gitMetadata: L("Git metadata", "Dữ liệu Git")
        }
    }
}

struct PlanGroup {
    let key: String
    let workspace: WorkspaceEntry?
    let items: [CleanupCandidate]
    var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
}

/// One project: name, state badges and its cleanable folders.
struct PlanGroupView: View {
    let group: PlanGroup
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(URL(fileURLWithPath: group.key).lastPathComponent).font(.body.weight(.semibold))
                badges
                Spacer()
                Text(ByteFormat.string(group.bytes)).font(.body.weight(.semibold)).monospacedDigit()
            }
            Text(group.key.abbreviatingHome).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            ForEach(group.items) { candidate in
                CandidateRow(candidate: candidate, isSelected: binding(candidate.path))
                    .padding(.leading, 4)
            }
        }
    }

    @ViewBuilder
    private var badges: some View {
        let idle = group.items.compactMap(\.idleDays).min()
        Badge(text: idleText(idle), color: .secondary, systemImage: "clock")
        if let workspace = group.workspace {
            if workspace.kind == .worktree { Badge(text: "worktree", color: .indigo) }
            if let git = workspace.git {
                if git.mergedInto != nil { Badge(text: L("merged", "đã merge"), color: .green, systemImage: "checkmark") }
                if git.uncommittedChanges > 0 { Badge(text: L("uncommitted changes", "chưa commit"), color: .orange, systemImage: "pencil") }
            }
        }
    }

    private func binding(_ path: String) -> Binding<Bool> {
        $model[planSelected: path]
    }
}

struct CandidateRow: View {
    let candidate: CleanupCandidate
    @Binding var isSelected: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle(isOn: $isSelected) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            Text(ByteFormat.string(candidate.bytes)).monospacedDigit()
            RevealButton(path: candidate.path)
        }
        .font(.callout)
    }

    private var title: String {
        if candidate.action == .removeWorktree { return L("Whole worktree (git worktree remove)", "Cả worktree (git worktree remove)") }
        return candidate.kind?.displayName ?? URL(fileURLWithPath: candidate.path).lastPathComponent
    }

    private var subtitle: String {
        if candidate.action == .removeWorktree { return L("Clean and merged · branch is kept", "Sạch và đã merge · nhánh được giữ") }
        let relative = URL(fileURLWithPath: candidate.path).lastPathComponent
        return [relative, candidate.kind.map { L("restore: \($0.restoreHint)", "khôi phục: \($0.restoreHint)") }].compactMap { $0 }.joined(separator: " · ")
    }
}

struct RevealButton: View {
    let path: String

    var body: some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } label: {
            Image(systemName: "folder")
        }
        .buttonStyle(.borderless)
        .help(L("Show in Finder: \(path.abbreviatingHome)", "Mở trong Finder: \(path.abbreviatingHome)"))
        .accessibilityLabel(L("Show in Finder", "Mở trong Finder"))
    }
}

/// Every repository and worktree as readable rows, each cleanable by hand: a checkbox, a "Clean…"
/// popover listing its build folders, a context menu, and quick actions for whole groups.
/// Everything goes through the same review sheet as the rest of the page.
struct WorkspacesList: View {
    enum Sort: String, CaseIterable, Identifiable {
        case buildFiles, total, idle, name
        var id: Self { self }
        var title: String {
            switch self {
            case .buildFiles: L("Build files", "File build")
            case .total: L("Total size", "Tổng dung lượng")
            case .idle: L("Longest unused", "Lâu không dùng nhất")
            case .name: L("Name", "Tên")
            }
        }
    }

    let workspaces: [WorkspaceEntry]
    @Bindable var model: AppModel
    @State private var sort = Sort.buildFiles
    @State private var showAll = false
    private let collapsedCount = 20

    var body: some View {
        let rows = sorted
        let suggested = Dictionary(grouping: model.plan.filter { $0.action == .deleteArtifact }) { $0.workspacePath ?? "" }
        VStack(alignment: .leading, spacing: 0) {
            quickActions.padding(.bottom, 12)
            HStack(spacing: 10) {
                Toggle(isOn: $model[allSelected: AppModel.SelectionGroup(cacheIDs: [], projectPaths: artifactPaths(rows))]) {
                    Text(L("\(rows.count) projects", "\(rows.count) dự án")).font(.callout).foregroundStyle(.secondary)
                }
                .toggleStyle(.checkbox)
                .disabled(artifactPaths(rows).isEmpty || model.isCleaning)
                .help(L("Select the build folders of every project shown", "Chọn file build của mọi dự án đang hiển thị"))
                Spacer()
                Picker(L("Sort by", "Sắp xếp theo"), selection: $sort) {
                    ForEach(Sort.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .fixedSize()
            }
            .padding(.bottom, 8)
            if rows.isEmpty {
                Text(L("No projects found.", "Không tìm thấy dự án nào.")).foregroundStyle(.secondary).padding(.vertical, 12)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array((showAll ? rows : Array(rows.prefix(collapsedCount))).enumerated()), id: \.element.id) { index, workspace in
                    if index > 0 { Divider() }
                    WorkspaceRowView(workspace: workspace, suggested: suggested[workspace.path] ?? [],
                                     showsTotal: sort == .total, model: model)
                        .padding(.vertical, 8)
                }
            }
            if rows.count > collapsedCount {
                Button(showAll ? L("Show less", "Thu gọn") : L("Show all \(rows.count) projects", "Hiện tất cả \(rows.count) dự án")) {
                    showAll.toggle()
                }
                .buttonStyle(.link)
                .padding(.top, 8)
            }
        }
    }

    /// One click per group: pick it, then the usual review sheet confirms.
    private var quickActions: some View {
        let idle = model.plan.filter { $0.action == .deleteArtifact }
        let worktrees = mergedWorktrees
        return HStack(spacing: 10) {
            Button {
                model.reviewProjects(idle.map(\.path))
            } label: {
                Label(L("Clean projects idle ≥ \(model.settings.idleDays) days · \(ByteFormat.string(bytes(idle)))",
                        "Dọn dự án bỏ ≥ \(model.settings.idleDays) ngày · \(ByteFormat.string(bytes(idle)))"),
                      systemImage: "clock.arrow.circlepath")
            }
            .disabled(idle.isEmpty || model.isCleaning)
            .help(L("Build folders of projects without activity for this long", "File build của các dự án không hoạt động trong khoảng này"))
            Button {
                model.reviewProjects(worktrees.map(\.path))
            } label: {
                Label(L("Remove merged worktrees (\(worktrees.count)) · \(ByteFormat.string(bytes(worktrees)))",
                        "Gỡ worktree đã merge (\(worktrees.count)) · \(ByteFormat.string(bytes(worktrees)))"),
                      systemImage: "arrow.triangle.merge")
            }
            .disabled(worktrees.isEmpty || model.isCleaning)
            .help(L("Clean, merged worktrees idle ≥ \(model.settings.idleDays) days (git worktree remove; branches are kept)",
                    "Worktree sạch, đã merge, bỏ ≥ \(model.settings.idleDays) ngày (git worktree remove; nhánh được giữ)"))
        }
        .controlSize(.regular)
    }

    private var mergedWorktrees: [CleanupCandidate] {
        model.manualCandidates.values.joined().filter {
            $0.action == .removeWorktree && ($0.idleDays ?? 0) >= model.settings.idleDays
                && !model.settings.ignoredProjects.contains($0.path)
        }
    }

    private func bytes(_ candidates: [CleanupCandidate]) -> Int64 { candidates.reduce(0) { $0 + $1.bytes } }

    private func artifactPaths(_ rows: [WorkspaceEntry]) -> [String] {
        rows.flatMap { (model.manualCandidates[$0.path] ?? []).filter { $0.action == .deleteArtifact }.map(\.path) }
    }

    private var sorted: [WorkspaceEntry] {
        switch sort {
        case .buildFiles: workspaces.sorted { $0.artifactBytes > $1.artifactBytes }
        case .total: workspaces.sorted { $0.totals.bytes > $1.totals.bytes }
        case .idle: workspaces.sorted { ($0.idleDays() ?? Int.max) > ($1.idleDays() ?? Int.max) }
        case .name: workspaces.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }
}

/// One project: checkbox, name and git state on the left, sizes and "Clean…" on the right.
struct WorkspaceRowView: View {
    let workspace: WorkspaceEntry
    /// Build folders the plan suggests for this project (idle long enough).
    let suggested: [CleanupCandidate]
    /// Sorted by total size: the total is the prominent number, so the order reads at a glance.
    var showsTotal = false
    @Bindable var model: AppModel
    @State private var showClean = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle(isOn: $model[allSelected: AppModel.SelectionGroup(cacheIDs: [], projectPaths: artifacts.map(\.path))]) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(artifacts.isEmpty || model.isCleaning)
                .opacity(artifacts.isEmpty ? 0.35 : 1)
                .accessibilityLabel(L("Select build files of \(workspace.name)", "Chọn file build của \(workspace.name)"))
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(workspace.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Badge(text: workspace.kind == .worktree ? "worktree" : "repo",
                          color: workspace.kind == .worktree ? .indigo : .secondary)
                    if isIgnored {
                        Badge(text: L("never suggested", "không gợi ý"), color: .secondary, systemImage: "eye.slash")
                    }
                }
                Text(workspace.path.abbreviatingHome)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(workspace.path)
                badges
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 2) {
                let build = ByteFormat.string(workspace.artifactBytes)
                let total = ByteFormat.string(workspace.totals.bytes)
                Text(showsTotal ? total : build).font(.body.weight(.semibold)).monospacedDigit()
                Text(showsTotal ? L("total", "tổng") : L("build files", "file build")).font(.caption2).foregroundStyle(.secondary)
                Text(showsTotal ? L("build files \(build)", "file build \(build)") : L("total \(total)", "tổng \(total)"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .fixedSize()
            Button(L("Clean…", "Dọn…")) { showClean = true }
                .disabled(candidates.isEmpty || model.isCleaning)
                .popover(isPresented: $showClean, arrowEdge: .bottom) {
                    ProjectCleanPopover(workspace: workspace, candidates: candidates, model: model) { showClean = false }
                }
            RevealButton(path: workspace.path)
        }
        .contentShape(Rectangle())
        .contextMenu { menu }
    }

    private var candidates: [CleanupCandidate] { model.manualCandidates[workspace.path] ?? [] }
    private var artifacts: [CleanupCandidate] { candidates.filter { $0.action == .deleteArtifact } }
    private var isIgnored: Bool { model.settings.ignoredProjects.contains(workspace.path) }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 5) {
            if !suggested.isEmpty {
                // Tapping picks exactly the suggested folders of this project.
                Button {
                    for candidate in suggested { model[planSelected: candidate.path] = true }
                } label: {
                    Badge(text: L("Can clean · \(ByteFormat.string(suggested.reduce(0) { $0 + $1.bytes }))",
                                  "Có thể dọn · \(ByteFormat.string(suggested.reduce(0) { $0 + $1.bytes }))"),
                          color: .green, systemImage: "sparkles")
                }
                .buttonStyle(.plain)
                .help(L("Unused long enough: click to select its build folders", "Đã lâu không dùng: bấm để chọn file build của dự án"))
            }
            Badge(text: idleText(workspace.idleDays()), color: .secondary, systemImage: "clock")
            if let git = workspace.git {
                Badge(text: git.branch ?? L("detached HEAD", "HEAD rời"), color: .blue, systemImage: "arrow.triangle.branch")
                if git.uncommittedChanges > 0 {
                    Badge(text: L("\(git.uncommittedChanges) uncommitted", "\(git.uncommittedChanges) file chưa commit"),
                          color: .orange, systemImage: "pencil")
                }
                if let merged = git.mergedInto {
                    Badge(text: L("merged into \(merged)", "đã merge vào \(merged)"), color: .green, systemImage: "checkmark")
                }
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        Button(L("Clean build files…", "Dọn file build…")) { showClean = true }
            .disabled(candidates.isEmpty || model.isCleaning)
        Divider()
        Button(L("Show in Finder", "Mở trong Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: workspace.path)])
        }
        Button(L("Open in Terminal", "Mở Terminal tại đây")) {
            NSWorkspace.shared.open([URL(fileURLWithPath: workspace.path)],
                                    withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                                    configuration: NSWorkspace.OpenConfiguration())
        }
        Button(L("Copy path", "Sao chép đường dẫn")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(workspace.path, forType: .string)
        }
        Divider()
        if isIgnored {
            Button(L("Suggest this project again", "Gợi ý lại dự án này")) { model.setIgnored(workspace.path, false) }
        } else {
            Button(L("Never suggest this project", "Không bao giờ gợi ý dự án này")) { model.setIgnored(workspace.path, true) }
        }
    }
}

/// "Clean…" on a project row: its build folders with restore hints, warnings when the project is
/// in use, and a review button for just this project.
private struct ProjectCleanPopover: View {
    let workspace: WorkspaceEntry
    let candidates: [CleanupCandidate]
    @Bindable var model: AppModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Clean \(workspace.name)", "Dọn \(workspace.name)")).font(.headline)
                Text(L("Only build output and downloaded packages; source code is never touched.",
                       "Chỉ xoá file build và gói tải về; mã nguồn không bị đụng tới."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(candidates) { candidate in
                    CandidateRow(candidate: candidate, isSelected: $model[planSelected: candidate.path])
                }
            }
            HStack {
                Button(allSelected ? L("Select none", "Bỏ chọn") : L("Select all", "Chọn hết")) {
                    let select = !allSelected
                    for candidate in candidates where candidate.action == .deleteArtifact { model[planSelected: candidate.path] = select }
                }
                .buttonStyle(.link)
                Spacer()
                Button(L("Review & clean \(ByteFormat.string(selectedBytes))…", "Xem lại & dọn \(ByteFormat.string(selectedBytes))…")) {
                    close()
                    model.reviewProjects(selected.map(\.path))
                }
                .primaryActionStyle()
                .disabled(selected.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 440)
    }

    private var selected: [CleanupCandidate] { candidates.filter { model.selectedPlanPaths.contains($0.path) } }
    private var selectedBytes: Int64 { selected.reduce(0) { $0 + $1.bytes } }
    private var allSelected: Bool {
        candidates.filter { $0.action == .deleteArtifact }.allSatisfy { model.selectedPlanPaths.contains($0.path) }
    }

    private var warnings: [String] {
        var result: [String] = []
        if let idle = workspace.idleDays(), idle < 2 {
            result.append(L("In use recently: you will have to reinstall or rebuild before running it again.",
                            "Dự án đang được dùng: phải cài lại hoặc build lại mới chạy tiếp được."))
        }
        if let changes = workspace.git?.uncommittedChanges, changes > 0 {
            result.append(L("\(changes) uncommitted files: they are kept, only build folders are removed.",
                            "Có \(changes) file chưa commit: các file này được giữ, chỉ xoá thư mục build."))
        }
        return result
    }
}

private extension WorkspaceEntry {
    var name: String { URL(fileURLWithPath: path).lastPathComponent }
}
