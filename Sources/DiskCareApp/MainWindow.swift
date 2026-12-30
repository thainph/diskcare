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

    /// For narrow places (the sidebar when the full title does not fit).
    var shortTitle: String {
        switch self {
        case .projects: L("Projects", "Dự án")
        case .caches: L("Caches", "Cache")
        case .rest: L("Other", "Còn lại")
        default: title
        }
    }

    /// Same color as the section's part of the breakdown bar.
    var color: Color {
        switch self {
        case .overview: Theme.primary
        case .projects: Theme.projects
        case .caches: Theme.caches
        case .docker: Theme.docker
        case .rest: Theme.rest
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
    /// The window is on screen and the app active: ambient motion may run.
    @State private var isActive = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let section = model.selectedSection ?? .overview
        ZStack {
            AuroraBackground()
            HStack(spacing: 0) {
                Sidebar(model: model, section: section)
                VStack(spacing: 0) {
                    PageHeader(model: model, section: section)
                    PageStack(model: model, section: section)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        // Always visible without scrolling: pinned to the bottom of the window. Its own view, so a
                        // checkbox or a progress update re-renders the bar, not the window.
                        .safeAreaInset(edge: .bottom, spacing: 0) { BottomBar(model: model, section: section) }
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .foregroundStyle(Theme.foreground)
        .background(WindowActivityReader { isActive = $0 })
        .environment(\.ambientMotion, isActive && !reduceMotion)
        .frame(minWidth: 960, minHeight: 640)
        // A menu bar app's windows get no full screen by default; the main window does.
        .windowFullScreenBehavior(.enabled)
        .sheet(item: $model.reviewRequest) { ReviewSheet(model: model, request: $0) }
        .doctorDialogs(model.doctor) { [model] in model.report }
        .id(model.settings.language)
    }
}

/// The window background: the theme color and the aurora, drawn once per size and appearance and drifting
/// very slowly (18 s each way) only while ambient motion is on.
struct AuroraBackground: View {
    var drifts = true
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Theme.background
            GeometryReader { geometry in
                // 15% larger on every side so the drift never shows an edge.
                AmbientArtLayer(kind: .aurora(dark: colorScheme == .dark),
                                animation: drifts ? .drift(dx: -0.04, dy: 0.03, scale: 1.08, period: 18) : .none,
                                resolution: 0.25)
                    .frame(width: geometry.size.width * 1.3, height: geometry.size.height * 1.3)
                    .offset(x: -geometry.size.width * 0.15, y: -geometry.size.height * 0.15)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Glass sidebar: logo, the five sections with their glowing color dots and sizes, and the monitoring pill.
private struct Sidebar: View {
    let model: AppModel
    let section: MainSection

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Room for the traffic lights.
            Color.clear.frame(height: 38)
            HStack(spacing: 10) {
                // The app icon (AppIcon.icns in the bundle).
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 36, height: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("DiskCare").font(Theme.font(14, .bold))
                    Text(L("Disk care for developers", "Chăm sóc ổ đĩa cho lập trình viên")).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                        .lineLimit(1).minimumScaleFactor(0.9)
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 18)
            .accessibilityElement(children: .combine)
            VStack(spacing: 3) {
                ForEach(Array(MainSection.allCases.enumerated()), id: \.element) { index, item in
                    SidebarRow(model: model, section: item, isSelected: item == section)
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
            .padding(.horizontal, 8)
            Spacer(minLength: 12)
            MonitoringStatus(model: model)
                .padding(.horizontal, 10).padding(.bottom, 14)
        }
        .frame(width: 248)
        .frame(maxHeight: .infinity)
        .background(Theme.sidebar)
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.glassBorder).frame(width: 1) }
    }
}

/// Fixed header of the shown page: title, its size, the scan status, Scan now and Settings.
private struct PageHeader: View {
    let model: AppModel
    let section: MainSection
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 10) {
            Text(section.title).font(Theme.font(14, .semibold)).lineLimit(1).fixedSize().accessibilityAddTraits(.isHeader)
            SectionSize(model: model, section: section).layoutPriority(-1)
            Spacer(minLength: 8)
            ScanHeaderStatus(model: model)
            ScanNowButton(model: model)
            Button {
                openWindow.show(SettingsView.windowID)
            } label: {
                Image(systemName: "gearshape").font(.system(size: 13, weight: .medium)).frame(width: 14)
            }
            .secondaryActionStyle()
            .help(L("Settings", "Cài đặt"))
            .accessibilityLabel(L("Settings", "Cài đặt"))
        }
        .padding(.horizontal, 24)
        .frame(height: 52)
        .padding(.top, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.glassBorder).frame(height: 1) }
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
    // A plain key rather than `@Entry`: builds without the SwiftUI macro plugin (Command Line Tools only).
    var isPageVisible: Bool {
        get { self[IsPageVisibleKey.self] }
        set { self[IsPageVisibleKey.self] = newValue }
    }
}

private struct IsPageVisibleKey: EnvironmentKey {
    static let defaultValue = true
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
        // A new selection on the page takes the bar: the result is dismissed.
        .onChange(of: selection != nil) { _, selected in
            if selected, model.cleanupProgress == nil { model.cleanupResult = nil }
        }
    }
}

/// The running scan's step, or a clock icon with the last-scan time as a tooltip. Width is fixed so the
/// header never lays out again at each progress tick.
private struct ScanHeaderStatus: View {
    let model: AppModel

