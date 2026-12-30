import AppKit
import DiskCareCore
import SwiftUI

/// The Overview: the glowing ring of the disk, one sentence about it, the quick clean of Safe items, and the
/// map of what can be cleaned (abnormal tiles pulse). Abnormal items without a tile are listed under the hero.
struct OverviewView: View {
    @Bindable var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                ShownValue(read: { OverviewInputs(model) }) { inputs in
                    Hero(model: model, inputs: inputs)
                    SpaceMapSection(model: model, abnormalRows: inputs.abnormalRows)
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 22)
            .frame(maxWidth: 1180, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
    }
}

/// Everything the Overview shows, read in one place so a hidden Overview stops following it
/// (`ShownValue`); its views only use these values.
struct OverviewInputs {
    let status: DiskStatus
    let thresholdText: String?
    let shortTrendText: String?
    let trendText: String?
    let isFillingUp: Bool
    let freeBytes: Int64?
    let totalBytes: Int64?
    let purgeableBytes: Int64?
    let verdict: String
    let abnormalRows: [AppModel.AbnormalRow]
    let smartCleanBytes: Int64
    let safeCleanBytes: Int64
    let cachesMeasured: Bool
    let isCleaning: Bool
    /// The ring: projects, caches, Docker, the rest and free space (bytes); nil while the disk is not measured.
    let ring: [Int64]?
    let level: SpaceLevel

    @MainActor
    init(_ model: AppModel) {
        status = model.diskStatus
        thresholdText = model.thresholdText
        shortTrendText = model.shortTrendText
        trendText = model.trendText
        isFillingUp = model.isFillingUp
        freeBytes = model.freeBytes
        totalBytes = model.totalBytes
        purgeableBytes = model.purgeableBytes
        verdict = model.verdict
        abnormalRows = model.abnormalRows
        smartCleanBytes = model.smartCleanBytes
        safeCleanBytes = model.safeCleanBytes
        cachesMeasured = model.caches.report != nil
        isCleaning = model.isCleaning
        level = model.spaceLevel
        if let total = model.totalBytes, total > 0, model.spaceBreakdown != nil {
            ring = [MainSection.projects, .caches, .docker, .rest].map { model.size(of: $0) ?? 0 } + [model.freeBytes ?? 0]
        } else {
            ring = nil
        }
    }

    /// First line of the story: the state of the disk.
    var opening: String {
        switch level {
        case .critical: L("The disk is almost out of space.", "Ổ gần hết chỗ.")
        case .low: L("The disk is low on space.", "Ổ sắp đầy.")
        case .ok:
            if isFillingUp { L("The disk is filling up.", "Ổ đang đầy dần.") }
            // Next to a "Needs attention" pill: not "fine", the next line says what grew.
            else if !abnormalRows.isEmpty { L("The disk has room, but", "Ổ còn chỗ, nhưng") }
            else { L("The disk is fine.", "Ổ đang ổn.") }
        }
    }
}

// MARK: Hero

private struct Hero: View {
    let model: AppModel
    let inputs: OverviewInputs

