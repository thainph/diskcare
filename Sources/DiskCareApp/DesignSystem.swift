import AppKit
import DiskCareCore
import SwiftUI

/// The Aurora Glass theme (from Devdy): one token per role, light and dark following the macOS appearance.
/// Text uses SF Pro and numbers SF Mono (system fonts; Devdy's Inter ships only as woff2, which CoreText
/// cannot load).
enum Theme {
    /// A color with a light and a dark value, resolved by the view's appearance.
    static func dynamic(_ light: UInt32, _ dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark, alpha: darkAlpha) : NSColor(hex: light, alpha: lightAlpha)
        })
    }

    static let background = dynamic(0xF7F7FC, 0x080A18)
    static let foreground = dynamic(0x10132A, 0xF1F3F9)
    /// Glass surfaces: translucent over the aurora (no live blur: the aurora is already soft).
    static let card = dynamic(0xFFFFFF, 0x181C32, lightAlpha: 0.78, darkAlpha: 0.72)
    /// Same surfaces when Reduce Transparency is on.
    static let cardSolid = dynamic(0xFFFFFF, 0x141830)
    /// The floating toolbar at the bottom of the window.
    static let bar = dynamic(0xFFFFFF, 0x181C32, lightAlpha: 0.9, darkAlpha: 0.92)
    static let sidebar = dynamic(0xF1F1F8, 0x060714, lightAlpha: 0.85, darkAlpha: 0.62)
    static let border = dynamic(0xDCDDEA, 0x2E3354)
    static let glassBorder = dynamic(0xDCDDEA, 0xA5A0FF, darkAlpha: 0.16)
    static let muted = dynamic(0xEEEEF6, 0x23274A)
    static let mutedForeground = dynamic(0x5B5F78, 0xB2B9D4)
    static let primary = dynamic(0x4F46E5, 0x8E88F7)
    static let primaryForeground = dynamic(0xFFFFFF, 0x0B0A24)
    static let primarySoft = dynamic(0x4F46E5, 0x8E88F7, lightAlpha: 0.12, darkAlpha: 0.16)
    static let success = dynamic(0x047857, 0x34D399)
    static let successSoft = dynamic(0x047857, 0x34D399, lightAlpha: 0.10, darkAlpha: 0.14)
    static let warning = dynamic(0xB45309, 0xFBBF24)
    static let warningSoft = dynamic(0xB45309, 0xFBBF24, lightAlpha: 0.10, darkAlpha: 0.12)
    /// Abnormal growth: the pulsing orange of the space map, its chip and rows.
    static let abnormal = dynamic(0xEA580C, 0xFB923C)
    static let abnormalText = dynamic(0x9A3412, 0xFDBA74)
    static let abnormalSoft = dynamic(0xEA580C, 0xFB923C, lightAlpha: 0.10, darkAlpha: 0.14)
    /// Text color for badges drawn on the abnormal/orange fill (the dark brown used in SpaceMap and MainWindow).
    static let onAbnormal = Color(nsColor: NSColor(hex: 0x1F0E00))
    static let destructive = dynamic(0xDC2626, 0xF87171)
    static let destructiveSoft = dynamic(0xDC2626, 0xF87171, lightAlpha: 0.08, darkAlpha: 0.12)
    /// Categories, as in the ring, the sidebar dots and the space map.
    static let projects = dynamic(0x6366F1, 0x818CF8)
    static let caches = dynamic(0x14B8A6, 0x2DD4BF)
    static let docker = dynamic(0xA855F7, 0xC084FC)
    static let rest = dynamic(0xA3A8BF, 0x4B5272)
    /// The free part of the ring.
    static let free = dynamic(0x10132A, 0xFFFFFF, lightAlpha: 0.06, darkAlpha: 0.07)

    /// Devdy's type scale: 11 meta, 12 body, 13 row titles, 14 titles.
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font { .system(size: size, weight: weight, design: .monospaced) }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

/// One color per source, used consistently in the sidebar, the ring and the space map.
enum SpaceSource {
    case projects, caches, docker

    var color: Color {
        switch self {
        case .projects: Theme.projects
        case .caches: Theme.caches
        case .docker: Theme.docker
        }
    }
}

/// Card container with an optional title, used for content blocks in the main window.
struct Card<Content: View>: View {
    var title: String?
    var systemImage: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Label {
                    Text(title).font(Theme.font(14, .semibold))
                } icon: {
                    if let systemImage { Image(systemName: systemImage).foregroundStyle(Theme.mutedForeground) }
                }
            }
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentSurface(cornerRadius: Metrics.cardRadius)
    }
}

