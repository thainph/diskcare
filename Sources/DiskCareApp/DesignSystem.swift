import AppKit
import DiskCareCore
import SwiftUI

/// One color per source, used consistently in the sidebar and the breakdown bar.
enum SpaceSource {
    case projects, caches, docker

    var color: Color {
        switch self {
        case .projects: Color(red: 0.04, green: 0.39, blue: 0.81)
        case .caches: Color(red: 0.05, green: 0.58, blue: 0.53)
        case .docker: Color(red: 0.49, green: 0.23, blue: 0.93)
        }
    }
}

/// Card container with an optional title, used for content blocks in the main window. Content sits on
/// an opaque layer so text keeps its contrast whatever is behind the window.
struct Card<Content: View>: View {
    var title: String?
    var systemImage: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Label {
                    Text(title).font(.headline)
                } icon: {
                    if let systemImage { Image(systemName: systemImage).foregroundStyle(.secondary) }
                }
            }
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentSurface(cornerRadius: Metrics.cardRadius)
    }
}

/// Fixed, opaque colors for content. The window itself is never translucent: what is behind it
/// (other apps, the wallpaper, an inactive window) must not change how the page looks.
enum Palette {
    static let pageBackground = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.115, alpha: 1) : NSColor(red: 0.953, green: 0.957, blue: 0.965, alpha: 1)
    })

    static let card = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.175, alpha: 1) : .white
    })
}

enum Metrics {
    static let cardRadius: CGFloat = 18
    static let pagePadding: CGFloat = 24
}

extension View {
    /// Solid-enough surface for readable content (cards, lists).
    func contentSurface(cornerRadius: CGFloat = Metrics.cardRadius) -> some View {
        background(Palette.card, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(.separator.opacity(0.5), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
    }

    /// The page's main action: the system's accent-colored button. (`.glassProminent` turns
    /// near-black when disabled and loses the accent color on content backgrounds.)
    func primaryActionStyle() -> some View {
        buttonStyle(.borderedProminent).tint(.accentColor)
    }

    func secondaryActionStyle() -> some View {
        buttonStyle(.bordered)
    }

    /// Marks a view that shows the scan progress on screen, so the scan refreshes its detail line.
    func followsScanProgress(_ model: AppModel) -> some View {
        onAppear { model.scanProgressViewers += 1 }
            .onDisappear { model.scanProgressViewers = max(0, model.scanProgressViewers - 1) }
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

/// Disk state in words and color (color never alone).
struct StatusPill: View {
    let status: DiskStatus

    init(status: DiskStatus) {
        self.status = status
    }

    init(level: SpaceLevel) {
        status = DiskStatus(level: level)
    }

    var body: some View {
        Text(status.title)
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }

    var color: Color { status.color }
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
            Circle().stroke(.quaternary, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(StatusPill(level: level).color.gradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if showsLabel {
                VStack(spacing: 0) {
                    Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                        .font(.system(size: size * 0.18, weight: .bold, design: .rounded))
                    Text(L("free", "trống")).font(.caption).foregroundStyle(.secondary)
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
                .foregroundStyle(isError ? .orange : .green)
            Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let onDismiss {
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(L("Dismiss", "Đóng"))
            }
        }
        .padding(10)
        .background((isError ? Color.orange : Color.green).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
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
                    Text("· \(status.detail)").foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("\(status.step)/\(status.totalSteps)").foregroundStyle(.tertiary).monospacedDigit()
            }
            .font(compact ? .caption : .callout)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("Scan step \(status.step) of \(status.totalSteps): \(status.title)",
                              "Bước quét \(status.step)/\(status.totalSteps): \(status.title)"))
    }
}
