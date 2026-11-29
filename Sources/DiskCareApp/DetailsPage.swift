import DiskCareCore
import SwiftUI

/// Everything behind the Overview, one tab each: all cleanable items, history, the rest of the disk
/// and prevention. The tab bar (and the All items filters) stay pinned while the tab scrolls.
struct DetailsPage: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            PinnedHeader {
                VStack(alignment: .leading, spacing: 12) {
                    Picker(L("Details", "Chi tiết"), selection: $model.detailsTab) {
                        ForEach(DetailsTab.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    if model.detailsTab == .all {
                        CleanupFilterBar(model: model)
                    } else {
                        Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(subtitle)
                    }
                }
            }
            switch model.detailsTab {
            case .all: CleanupPage(model: model)
            case .worktrees: WorktreesTab(model: model)
            case .history: HistoryTab(model: model)
            case .rest: Page { ExplainCard(model: model) }
            case .prevention: PreventionTab(model: model)
            }
        }
    }

    private var subtitle: String {
        switch model.detailsTab {
        case .all: ""
        case .worktrees:
            L("Repositories with several worktrees, each with its own build folders and dependencies. Includes worktrees outside your home folder or in excluded folders.",
              "Các repository có nhiều worktree, mỗi worktree có thư mục build và dependency riêng. Gồm cả worktree ngoài thư mục nhà hoặc trong thư mục đã loại trừ.")
        case .history:
            L("How free space changed and everything that grew over the last \(model.growth.days) days, whatever the sensitivity.",
              "Dung lượng trống thay đổi ra sao và mọi mục đã tăng trong \(model.growth.days) ngày qua, không phụ thuộc độ nhạy.")
        case .rest:
            L("Large folders outside your projects and known caches, and the system share nobody can measure. Nothing is deleted.",
              "Thư mục lớn ngoài dự án và cache đã biết, cùng phần hệ thống không đo được. Không xoá gì cả.")
        case .prevention:
            L("Tool settings that stop the same waste from coming back, e.g. sharing Terraform providers or Rust build output across projects. Fixes show the exact change and back up the file first.",
              "Thiết lập công cụ để rác cũ không quay lại, ví dụ dùng chung provider Terraform hay output build Rust giữa các dự án. Mỗi lần sửa đều hiện thay đổi cụ thể và sao lưu file trước.")
        }
    }
}

/// Free space over the last month and the full growth list (every item, no threshold).
private struct HistoryTab: View {
    @Bindable var model: AppModel

    var body: some View {
        Page {
            FreeSpaceHistoryCard(model: model)
            Card {
                CardHeader(
                    title: L("Everything that grew", "Mọi mục đã tăng"), systemImage: "chart.line.uptrend.xyaxis",
                    caption: L("last \(model.growth.days) days", "\(model.growth.days) ngày qua")
                )
                if let feed = model.growth.feed {
                    if feed.items.isEmpty {
                        Text(L("Nothing grew in this period.", "Không có gì tăng trong khoảng này."))
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(feed.items) { item in
                                if item.id != feed.items.first?.id { Divider() }
                                GrowthFeedRow(item: item, sensitivity: model.settings.growthSensitivity, actionTitle: model.actionTitle(for: item)) { model.perform(item) }
                            }
                        }
                    }
                } else {
                    Text(L("Growth appears after two scans a few days apart.", "Mức tăng sẽ hiện sau hai lần quét cách nhau vài ngày."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let error = model.growth.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
                }
            }
        }
    }
}

private struct PreventionTab: View {
    @Bindable var model: AppModel

    var body: some View {
        // Own scroll view (not `Page`) so a growth row's "Prevent" can scroll to its check.
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Card(title: L("Checks", "Các mục kiểm tra"), systemImage: "stethoscope") {
                        DoctorView(report: model.report, caches: model.caches.report, showsHeader: false, listMaxHeight: nil,
                                   highlightedCheck: model.preventionHighlight,
                                   onResultsShown: { scroll(proxy) }) { kinds, days in
                            model.reviewArtifacts(kinds: kinds, minimumIdleDays: days)
                        }
                    }
                }
                .padding(Metrics.pagePadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.preventionHighlight) { scroll(proxy) }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let id = model.preventionHighlight else { return }
        withAnimation { proxy.scrollTo(id, anchor: .center) }
    }
}
