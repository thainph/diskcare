import AppKit
import DiskCareCore
import SwiftUI

/// The one navigation level: the Overview, then each part of the space breakdown.
enum MainSection: String, CaseIterable, Identifiable {
    case overview, projects, caches, docker, rest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: L("Overview", "Tổng quan")
        case .projects: L("Projects & worktrees", "Dự án & worktree")
        case .caches: L("Developer caches", "Cache lập trình")
        case .docker: "Docker"
        case .rest: L("Everything else", "Còn lại")
        }
    }

    /// Same color as the section's part of the breakdown bar.
    var color: Color {
        switch self {
        case .overview: .primary
        case .projects: SpaceSource.projects.color
        case .caches: SpaceSource.caches.color
        case .docker: SpaceSource.docker.color
        case .rest: Color.secondary.opacity(0.5)
        }
    }

    /// Breakdown segments this section stands for.
    var segments: Set<SpaceSegment.Kind> {
        switch self {
        case .overview: []
        case .projects: [.projects]
        case .caches: [.caches]
        case .docker: [.docker]
        case .rest: [.applications, .appData, .otherInHome, .system]
        }
    }

    /// The section a breakdown segment opens.
    init?(segment: SpaceSegment.Kind) {
        guard let section = Self.allCases.first(where: { $0.segments.contains(segment) }) else { return nil }
        self = section
    }
}

extension AppModel {
    /// Size of a section: the same numbers as the breakdown bar.
    func size(of section: MainSection) -> Int64? {
        guard section != .overview, let segments = spaceBreakdown else { return nil }
        return segments.filter { section.segments.contains($0.kind) }.reduce(0) { $0 + $1.bytes }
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
                    SidebarRow(model: model, section: section).tag(section)
                }
            }
            .navigationSplitViewColumnWidth(min: 250, ideal: 260)
            .safeAreaInset(edge: .bottom) { MonitoringStatus().padding(10) }
        } detail: {
            let section = model.selectedSection ?? .overview
            PageStack(model: model, section: section)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Palette.pageBackground.ignoresSafeArea())
                // Always visible without scrolling: pinned to the bottom of the window. Its own view, so a
                // checkbox or a progress update re-renders the bar, not the window.
                .safeAreaInset(edge: .bottom, spacing: 0) { BottomBar(model: model, section: section) }
                .navigationTitle(section.title)
                // Each page has its own header: no second title in the toolbar.
                .toolbar(removing: .title)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .toolbar {
                    if #available(macOS 26.0, *) {
                        ToolbarSpacer(.flexible)
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        ScanToolbarStatus(model: model)
                        ScanNowButton(model: model)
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
        .sheet(item: $model.reviewRequest) { ReviewSheet(model: model, request: $0) }
        .doctorDialogs(model.doctor) { [model] in model.report }
        .id(model.settings.language)
    }
}

/// Pages already visited stay alive, hidden: switching back only shows them again (no rebuild, and each
/// page keeps its scroll position). A page is built the first time it is shown.
private struct PageStack: View {
    let model: AppModel
    let section: MainSection
    @State private var opened: Set<MainSection> = []

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(MainSection.allCases.filter { opened.contains($0) || $0 == section }) { page in
                let isShown = page == section
                Self.page(page, model: model)
                    .opacity(isShown ? 1 : 0)
                    .allowsHitTesting(isShown)
                    .accessibilityHidden(!isShown)
                    .zIndex(isShown ? 1 : 0)
                    .environment(\.isPageVisible, isShown)
            }
        }
        .onChange(of: section, initial: true) { opened.insert(section) }
    }

    @ViewBuilder
    private static func page(_ section: MainSection, model: AppModel) -> some View {
        switch section {
        case .overview: OverviewView(model: model)
        case .projects: ProjectsPage(model: model)
        case .caches: CachesPage(model: model)
        case .docker: DockerPage(model: model)
        case .rest: RestPage(model: model)
        }
    }
}

extension EnvironmentValues {
    /// False on pages kept alive behind the shown one (`PageStack`): views that follow fast-changing state
    /// (scan and cleanup progress) skip reading it there, so hidden pages do not re-render with it.
    @Entry var isPageVisible = true
}

/// Reads a page's inputs from the model only while the page is shown. A hidden page keeps the values it
/// read last, so a report replaced during a scan does not re-render pages nobody sees; it reads them
/// again when shown. `content` must use the value, not read the same state from the model.
struct ShownValue<Value, Content: View>: View {
    let read: @MainActor () -> Value
    @ViewBuilder let content: (Value) -> Content
    @Environment(\.isPageVisible) private var isVisible
    @State private var frozen: Value?

    var body: some View {
        let value = (isVisible ? nil : frozen) ?? read()
        content(value)
            .onChange(of: isVisible) { _, shown in frozen = shown ? nil : read() }
    }
}