    var body: some View {
        Group {
            if let status = model.scanStatus {
                HStack(spacing: 6) {
                    Text(status.title)
                        .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                        .lineLimit(1).truncationMode(.tail)
                    Text("\(status.step)/\(status.totalSteps)")
                        .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                        .monospacedDigit().fixedSize()
                    ProgressView().controlSize(.small)
                }
                .help(status.detail)
            } else {
                // The time itself is in the sidebar; here only a clock tinted by age, the text on hover.
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    Image(systemName: "clock")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(model.scanStaleness.color)
                        .help(model.lastScanText)
                        .accessibilityLabel(model.lastScanText)
                }
            }
        }
        .frame(width: 200, alignment: .trailing)
        .followsScanProgress(model)
    }
}

private struct ScanNowButton: View {
    let model: AppModel

    var body: some View {
        Button {
            model.scan()
        } label: {
            Label(L("Scan now", "Quét ngay"), systemImage: "arrow.clockwise").labelStyle(.titleAndIcon)
        }
        .secondaryActionStyle()
        .help(L("Scan your home folder, caches and Docker again", "Quét lại thư mục nhà, cache và Docker"))
        .disabled(model.isScanning || model.isCleaning)
    }
}

/// A section: glowing color dot (a gauge for the Overview), name, abnormal badge or size. The shown one
/// has a soft gradient and a glowing bar on its left.
private struct SidebarRow: View {
    let model: AppModel
    let section: MainSection
    let isSelected: Bool

    var body: some View {
        Button {
            model.selectedSection = section
        } label: {
            HStack(spacing: 10) {
                marker
                // The full name when it fits, else the short one: never truncated.
                ViewThatFits(in: .horizontal) {
                    Text(section.title).fixedSize()
                    Text(section.shortTitle).fixedSize()
                }
                .font(Theme.font(14, isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Theme.foreground : Theme.foreground.opacity(0.82))
                Spacer(minLength: 4)
                trailing
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LinearGradient(colors: [Theme.primary.opacity(0.28), Theme.primary.opacity(0.06)], startPoint: .leading, endPoint: .trailing))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.primary.opacity(0.22), lineWidth: 1))
                }
            }
            .overlay(alignment: .leading) {
                if isSelected {
                    UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3)
                        .fill(Theme.primary)
                        .frame(width: 3, height: 20)
                        .shadow(color: Theme.primary, radius: 5)
                        .offset(x: -8)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder
    private var marker: some View {
        if section == .overview {
            Image(systemName: "gauge.with.dots.needle.33percent").font(.system(size: 14, weight: .medium)).frame(width: 15)
        } else {
            let color = section.color
            Circle().fill(color).frame(width: 8, height: 8)
                .shadow(color: section == .rest ? .clear : color, radius: 4)
                .frame(width: 15)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if section == .overview {
            let abnormal = model.abnormalRows.count
            if abnormal > 0 {
                Text("\(abnormal)")
                    .font(Theme.font(10, .heavy)).monospacedDigit()
                    .foregroundStyle(Theme.onAbnormal)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 18, minHeight: 18)
                    .background(Theme.abnormal, in: Capsule())
                    .shadow(color: Theme.abnormal.opacity(0.7), radius: 5)
                    .accessibilityLabel(L("\(abnormal) abnormal changes", "\(abnormal) biến động bất thường"))
            }
        } else if let bytes = model.size(of: section) {
            Text(ByteFormat.compact(bytes)).font(Theme.mono(11)).foregroundStyle(Theme.mutedForeground)
                .fixedSize()
        }
    }
}

/// Sidebar footer: is DiskCare actually watching the disk? A breathing green dot and when it last scanned.
struct MonitoringStatus: View {
    let model: AppModel
    private let launchAtLogin = LaunchAtLogin.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                BreathingDot(color: isOn ? Theme.success : Theme.abnormal)
                Text(isOn ? L("Monitoring", "Đang theo dõi") : L("Monitoring paused", "Chưa theo dõi liên tục"))
                    .font(Theme.font(11)).lineLimit(1)
                Spacer(minLength: 4)
            }
            LastScanLabel(model: model, font: Theme.font(10))
                .lineLimit(1).truncationMode(.tail)
            if !isOn {
                Button(launchAtLogin.requiresApproval ? L("Open Login Items", "Mở Mục đăng nhập") : L("Turn on", "Bật"), action: launchAtLogin.fix)
                    .controlSize(.small)
                    .secondaryActionStyle()
                if let error = launchAtLogin.lastError {
                    Text(error).font(Theme.font(11)).foregroundStyle(Theme.destructive).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { launchAtLogin.refresh() }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentSurface(cornerRadius: 12)
    }

    private var isOn: Bool { !launchAtLogin.needsAttention }
}

/// Shared page scaffold: scrolling content with consistent padding (the title is in the window header).
struct Page<Content: View>: View {
    let model: AppModel
    let section: MainSection
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content()
            }
            .padding(Metrics.pagePadding)
            .frame(maxWidth: 1180, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
    }
}

/// The section's size as in the breakdown bar (and, for projects, its worktrees), as a header chip.
private struct SectionSize: View {
    let model: AppModel
    let section: MainSection

    var body: some View {
        let parts = [model.size(of: section).map(ByteFormat.string), section == .projects ? worktrees : nil].compactMap { $0 }
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(Theme.font(11, .semibold)).monospacedDigit()
                .lineLimit(1).truncationMode(.tail)
                .foregroundStyle(Theme.mutedForeground)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Theme.muted, in: Capsule())
        }
    }

    private var worktrees: String? {
        let projects = model.projects
        guard !projects.repositories.isEmpty else { return nil }
        return L("\(projects.linkedWorktrees.count) worktrees, \(projects.staleWorktreeCount) stale",
                 "\(projects.linkedWorktrees.count) worktree, \(projects.staleWorktreeCount) cũ")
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