enum Metrics {
    static let cardRadius: CGFloat = 14
    static let pagePadding: CGFloat = 24
}

/// Glass surface: translucent card fill and a hairline border; solid with Reduce Transparency.
private struct GlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content
            .background(reduceTransparency ? Theme.cardSolid : Theme.card, in: shape)
            .overlay(shape.strokeBorder(Theme.glassBorder, lineWidth: 1))
    }
}

extension View {
    /// Glass surface for content (cards, lists).
    func contentSurface(cornerRadius: CGFloat = Metrics.cardRadius) -> some View {
        modifier(GlassSurface(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)))
    }

    /// Glass surface in any shape (tiles, pieces of a card split into lazy rows).
    func glassSurface<S: InsettableShape>(_ shape: S) -> some View {
        modifier(GlassSurface(shape: shape))
    }

    /// The page's main action: the theme's primary button.
    func primaryActionStyle() -> some View {
        buttonStyle(ThemeButtonStyle(kind: .primary))
    }

    func secondaryActionStyle() -> some View {
        buttonStyle(ThemeButtonStyle(kind: .secondary))
    }

    /// Marks a view that shows the scan progress on screen, so the scan refreshes its detail line.
    func followsScanProgress(_ model: AppModel) -> some View {
        onAppear { model.scanProgressViewers += 1 }
            .onDisappear { model.scanProgressViewers = max(0, model.scanProgressViewers - 1) }
    }
}

/// Devdy buttons: one height per control size (28 / 32 / 36), primary indigo or outlined glass.
struct ThemeButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive, ghost }
    let kind: Kind
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let height: CGFloat = switch controlSize {
        case .mini, .small: 28
        case .large, .extraLarge: 36
        default: 32
        }
        configuration.label
            .font(Theme.font(height >= 36 ? 13 : 12, kind == .primary ? .semibold : .medium))
            .lineLimit(1)
            .padding(.horizontal, height >= 32 ? 12 : 9)
            .frame(minHeight: height)
            .foregroundStyle(foreground)
            .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                if kind == .secondary || kind == .destructive {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.glassBorder)
                }
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
            .contentShape(Rectangle())
    }

    private var foreground: Color {
        switch kind {
        case .primary: Theme.primaryForeground
        case .secondary: Theme.foreground
        case .destructive: Theme.destructive
        case .ghost: Theme.mutedForeground
        }
    }

    private var background: Color {
        switch kind {
        case .primary: Theme.primary
        case .secondary, .destructive: Theme.card
        case .ghost: .clear
        }
    }
}

/// How safe it is to clean a cache; drives grouping and preselection on the Caches page.
enum SafetyTier {
    /// Re-created automatically (pure caches): preselected.
    case safe
    /// Needs a re-download or rebuild: picked by hand.
    case rebuild
    /// Never cleaned by DiskCare.
    case reportOnly
}

/// Disk state in words and color (color never alone): a soft chip, with a breathing dot when it needs attention.
struct StatusPill: View {
    let status: DiskStatus

    init(status: DiskStatus) {
        self.status = status
    }

    init(level: SpaceLevel) {
        status = DiskStatus(level: level)
    }

    var body: some View {
        HStack(spacing: 6) {
            if status != .ok {
                BreathingDot(color: color, size: 6, glow: false)
            }
            Text(status.title)
        }
        .font(Theme.font(11, .bold))
        .padding(.horizontal, 9)
        .frame(height: 22)
        .foregroundStyle(textColor)
        .background(color.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.35), lineWidth: 1))
    }

    var color: Color { status.color }

    private var textColor: Color {
        switch status {
        case .ok: Theme.success
        case .attention: Theme.abnormalText
        case .critical: Theme.destructive
        }
    }
}

/// Ring showing the free share of the disk.
struct RingGauge: View {
    let freeBytes: Int64
    let totalBytes: Int64
    let level: SpaceLevel
    var size: CGFloat = 132
    var lineWidth: CGFloat = 14
    var showsLabel = true