/// What the bottom of the window shows: cleanup progress, the last cleanup's result, or the page's selection.
private struct BottomBar: View {
    let model: AppModel
    let section: MainSection

    var body: some View {
        let selection = model.reviewRequest == nil ? model.pageSelection(section) : nil
        Group {
            if let progress = model.cleanupProgress {
                CleanupProgressBar(model: model, progress: progress)
            } else if let selection {
                SelectionBar(model: model, section: section, selection: selection)
            } else if let result = model.cleanupResult {
                CleanupResultBar(model: model, result: result)
            }
        }
        // A new selection on the page takes the bar: the result (also on the Overview) is dismissed.
        .onChange(of: selection != nil) { _, selected in
            if selected, model.cleanupProgress == nil { model.cleanupResult = nil }
        }
    }
}

/// The running scan's step, or when the last one finished. Only this view follows the scan progress. Its
/// size never changes (fixed text width, spinner slot kept): a toolbar item that resizes makes the whole
/// toolbar lay out again, 15-25 ms at each scan step.
private struct ScanToolbarStatus: View {
    let model: AppModel

    var body: some View {
        let status = model.scanStatus
        HStack(spacing: 8) {
            Text(status.map { "\($0.title) (\($0.step)/\($0.totalSteps))" } ?? model.lastScanText)
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .frame(width: 280, alignment: .trailing)
            ZStack {
                if status != nil { ProgressView().controlSize(.small) }
            }
            .frame(width: 16, height: 16)
        }
        .followsScanProgress(model)
    }
}

private struct ScanNowButton: View {
    let model: AppModel

    var body: some View {
        Button(L("Scan now", "Quét ngay")) { model.scan() }
            .help(L("Scan your home folder, caches and Docker again", "Quét lại thư mục nhà, cache và Docker"))
            .disabled(model.isScanning || model.isCleaning)
    }
}

/// Swatch, name, abnormal badge (Overview) and size, like a legend of the breakdown bar.
private struct SidebarRow: View {
    let model: AppModel
    let section: MainSection

    var body: some View {
        HStack(spacing: 10) {
            swatch
            Text(section.title).lineLimit(1)
            Spacer(minLength: 4)
            if section == .overview {
                let abnormal = model.abnormalRows.count
                if abnormal > 0 {
                    Text("\(abnormal)")
                        .font(.caption2.weight(.bold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.orange, in: Capsule())
                        .accessibilityLabel(L("\(abnormal) abnormal changes", "\(abnormal) biến động bất thường"))
                }
            } else if let bytes = model.size(of: section) {
                Text(ByteFormat.string(bytes)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var swatch: some View {
        switch section {
        case .overview:
            Circle().strokeBorder(Color.primary, lineWidth: 2).frame(width: 10, height: 10)
        case .rest:
            RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.25))
                .overlay { Hatch() }
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .frame(width: 10, height: 10)
        default:
            RoundedRectangle(cornerRadius: 3).fill(section.color).frame(width: 10, height: 10)
        }
    }
}

/// Sidebar footer: is DiskCare actually watching the disk?
struct MonitoringStatus: View {
    private let launchAtLogin = LaunchAtLogin.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(isOn ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text(isOn ? L("Monitoring continuously", "Đang theo dõi liên tục") : L("Monitoring paused", "Chưa theo dõi liên tục"))
                    .font(.caption)
            }
            if !isOn {
                Button(launchAtLogin.requiresApproval ? L("Open Login Items", "Mở Mục đăng nhập") : L("Turn on", "Bật"), action: launchAtLogin.fix)
                    .controlSize(.small)
                if let error = launchAtLogin.lastError {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { launchAtLogin.refresh() }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentSurface(cornerRadius: 10)
    }

    private var isOn: Bool { !launchAtLogin.needsAttention }
}

/// Shared page scaffold: the section's title and size, then scrolling content with consistent padding.
struct Page<Content: View>: View {
    let model: AppModel
    let section: MainSection
    /// After the size: "6 repos with worktrees · 166 worktrees, 29 stale".
    var detail: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(section.title).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
                    SectionSize(model: model, section: section, detail: detail)
                }
                content()
            }
            .padding(Metrics.pagePadding)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The section's size as in the breakdown bar. Its own view: the size follows every report and free
/// space, and the page body should not.
private struct SectionSize: View {
    let model: AppModel
    let section: MainSection
    let detail: String?

    var body: some View {
        ShownValue(read: { model.size(of: section) }) { bytes in
            let text = ([bytes.map(ByteFormat.string)] + [detail]).compactMap { $0 }.joined(separator: " · ")
            if !text.isEmpty {
                Text(text).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }
}

/// Diagonal stripes marking unmeasured space.
struct Hatch: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 6
            }
            context.stroke(path, with: .color(Color.primary.opacity(0.14)), lineWidth: 2)
        }
    }
}
