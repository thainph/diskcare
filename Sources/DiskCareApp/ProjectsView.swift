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

/// Every repository and worktree as readable rows: nothing is cut off by narrow columns.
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
    @State private var sort = Sort.buildFiles
    @State private var showAll = false
    private let collapsedCount = 20

    var body: some View {
        let rows = sorted
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("\(rows.count) projects", "\(rows.count) dự án")).font(.callout).foregroundStyle(.secondary)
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
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array((showAll ? rows : Array(rows.prefix(collapsedCount))).enumerated()), id: \.element.id) { index, workspace in
                    if index > 0 { Divider() }
                    WorkspaceRowView(workspace: workspace).padding(.vertical, 8)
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

    private var sorted: [WorkspaceEntry] {
        switch sort {
        case .buildFiles: workspaces.sorted { $0.artifactBytes > $1.artifactBytes }
        case .total: workspaces.sorted { $0.totals.bytes > $1.totals.bytes }
        case .idle: workspaces.sorted { ($0.idleDays() ?? Int.max) > ($1.idleDays() ?? Int.max) }
        case .name: workspaces.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }
}

/// One project: name and git state on the left, sizes on the right, full path below.
struct WorkspaceRowView: View {
    let workspace: WorkspaceEntry

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(workspace.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Badge(text: workspace.kind == .worktree ? "worktree" : "repo",
                          color: workspace.kind == .worktree ? .indigo : .secondary)
                }
                Text(workspace.path.abbreviatingHome)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(workspace.path)
                badges
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 2) {
                Text(ByteFormat.string(workspace.artifactBytes)).font(.body.weight(.semibold)).monospacedDigit()
                Text(L("build files", "file build")).font(.caption2).foregroundStyle(.secondary)
                Text(L("total \(ByteFormat.string(workspace.totals.bytes))", "tổng \(ByteFormat.string(workspace.totals.bytes))"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .fixedSize()
            RevealButton(path: workspace.path)
        }
    }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 5) {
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
}

private extension WorkspaceEntry {
    var name: String { URL(fileURLWithPath: path).lastPathComponent }
}