    var body: some View {
        let fraction = totalBytes > 0 ? Double(freeBytes) / Double(totalBytes) : 0
        ZStack {
            Circle().stroke(Theme.muted, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(StatusPill(level: level).color.gradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if showsLabel {
                VStack(spacing: 0) {
                    Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                        .font(.system(size: size * 0.18, weight: .bold, design: .rounded))
                    Text(L("free", "trống")).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel(L("\(ByteFormat.string(freeBytes)) free of \(ByteFormat.string(totalBytes))",
                              "Còn trống \(ByteFormat.string(freeBytes)) trên \(ByteFormat.string(totalBytes))"))
    }
}

/// Result feedback after an action (success or failure), dismissible.
struct StatusBanner: View {
    let message: String
    var isError = false
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? Theme.abnormal : Theme.success)
            Text(message).font(Theme.font(13)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let onDismiss {
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(L("Dismiss", "Đóng"))
            }
        }
        .padding(10)
        .background((isError ? Theme.abnormal : Theme.success).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

extension DockerReport {
    /// Docker build cache: rebuilt on the next build, so it counts as safe.
    var buildCacheBytes: Int64 { available ? buildCache.reclaimableBytes : 0 }

    /// Unused images and stopped containers: pulled or recreated when needed.
    var imagesBytes: Int64 {
        guard available else { return 0 }
        return unusedImages.reduce(0) { $0 + $1.uniqueBytes } + stoppedContainers.reduce(0) { $0 + $1.bytes }
    }

    /// "3 unused Docker images + 2 stopped containers": the same words on the Docker page and in the review.
    var imagesTitle: String { Self.imagesTitle(images: unusedImages.count, containers: stoppedContainers.count) }

    static func imagesTitle(images: Int, containers: Int) -> String {
        let imageText = L("\(images) unused images", "\(images) image không dùng")
        guard containers > 0 else { return imageText }
        return imageText + L(" + \(containers) stopped containers", " + \(containers) container đã dừng")
    }

    /// Space freed without any data risk: unused images, build cache, stopped containers, anonymous volumes.
    var safeReclaimableBytes: Int64 {
        guard available else { return 0 }
        let images = unusedImages.reduce(Int64(0)) { $0 + $1.uniqueBytes }
        let containers = stoppedContainers.reduce(Int64(0)) { $0 + $1.bytes }
        let anonymous = unusedVolumeGroups.filter(\.isAnonymous).reduce(Int64(0)) { $0 + $1.bytes }
        return images + buildCache.reclaimableBytes + containers + anonymous
    }

    /// Unused named volumes: reclaimable, but may hold data, so they need a decision.
    var dataVolumeBytes: Int64 {
        unusedVolumeGroups.filter { !$0.isAnonymous }.reduce(Int64(0)) { $0 + $1.bytes }
    }
}

/// A small indeterminate spinner that only animates on the shown page: it redraws at the display rate,
/// even on a page kept alive behind another one (`PageStack`).
struct PageSpinner: View {
    @Environment(\.isPageVisible) private var isVisible

    var body: some View {
        if isVisible {
            ProgressView().controlSize(.small)
        } else {
            Color.clear.frame(width: 16, height: 16)
        }
    }
}

/// Step-by-step scan progress: "Step 2 of 5 · Scanning ~/Workspace · 412,000 files".
struct ScanStatusView: View {
    let status: AppModel.ScanStatus
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: status.fraction)
                .progressViewStyle(.linear)
                .animation(.easeOut(duration: 0.25), value: status.fraction)
            HStack(spacing: 4) {
                Text(status.title).lineLimit(1).truncationMode(.middle)
                if !status.detail.isEmpty {
                    Text("· \(status.detail)").foregroundStyle(Theme.mutedForeground).monospacedDigit().lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("\(status.step)/\(status.totalSteps)").foregroundStyle(Theme.mutedForeground).monospacedDigit()
            }
            .font(compact ? .caption : .callout)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("Scan step \(status.step) of \(status.totalSteps): \(status.title)",
                              "Bước quét \(status.step)/\(status.totalSteps): \(status.title)"))
    }
}

extension ByteFormat {
    /// "58.8G": the sidebar's narrow column.
    static func compact(_ bytes: Int64) -> String {
        let parts = string(bytes).split(separator: " ")
        guard parts.count == 2, let unit = parts[1].first else { return string(bytes) }
        return "\(parts[0])\(unit == "B" ? "B" : String(unit))"
    }
}

/// Section or group title: uppercase, 11 pt bold, muted, with tight letter-spacing.
struct SectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(Theme.font(11, .bold))
            .foregroundStyle(Theme.mutedForeground)
            .tracking(0.7)
    }
}

/// A simple icon + title + message placeholder, used on pages that have nothing to show yet.
/// Pass an `action` trailing closure to embed a button or other control below the message.
struct EmptyState: View {
    let icon: String
    let title: String
    var message: String = ""
    private let actionView: AnyView?

    init(icon: String, title: String, message: String = "") {
        self.icon = icon; self.title = title; self.message = message; self.actionView = nil
    }

    init<A: View>(icon: String, title: String, message: String = "", @ViewBuilder action: () -> A) {
        self.icon = icon; self.title = title; self.message = message; self.actionView = AnyView(action())
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: (message.isEmpty && actionView == nil) ? 0 : 4) {
                Label(title, systemImage: icon)
                    .font(Theme.font(13, .medium))
                    .foregroundStyle(Theme.mutedForeground)
                if !message.isEmpty {
                    Text(message)
                        .font(Theme.font(11))
                        .foregroundStyle(Theme.mutedForeground)
                }
                if let actionView { actionView }
            }
        }
    }
}