    var body: some View {
        HStack(alignment: .center, spacing: 40) {
            DiskRing(inputs: inputs)
                .frame(width: 280, height: 280)
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    StatusPill(status: inputs.status).help(inputs.thresholdText ?? "")
                    if let trend = inputs.shortTrendText {
                        Text(trend).font(Theme.font(11)).monospacedDigit()
                            .foregroundStyle(inputs.isFillingUp ? Theme.abnormalText : Theme.mutedForeground)
                            .help(inputs.trendText ?? "")
                    }
                }
                headline
                if let detail = subline {
                    Text(detail).font(Theme.font(13)).foregroundStyle(Theme.mutedForeground)
                        .frame(maxWidth: 460, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 14) {
                    SmartCleanButton(model: model, bytes: inputs.smartCleanBytes, cachesMeasured: inputs.cachesMeasured, isCleaning: inputs.isCleaning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(inputs.smartCleanBytes > 0
                             ? L("Caches, Docker, idle build folders\nalways reviewed before deleting", "Cache, Docker, thư mục build cũ\nluôn xem lại trước khi xoá")
                             : L("Everything safe has been cleaned", "Đã dọn hết phần an toàn"))
                            .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).lineSpacing(2)
                        // The old Quick clean: Safe caches and the Docker build cache only.
                        if inputs.safeCleanBytes > 0 {
                            Button(L("Safe caches only · \(ByteFormat.string(inputs.safeCleanBytes))", "Chỉ cache an toàn · \(ByteFormat.string(inputs.safeCleanBytes))")) {
                                model.reviewQuickClean()
                            }
                            .buttonStyle(.link)
                            .font(Theme.font(11, .semibold))
                            .disabled(inputs.isCleaning)
                        }
                    }
                }
                .padding(.top, 4)
                // Running actions and the last notice, from the same activity center as the bottom bar.
                ActivityStatusLine(model: model)
                    .frame(maxWidth: 460, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Disk status", "Trạng thái ổ đĩa"))
    }

    /// "The disk is fine. / devdy just grew by 9.7 GB." with the name highlighted.
    private var headline: some View {
        let top = inputs.abnormalRows.first
        var text = AttributedString(inputs.opening)
        if let top {
            text += AttributedString("\n")
            var name = AttributedString(top.item?.name ?? top.title)
            name.foregroundColor = Theme.abnormalText
            text += name
            text += AttributedString(L(" just grew by \(ByteFormat.string(top.delta)).", " vừa phình thêm \(ByteFormat.string(top.delta))."))
        } else if inputs.isFillingUp, let trend = inputs.trendText {
            text += AttributedString("\n" + trend + ".")
        }
        return Text(text)
            .font(Theme.font(30, .heavy)).tracking(-0.4)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .help(inputs.verdict)
    }

    private var subline: String? {
        if let top = inputs.abnormalRows.first {
            return top.detail + (inputs.abnormalRows.count > 1
                ? L(" · \(inputs.abnormalRows.count) abnormal items in all, marked in orange below.", " · tổng cộng \(inputs.abnormalRows.count) mục bất thường, đánh dấu cam bên dưới.")
                : L(". It is marked in orange below.", ". Mục này được đánh dấu cam bên dưới."))
        }
        return inputs.verdict
    }
}

/// Free space as a segmented ring of the category colors, on a soft blurred halo, with a light that sweeps
/// around it. Halo and sweep are bitmaps drawn once (`AmbientArt`); only the sweep's rotation animates.
private struct DiskRing: View {
    let inputs: OverviewInputs
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let values = inputs.ring ?? [0, 0, 0, 0, 1]
        let total = max(1, Double(values.reduce(0, +)))
        let colors: [Color] = [Theme.projects, Theme.caches, Theme.docker, Theme.rest, Theme.free]
        ZStack {
            AmbientArtLayer(kind: .halo(segments: haloSegments(values, total: total)))
                .padding(-10)
                .opacity(0.75)
            // The ring: one arc per category, clockwise from 12 o'clock.
            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                let start = values.prefix(index).reduce(0, +)
                Circle()
                    .trim(from: Double(start) / total, to: Double(start + value) / total)
                    .stroke(colors[index], style: StrokeStyle(lineWidth: 35, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
                    .padding(27.5)
            }
            AmbientArtLayer(kind: .sweep(innerFraction: 95.0 / 130.0), animation: .rotate(period: 6))
                .padding(10)
            // Center disk with the free space.
            Circle()
                .fill(RadialGradient(colors: [Theme.primary.opacity(colorScheme == .dark ? 0.22 : 0.12), Theme.background.opacity(0.95)],
                                     center: UnitPoint(x: 0.5, y: 0.35), startRadius: 0, endRadius: 100))
                .overlay(Circle().strokeBorder(Theme.glassBorder, lineWidth: 1))
                .padding(40)
            VStack(spacing: 0) {
                Text(inputs.freeBytes.map { Self.number($0) } ?? "–")
                    .font(.system(size: 54, weight: .heavy)).tracking(-2)
                    .foregroundStyle(LinearGradient(colors: colorScheme == .dark ? [.white, Color(nsColor: NSColor(hex: 0xB9B4FF))]
                                                                                 : [Theme.foreground, Theme.primary],
                                                    startPoint: .top, endPoint: .bottom))
                    .monospacedDigit()
                Text(caption).font(Theme.font(13)).foregroundStyle(Theme.mutedForeground).padding(.top, -4)
            }
        }
        .help(inputs.purgeableBytes.map { L("+\(ByteFormat.string($0)) purgeable (not counted as free)", "+\(ByteFormat.string($0)) có thể giải phóng (không tính là trống)") } ?? "")
        .accessibilityElement()
        .accessibilityLabel(accessibilityText)
    }

