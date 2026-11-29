import AppKit
import DiskCareCore
import SwiftUI

enum MainSection: String, CaseIterable, Identifiable {
    case overview, details

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: L("Overview", "Tổng quan")
        case .details: L("Details", "Chi tiết")
        }
    }

    var systemImage: String {
        switch self {
        case .overview: "gauge.with.dots.needle.33percent"
        case .details: "list.bullet.rectangle"
        }
    }
}

/// Tabs of the Details section.
enum DetailsTab: String, CaseIterable, Identifiable {
    case all, worktrees, history, rest, prevention

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: L("All items", "Tất cả mục")
        case .worktrees: L("Worktrees", "Worktree")
        case .history: L("History", "Lịch sử")
        case .rest: L("The rest", "Phần còn lại")
        case .prevention: L("Prevention", "Phòng ngừa")
        }
    }
}

/// Which part of the All items tab is shown.
enum CleanupFilter: String, CaseIterable, Identifiable {
    case all, projects, caches, docker

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: L("All", "Tất cả")
        case .projects: L("Projects", "Dự án")
        case .caches: L("Caches", "Cache")
        case .docker: "Docker"
        }
    }
}

struct MainWindow: View {
    static let windowID = "main"

    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selectedSection) {
                ForEach(MainSection.allCases) { section in
                    sidebarRow(section).tag(section)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
            .safeAreaInset(edge: .bottom) { MonitoringStatus(model: model).padding(10) }
        } detail: {
            detail(model.selectedSection ?? .overview)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Palette.pageBackground.ignoresSafeArea())
                .navigationTitle((model.selectedSection ?? .overview).title)
                // Each page has its own header: no second title in the toolbar, and a toolbar that
                // floats over the page (glass on macOS 26) instead of a separate strip.
                .toolbar(removing: .title)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .toolbar {
                    // Without a title the toolbar packs items at the leading edge: push them right.
                    if #available(macOS 26.0, *) {
                        ToolbarSpacer(.flexible)
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        if let status = model.scanStatus {
                            Text("\(status.title) (\(status.step)/\(status.totalSteps))")
                                .font(.caption).foregroundStyle(.secondary)
                            ProgressView().controlSize(.small)
                        } else {
                            Text(model.lastScanText).font(.caption).foregroundStyle(.secondary)
                        }
                        Button {
                            model.scan()
                        } label: {
                            Label(L("Scan now", "Quét ngay"), systemImage: "arrow.clockwise")
                        }
                        .help(L("Scan projects, caches and Docker again", "Quét lại dự án, cache và Docker"))
                        .disabled(model.isScanning || model.isCleaning)
                        Button {
                            openWindow(id: SettingsView.windowID)
                        } label: {
                            Label(L("Settings", "Cài đặt"), systemImage: "gearshape")
                        }
                        .help(L("Settings", "Cài đặt"))
                    }
                }
        }
        .frame(minWidth: 900, minHeight: 620)
        .sheet(isPresented: $model.isReviewing) { ReviewSheet(model: model) }
        .id(model.settings.language)
    }

    @ViewBuilder
    private func sidebarRow(_ section: MainSection) -> some View {
        let label = Label(section.title, systemImage: section.systemImage)
        switch section {
        case .overview:
            // Abnormal growth not yet ignored: never color alone, the count is the badge.
            let abnormal = model.growth.abnormalCount(at: model.settings.growthSensitivity)
            label.badge(abnormal)
                .accessibilityValue(abnormal > 0 ? L("\(abnormal) abnormal changes", "\(abnormal) biến động bất thường") : "")
        case .details:
            label.badge(Text(L("\(model.detailsItemCount) items", "\(model.detailsItemCount) mục")).monospacedDigit())
        }
    }

    @ViewBuilder
    private func detail(_ section: MainSection) -> some View {
        switch section {
        case .overview: OverviewView(model: model)
        case .details: DetailsPage(model: model)
        }
    }
}

/// Sidebar footer: is DiskCare actually watching the disk?
struct MonitoringStatus: View {
    let model: AppModel
    private let launchAtLogin = LaunchAtLogin.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(isOn ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text(isOn ? L("Monitoring on", "Đang theo dõi") : L("Monitoring paused", "Chưa theo dõi liên tục"))
                    .font(.callout.weight(.semibold))
            }
            Text(isOn
                 ? L("Checks free space every 15 min. Launch at login is on.", "Kiểm tra dung lượng mỗi 15 phút. Đã bật mở cùng máy.")
                 : L("Turn on Launch at login so DiskCare keeps watching.", "Bật mở cùng máy để DiskCare theo dõi liên tục."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !isOn {
                Button(launchAtLogin.requiresApproval ? L("Open Login Items", "Mở Mục đăng nhập") : L("Turn on", "Bật"), action: launchAtLogin.fix)
                    .controlSize(.small)
                if let error = launchAtLogin.lastError {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { launchAtLogin.refresh() }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentSurface(cornerRadius: 14)
    }

    private var isOn: Bool { !launchAtLogin.needsAttention }
}

/// Shared page scaffold: an optional header pinned above the scrolling content, consistent padding
/// and spacing. Content uses the full width of the window, aligned with the header.
struct Page<Header: View, Content: View>: View {
    @ViewBuilder var header: () -> Header
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            if Header.self != EmptyView.self {
                PinnedHeader(content: header)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18, content: content)
                    .padding(Metrics.pagePadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

extension Page where Header == EmptyView {
    init(@ViewBuilder content: @escaping () -> Content) {
        self.init(header: { EmptyView() }, content: content)
    }
}

/// Page header that stays put while the content below it scrolls.
struct PinnedHeader<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
                .padding(.horizontal, Metrics.pagePadding)
                .padding(.top, 12)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
        }
    }
}