/// Full Disk Access gate: shown wherever the app needs it (the Rest page, Settings, Welcome).
/// The compact variant shows only the info note; the full one shows the explanation and actions.
struct FullDiskAccessHint: View {
    var folders: [String] = []
    var rerun: (() -> Void)?
    var compact = false
    @State private var granted = DiskExplorer.hasFullDiskAccess()

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    init(folders: [String] = [], compact: Bool = false, rerun: (() -> Void)? = nil) {
        self.folders = folders
        self.compact = compact
        self.rerun = rerun
    }

    var body: some View {
        if compact {
            compactBody
        } else {
            fullBody
        }
    }

    @ViewBuilder private var compactBody: some View {
        if !granted {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L("Full Disk Access: Desktop, Documents and Downloads are not scanned.",
                      "Chưa có quyền Truy cập toàn bộ ổ đĩa: Desktop, Documents và Downloads chưa được quét."),
                    systemImage: "lock.shield"
                )
                .font(Theme.font(11))
                .foregroundStyle(Theme.mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
                Button(L("Open System Settings", "Mở Cài đặt hệ thống")) {
                    NSWorkspace.shared.open(Self.settingsURL)
                }
                .controlSize(.small)
                .secondaryActionStyle()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                granted = DiskExplorer.hasFullDiskAccess()
            }
        }
    }

    private var fullBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(granted
                     ? L("Full Disk Access is on. Analyze again to measure \(names) too.",
                         "Đã có quyền truy cập toàn bộ ổ đĩa. Phân tích lại để đo cả \(names).")
                     : L("\(names) were not measured: they need Full Disk Access.",
                         "Chưa đo \(names): cần quyền truy cập toàn bộ ổ đĩa (Full Disk Access)."))
                    .font(Theme.font(13, .medium))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: granted ? "checkmark.shield.fill" : "lock.shield")
                    .foregroundStyle(granted ? Theme.success : Theme.primary)
            }
            if !granted {
                Text(L("Turn on DiskCare in System Settings › Privacy & Security › Full Disk Access, then quit and reopen DiskCare. macOS ties the permission to this exact build: after installing a new build, turn it off and on again.",
                       "Bật DiskCare trong Cài đặt hệ thống › Quyền riêng tư & Bảo mật › Truy cập toàn bộ ổ đĩa, rồi thoát và mở lại DiskCare. macOS gắn quyền với đúng bản build này: sau khi cài bản build mới, hãy tắt rồi bật lại quyền."))
                    .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if granted {
                    if let rerun {
                        Button(L("Analyze again", "Phân tích lại"), action: rerun).primaryActionStyle()
                    }
                } else {
                    Button(L("Open System Settings", "Mở Cài đặt hệ thống")) {
                        NSWorkspace.shared.open(Self.settingsURL)
                    }
                    .secondaryActionStyle()
                    if rerun != nil {
                        Button(L("Quit DiskCare", "Thoát DiskCare")) { NSApp.terminate(nil) }
                            .secondaryActionStyle()
                            .help(L("Permissions apply after DiskCare starts again", "Quyền có hiệu lực khi DiskCare mở lại"))
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((granted ? Theme.success : Theme.primary).opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            granted = DiskExplorer.hasFullDiskAccess()
        }
    }

    private var names: String {
        guard !folders.isEmpty else {
            return L("Desktop, Documents and Downloads", "Desktop, Documents và Downloads")
        }
        let formatter = ListFormatter()
        formatter.locale = AppLanguage.resolved.locale
        let list = folders.map { URL(fileURLWithPath: $0).lastPathComponent }
        return formatter.string(from: list) ?? list.joined(separator: ", ")
    }
}