    /// "179" of "179 GB": the unit goes under the number.
    private static func number(_ bytes: Int64) -> String {
        String(ByteFormat.string(bytes).split(separator: " ").first ?? "")
    }

    private var caption: String {
        let unit = inputs.freeBytes.map { ByteFormat.string($0).split(separator: " ").last.map(String.init) ?? "" } ?? ""
        let total = inputs.totalBytes.map(ByteFormat.string) ?? "–"
        return L("\(unit) free / \(total)", "\(unit) trống / \(total)")
    }

    private var accessibilityText: String {
        let free = inputs.freeBytes.map(ByteFormat.string) ?? "–", total = inputs.totalBytes.map(ByteFormat.string) ?? "–"
        let parts = zip([MainSection.projects, .caches, .docker, .rest], inputs.ring ?? []).map { "\($0.title) \(ByteFormat.string($1))" }
        return L("\(free) free of \(total). ", "Còn trống \(free) trên \(total). ") + parts.joined(separator: ", ")
    }

    /// Halo colors (RGBA, the dark palette is brighter) and their share of the turn.
    private func haloSegments(_ values: [Int64], total: Double) -> [AmbientArt.Key.Segment] {
        let dark = colorScheme == .dark
        let rgba: [UInt32] = dark
            ? [0x818CF8FF, 0x2DD4BFFF, 0xC084FCFF, 0x475077FF, 0xFFFFFF10]
            : [0x6366F1B0, 0x14B8A6B0, 0xA855F7B0, 0xA3A8BF80, 0x10132A08]
        return zip(rgba, values).map { AmbientArt.Key.Segment(rgba: $0, fraction: (Double($1) / total * 1000).rounded() / 1000) }
    }
}

/// "Smart Clean X GB": everything safe enough (`SmartCleanPlanner`), always reviewed first. A gradient button
/// with a light stripe crossing it every few seconds.
struct SmartCleanButton: View {
    let model: AppModel
    let bytes: Int64
    let cachesMeasured: Bool
    let isCleaning: Bool

    var body: some View {
        Button {
            model.reviewSmartClean()
        } label: {
            Label(bytes > 0 ? L("Smart Clean \(ByteFormat.string(bytes))", "Dọn thông minh \(ByteFormat.string(bytes))")
                            : (!cachesMeasured ? L("Measuring caches…", "Đang đo cache…") : L("Nothing to clean", "Không có gì cần dọn")),
                  systemImage: "sparkle")
                .font(Theme.font(15, .bold))
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(GlowButtonStyle(shimmers: bytes > 0))
        .disabled(bytes == 0 || isCleaning)
    }
}

/// The hero button: indigo → violet → cyan gradient, glow and a shimmer while enabled.
struct GlowButtonStyle: ButtonStyle {
    var shimmers = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        configuration.label
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .frame(height: 46)
            .background {
                shape.fill(LinearGradient(stops: [.init(color: Color(nsColor: NSColor(hex: 0x6D5DFC)), location: 0),
                                                  .init(color: Color(nsColor: NSColor(hex: 0x8B5CF6)), location: 0.5),
                                                  .init(color: Color(nsColor: NSColor(hex: 0x22D3EE)), location: 1.4)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay {
                if shimmers, isEnabled {
                    AmbientArtLayer(kind: .stripe, animation: .shimmer(period: 3.2), stripeFraction: 0.4)
                        .clipShape(shape)
                }
            }
            .overlay(shape.strokeBorder(.white.opacity(0.25), lineWidth: 1).blendMode(.plusLighter))
            .shadow(color: Color(nsColor: NSColor(hex: 0x6D5DFC, alpha: isEnabled ? 0.45 : 0)), radius: 15, y: 10)
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.5)
            .contentShape(shape)
    }
}

// MARK: Space map

/// The map, built off the main thread whenever what it shows changes, and the abnormal items it has no
/// tile for.
private struct SpaceMapSection: View {
    let model: AppModel
    let abnormalRows: [AppModel.AbnormalRow]
    @State private var map: SpaceMap?

    var body: some View {
        ShownValue(read: { SpaceMapKey(model) }) { content(key: $0) }
    }

    private func content(key: SpaceMapKey) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            let uncovered = abnormalRows.filter { map?.uncoveredAbnormalIDs.contains($0.id) ?? true }
            if !uncovered.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(L("Abnormal · \(uncovered.count)", "Tăng bất thường · \(uncovered.count)"))
                    ForEach(uncovered) { AbnormalRowView(model: model, row: $0) }
                }
            }
            if let map, !map.tiles.isEmpty {
                SpaceMapView(model: model, map: map)
            }
        }
        .task(id: key) {
            let inputs = SpaceMap.inputs(model)
            let built = await Task.detached(priority: .userInitiated) { SpaceMap.build(inputs) }.value
            // A newer key started its own build meanwhile.
            guard !Task.isCancelled else { return }
            if built != map { map = built }
        }
    }
}

/// Changes when the map would: a new report, cache or Docker scan, abnormal rows, settings or language.
private struct SpaceMapKey: Hashable {
    let revision: Int
    let caches: Date?
    let cacheBytes: Int64
    let docker: Date?
    let abnormal: [String: Int64]
    let language: AppLanguage
    /// Stale worktree counts on the tiles follow it.
    let idleDays: Int

    @MainActor
    init(_ model: AppModel) {
        revision = model.projects.key.revision
        caches = model.caches.report?.scannedAt
        cacheBytes = model.caches.report?.totalBytes ?? 0
        docker = model.dockerReport?.scannedAt
        abnormal = Dictionary(model.abnormalRows.map { ($0.id, $0.delta) }, uniquingKeysWith: { a, _ in a })
        language = AppLanguage.resolved
        idleDays = model.settings.idleDays
    }
}

/// An abnormal item: warning icon (with a label), what and why, how much, Show and Ignore.
struct AbnormalRowView: View {
    let model: AppModel
    let row: AppModel.AbnormalRow
    var compact = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: compact ? 12 : 14, weight: .semibold))
                .foregroundStyle(Theme.abnormal)
                .frame(width: compact ? 24 : 32, height: compact ? 24 : 32)
                .background(Theme.abnormalSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityLabel(L("Abnormal", "Bất thường"))
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(Theme.font(13, .semibold)).lineLimit(1).truncationMode(.middle)
                Text(row.detail).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                    .lineLimit(compact ? 1 : 2).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Text(signedBytes(row.delta)).font(Theme.mono(13, .semibold)).foregroundStyle(Theme.abnormalText)
            if !compact {
                Button(L("Show", "Xem")) { model.show(row) }
                    .controlSize(.small)
                    .secondaryActionStyle()
                Button(L("Ignore", "Bỏ qua")) { model.ignore(row) }
                    .controlSize(.small)
                    .buttonStyle(ThemeButtonStyle(kind: .ghost))
                    .help(L("Hide until it grows further", "Ẩn cho tới khi tăng thêm"))
            }
        }
        .padding(.vertical, compact ? 8 : 12)
        .padding(.horizontal, compact ? 10 : 14)
        .contentSurface(cornerRadius: compact ? 10 : 14)
        .accessibilityElement(children: .combine)
    }
}
