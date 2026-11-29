import AppKit
import Charts
import DiskCareCore
import SwiftUI

/// Three cards, top to bottom: how the disk is doing, what changed and what to clean.
struct OverviewView: View {
    @Bindable var model: AppModel

    var body: some View {
        Page {
            if let status = model.scanStatus {
                Card { ScanStatusView(status: status) }
            }
            if let message = model.lastCleanupMessage {
                StatusBanner(message: message, isError: message.contains(L("Failed", "Lỗi"))) { model.dismissCleanupMessage() }
            }
            StatusCard(model: model)
            ChangesCard(model: model)
            CleanUpCard(model: model)
        }
    }
}

// MARK: Status

/// "How is it going": status, trend, free space, one verdict sentence, the last week and where the space is.
private struct StatusCard: View {
    let model: AppModel
    @ScaledMetric(relativeTo: .largeTitle) private var heroSize: CGFloat = 44

    var body: some View {
        Card {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(L("Status", "Đang thế nào")).font(.headline).accessibilityAddTraits(.isHeader)
                StatusPill(status: model.diskStatus)
                    .help(model.thresholdText ?? "")
                if let trend = model.shortTrendText {
                    Text(trend).font(.callout.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(model.isFillingUp ? Color.orange : .secondary)
                        .help(model.trendText ?? "")
                }
                Spacer()
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 24) {
                    summary.frame(maxWidth: .infinity, alignment: .leading)
                    WeekSparkline(model: model).frame(width: 300)
                }
                VStack(alignment: .leading, spacing: 12) {
                    summary
                    WeekSparkline(model: model)
                }
            }
            Divider()
            SpaceBreakdown(model: model)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Disk status", "Trạng thái ổ đĩa"))
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.freeBytes.map(ByteFormat.string) ?? "–")
                    .font(.system(size: heroSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                if let total = model.totalBytes {
                    Text(L("free / \(ByteFormat.string(total))", "trống / \(ByteFormat.string(total))"))
                        .font(.title3).foregroundStyle(.secondary)
                }
            }
            .help(purgeableHelp)
            Text(model.verdict)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var purgeableHelp: String {
        var text = L("Purgeable: space macOS frees on demand (snapshots, iCloud copies). Not counted as free.",
                     "Có thể giải phóng: chỗ macOS tự giải phóng khi cần (snapshot, bản sao iCloud). Không tính là trống.")
        if let purgeable = model.purgeableBytes {
            text = L("+\(ByteFormat.string(purgeable)) purgeable. ", "+\(ByteFormat.string(purgeable)) có thể giải phóng. ") + text
        }
        return text
    }
}

/// Free space over the last 7 days with the warning level, small enough to sit beside the verdict.
private struct WeekSparkline: View {
    let model: AppModel

    var body: some View {
        let start = Date().addingTimeInterval(-7 * 86_400)
        let points = FreeSpaceHistory.points(model.growth.freeHistory.filter { $0.date >= start }, maximum: 120)
        VStack(alignment: .leading, spacing: 4) {
            if points.count > 1 {
                chart(points)
            } else {
                Text(L("The last 7 days appear once DiskCare has measured free space for a few hours.",
                       "7 ngày gần nhất sẽ hiện sau vài giờ DiskCare đo dung lượng trống."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// "7 days ago", or the first sample's day when measuring started later.
    private func startLabel(_ points: [FreeSpaceHistory.Point]) -> String {
        guard let first = points.first?.date, first > Date().addingTimeInterval(-6 * 86_400) else { return L("7 days ago", "7 ngày trước") }
        return L("since \(FreeSpaceHistory.day(first))", "từ \(FreeSpaceHistory.day(first))")
    }

    private func chart(_ points: [FreeSpaceHistory.Point]) -> some View {
        let warning = model.totalBytes.map { model.settings.spaceThresholds.lowBytes(total: $0) }
        let highest = max(points.map(\.freeBytes).max() ?? 0, warning ?? 0)
        return VStack(alignment: .leading, spacing: 2) {
            Chart {
                ForEach(points, id: \.date) { point in
                    AreaMark(x: .value(L("Date", "Ngày"), point.date), y: .value(L("Free", "Trống"), Double(point.freeBytes) / 1e9))
                        .foregroundStyle(.linearGradient(colors: [.accentColor.opacity(0.22), .clear], startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value(L("Date", "Ngày"), point.date), y: .value(L("Free", "Trống"), Double(point.freeBytes) / 1e9))
                        .foregroundStyle(Color.accentColor)
                        .interpolationMethod(.monotone)
                }
                if let warning {
                    RuleMark(y: .value(L("Warning level", "Ngưỡng cảnh báo"), Double(warning) / 1e9))
                        .foregroundStyle(.orange)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }
            }
            .chartYScale(domain: 0...max(1, Double(highest) / 1e9 * 1.15))
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(height: 56)
            HStack {
                Text(startLabel(points))
                Spacer()
                if let warning {
                    Text(L("- - warn at \(ByteFormat.string(warning))", "- - cảnh báo ở \(ByteFormat.string(warning))")).foregroundStyle(.orange)
                }
                Spacer()
                Text(L("now", "hiện tại"))
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement()
        .accessibilityLabel(L("Free space, last 7 days", "Dung lượng trống, 7 ngày qua"))
        .accessibilityValue(points.first.map { first in
            L("From \(ByteFormat.string(first.freeBytes)) to \(ByteFormat.string(points.last?.freeBytes ?? 0))",
              "Từ \(ByteFormat.string(first.freeBytes)) đến \(ByteFormat.string(points.last?.freeBytes ?? 0))")
        } ?? "")
    }
}

/// "Where your space is": one stacked bar for the whole disk; the legend shows each part's growth.
private struct SpaceBreakdown: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(L("Where your space is", "Dung lượng nằm ở đâu")).font(.subheadline.weight(.semibold))
                if let days = model.growth.feed?.days {
                    Text(L("change over \(days) days", "thay đổi \(days) ngày")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let segments = model.spaceBreakdown {
                bar(segments)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 18)], alignment: .leading, spacing: 8) {
                    ForEach(segments) { legend($0) }
                }
                if model.explain.explanation == nil {
                    Text(L("Applications and the rest of your home folder count as “System & not measured” until you explain the rest.",
                           "Ứng dụng và phần còn lại của thư mục nhà được tính vào “Hệ thống & chưa đo” cho tới khi bạn giải thích phần còn lại."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(L("Measuring the disk…", "Đang đo ổ đĩa…")).foregroundStyle(.secondary)
            }
        }
    }

    /// The category that grew the most: orange and bold in the legend.
    private var largestGrower: GrowthCategory? {
        guard let deltas = model.growth.feed?.categoryDeltas else { return nil }
        return deltas.filter { $0.value > 0 }.max { $0.value < $1.value }?.key
    }

    private func bar(_ segments: [SpaceSegment]) -> some View {
        let total = max(1, segments.reduce(Int64(0)) { $0 + $1.bytes })
        let visible = segments.filter { $0.bytes > 0 }
        return GeometryReader { geometry in
            let gaps = CGFloat(max(0, visible.count - 1)) * 2
            HStack(spacing: 2) {
                ForEach(visible) { segment in
                    swatch(segment)
                        .frame(width: max(1, (geometry.size.width - gaps) * CGFloat(segment.bytes) / CGFloat(total)))
                        .help("\(segment.title) · \(ByteFormat.string(segment.bytes))")
                }
            }
        }
        .frame(height: 22)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement()
        .accessibilityLabel(L("Disk usage by category", "Dung lượng theo nhóm"))
        .accessibilityValue(visible.map { "\($0.title) \(ByteFormat.string($0.bytes))" }.joined(separator: ", "))
    }

    private func legend(_ segment: SpaceSegment) -> some View {
        let isLargest = segment.growthCategory != nil && segment.growthCategory == largestGrower
        return HStack(spacing: 8) {
            swatch(segment)
                .frame(width: 10, height: 10)
                .clipShape(RoundedRectangle(cornerRadius: 3))
            Text(segment.title).lineLimit(1)
            Spacer(minLength: 4)
            Text(ByteFormat.string(segment.bytes)).fontWeight(.semibold).monospacedDigit()
            if let delta = delta(segment) {
                Text(delta)
                    .font(.caption.weight(isLargest ? .bold : .regular)).monospacedDigit()
                    .foregroundStyle(isLargest ? Color.orange : .secondary)
                    .frame(minWidth: 64, alignment: .trailing)
            }
        }
        .font(.callout)
        .help(segment.help)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isLargest ? L("grew the most", "tăng nhiều nhất") : "")
    }

    /// "▲ +12.0 GB" from the feed; "—" for applications; the free-space change for Free.
    private func delta(_ segment: SpaceSegment) -> String? {
        guard let feed = model.growth.feed else { return nil }
        let bytes: Int64
        switch segment.kind {
        case .applications: return "—"
        case .free: bytes = -feed.freeSpaceDrop
        default: bytes = segment.growthCategory.flatMap { feed.categoryDeltas[$0] } ?? 0
        }
        if abs(bytes) < 50_000_000 { return "—" }
        return (bytes > 0 ? "▲ " : "▼ ") + signedBytes(bytes)
    }

    @ViewBuilder
    private func swatch(_ segment: SpaceSegment) -> some View {
        Rectangle().fill(segment.color)
            .overlay { if segment.isHatched { Hatch() } }
    }
}

/// Diagonal stripes marking unmeasured space.
private struct Hatch: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 6
            }
            context.stroke(path, with: .color(Color.primary.opacity(0.12)), lineWidth: 2)
        }
    }
}

// MARK: What changed

/// Every item that grew over the period at the chosen sensitivity, reconciled with the drop in free space.
private struct ChangesCard: View {
    @Bindable var model: AppModel

    var body: some View {
        @Bindable var settings = model.settings
        let sensitivity = settings.growthSensitivity
        Card {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    title
                    Spacer(minLength: 8)
                    SensitivityPicker(sensitivity: $settings.growthSensitivity)
                }
                VStack(alignment: .leading, spacing: 10) {
                    title
                    SensitivityPicker(sensitivity: $settings.growthSensitivity)
                }
            }
            if let feed = model.growth.feed, let visible = model.growth.visible(at: sensitivity) {
                ReconciliationStrip(feed: feed, sensitivity: sensitivity)
                VStack(spacing: 0) {
                    ForEach(visible.shown) { item in
                        GrowthFeedRow(item: item, sensitivity: sensitivity, actionTitle: model.actionTitle(for: item), perform: { model.perform(item) },
                                      ignore: { model.growth.acknowledge(item) })
                        Divider()
                    }
                    UnexplainedRow(bytes: feed.freeSpaceCoversBaseline ? feed.unexplainedBytes : nil,
                                   excludedFolders: settings.excludedFolders.count) { model.explainTheRest() }
                }
                footer(visible)
            } else {
                Label(L("DiskCare compares scans a few days apart. Changes appear after the next scans; free space is measured every 15 minutes meanwhile.",
                        "DiskCare so sánh các lần quét cách nhau vài ngày. Biến động sẽ hiện sau vài lần quét tới; trong lúc đó dung lượng trống vẫn được đo mỗi 15 phút."),
                      systemImage: "clock")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.growth.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
            }
        }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L("What changed · \(model.growth.days) days", "Biến động \(model.growth.days) ngày")).font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(L("What is filling the disk", "Cái gì làm đầy ổ")).font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func footer(_ visible: GrowthFeed.Visible) -> some View {
        if !visible.hidden.isEmpty {
            HStack(spacing: 8) {
                Text(L("\(visible.hidden.count) items below the threshold · total \(signedBytes(visible.hiddenBytes)) (still counted in the reconciliation)",
                       "\(visible.hidden.count) mục nhỏ hơn ngưỡng · tổng \(signedBytes(visible.hiddenBytes)) (vẫn tính trong đối soát)"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(L("Show all", "Hiện tất cả")) { model.settings.growthSensitivity = .verySensitive }
                    .buttonStyle(.link).font(.caption)
                    .disabled(model.settings.growthSensitivity == .verySensitive)
            }
        }
        if !visible.dismissed.isEmpty {
            HStack(spacing: 8) {
                Text(L("\(visible.dismissed.count) ignored items · they come back if they grow further",
                       "\(visible.dismissed.count) mục đã bỏ qua · sẽ hiện lại nếu tăng thêm"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(L("Show again", "Hiện lại")) { model.growth.clearAcknowledgements() }
                    .buttonStyle(.link).font(.caption)
            }
        }
    }
}

/// Five levels, from every 100 MB to large jumps only.
struct SensitivityPicker: View {
    @Binding var sensitivity: GrowthSensitivity

    var body: some View {
        HStack(spacing: 8) {
            Text(L("Sensitivity", "Độ nhạy")).font(.callout).foregroundStyle(.secondary).fixedSize()
            Picker(L("Sensitivity", "Độ nhạy"), selection: $sensitivity) {
                ForEach(GrowthSensitivity.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
    }
}

extension GrowthSensitivity {
    var title: String {
        switch self {
        case .verySensitive: L("Very sensitive", "Rất nhạy")
        case .sensitive: L("Sensitive", "Nhạy")
        case .balanced: L("Balanced", "Cân bằng")
        case .low: L("Low", "Ít")
        case .largeOnly: L("Large only", "Chỉ mức lớn")
        }
    }
}

/// Free-space drop = growth with a known source + growth without one. Green: nothing is hidden.
private struct ReconciliationStrip: View {
    let feed: GrowthFeed
    let sensitivity: GrowthSensitivity

    var body: some View {
        let reconciled = feed.isReconciled
        let color: Color = reconciled ? .green : .orange
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: reconciled ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(balance).font(.callout.weight(.medium)).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                Text(L("Showing items that grew ≥ \(ByteFormat.string(sensitivity.listMinimumBytes)) and every abnormal growth.",
                       "Đang hiện mục tăng ≥ \(ByteFormat.string(sensitivity.listMinimumBytes)) và mọi mục tăng bất thường."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    /// Why it may not add up: " Caches measured only since 28 Nov; earlier changes there cannot be attributed."
    private var shortHistoryNote: String {
        guard let start = feed.shortHistory.values.max() else { return "" }
        let names = feed.shortHistory.keys.map(\.title).sorted().joined(separator: ", ")
        let date = start.formatted(.dateTime.day().month(.abbreviated))
        return L(" \(names) measured only since \(date); earlier changes there cannot be attributed.",
                 " \(names) mới được đo từ \(date); thay đổi trước đó chưa quy được nguồn.")
    }

    /// `drop = grown − shrunk + unknown` when it adds up; otherwise what is missing or how far off it is.
    private var balance: String {
        let drop = feed.freeSpaceDrop, grown = feed.grownBytes, shrunk = feed.shrunkBytes, unknown = feed.unexplainedBytes
        let days = feed.days
        guard feed.freeSpaceCoversBaseline else {
            return L("Not enough free-space data for \(days) days to reconcile yet. Items grew \(signedBytes(grown)).",
                     "Chưa đủ dữ liệu dung lượng trống cho \(days) ngày để đối soát. Các mục tăng \(signedBytes(grown)).")
        }
        let shrank = shrunk > 0 ? L(" − \(ByteFormat.string(shrunk)) shrank or cleaned", " − \(ByteFormat.string(shrunk)) nhỏ đi hoặc đã dọn") : ""
        guard feed.isReconciled else {
            let gap = ByteFormat.string(abs(feed.reconciliationGap))
            let change = drop >= 0 ? L("fell \(ByteFormat.string(drop))", "giảm \(ByteFormat.string(drop))")
                                   : L("grew \(ByteFormat.string(-drop))", "tăng \(ByteFormat.string(-drop))")
            let text = L("Doesn't add up: free space \(change) but items changed \(signedBytes(grown))\(shrank); \(gap) apart.",
                         "Chưa khớp: trống \(change) nhưng các mục thay đổi \(signedBytes(grown))\(shrank); lệch \(gap).")
            return text + shortHistoryNote
        }
        if drop <= 0 {
            return L("Reconciled: free space grew \(ByteFormat.string(-drop)); items grew \(signedBytes(grown))\(shrank).",
                     "Đối soát đủ: trống tăng \(ByteFormat.string(-drop)); các mục tăng \(signedBytes(grown))\(shrank).")
        }
        return L("Reconciled: free space fell \(ByteFormat.string(drop)) = \(ByteFormat.string(grown)) grew\(shrank) + \(ByteFormat.string(unknown)) unknown",
                 "Đối soát đủ: trống giảm \(ByteFormat.string(drop)) = \(ByteFormat.string(grown)) tăng\(shrank) + \(ByteFormat.string(unknown)) chưa rõ")
    }
}

/// One growing item: category stripe, title and chip, path and sizes, why it is flagged, the delta and its action.
struct GrowthFeedRow: View {
    let item: GrowthFeedItem
    let sensitivity: GrowthSensitivity
    /// Overrides the item's own label when the app routes the action elsewhere.
    var actionTitle: String?
    let perform: () -> Void
    var ignore: (() -> Void)?
    /// A repository row shows the rows it groups.
    @State private var showsChildren = false

    var body: some View {
        let abnormal = item.isAbnormal(at: sensitivity)
        VStack(alignment: .leading, spacing: 0) {
            row(abnormal: abnormal)
            if showsChildren, let children = item.repository?.children {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(children) { child in
                        HStack(spacing: 8) {
                            Text(child.displayTitle).lineLimit(1).truncationMode(.middle)
                            Text(child.path.map { shortPath($0) } ?? child.displayDetail)
                                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                .help(child.path ?? child.displayDetail)
                            Spacer(minLength: 8)
                            Text(signedBytes(child.delta)).monospacedDigit()
                        }
                        .font(.caption)
                    }
                }
                .padding(.leading, 26)
                .padding(.trailing, 10)
                .padding(.bottom, 8)
            }
        }
        .background(abnormal ? Color.orange.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func row(abnormal: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            RoundedRectangle(cornerRadius: 2).fill(item.category.color).frame(width: 4).padding(.vertical, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.displayTitle).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        .italic(item.isRemainder)
                    Badge(text: item.category.title, color: item.category.color)
                }
                Text("\(item.displayDetail) · \(item.changeText)")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    .lineLimit(1).truncationMode(.middle)
                    .help(item.path ?? item.displayDetail)
                if let reason = item.reasonText {
                    Text(reason).font(.caption.weight(abnormal ? .semibold : .regular))
                        .foregroundStyle(abnormal ? Color.orange : .secondary)
                }
                if let children = item.repository?.children {
                    Button {
                        showsChildren.toggle()
                    } label: {
                        Label(showsChildren ? L("Hide \(children.count) items", "Ẩn \(children.count) mục")
                                            : L("Show \(children.count) items", "Xem \(children.count) mục"),
                              systemImage: showsChildren ? "chevron.down" : "chevron.right")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }
            Spacer(minLength: 8)
            if abnormal {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .help(L("Abnormal growth", "Tăng bất thường"))
                    .accessibilityLabel(L("Abnormal growth", "Tăng bất thường"))
            }
            Text(signedBytes(item.delta))
                .font(.body.weight(.bold)).monospacedDigit()
                .foregroundStyle(abnormal ? Color.orange : .primary)
                .frame(minWidth: 76, alignment: .trailing)
            Button(actionTitle ?? item.actionTitle, action: perform)
                .controlSize(.small)
                .secondaryActionStyle()
                .accessibilityHint(item.displayTitle)
            if let ignore {
                Button(L("Ignore", "Bỏ qua"), action: ignore)
                    .controlSize(.small)
                    .buttonStyle(.borderless)
                    .help(L("Hide until it grows further", "Ẩn cho tới khi tăng thêm"))
                    .accessibilityHint(item.displayTitle)
            }
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 10)
    }
}

/// Always present: lost free space no item explains, and the way to find it.
private struct UnexplainedRow: View {
    /// nil when free space is not known over the whole window: the remainder cannot be computed.
    let bytes: Int64?
    /// Folders the user excluded from scanning: what changes there lands here.
    var excludedFolders = 0
    let explain: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.4)).frame(width: 4).padding(.vertical, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(L("Unknown source", "Không rõ nguồn")).font(.body.weight(.semibold))
                Text(L("Free space lost that no scanned item accounts for: files outside projects and caches, system data, snapshots.",
                       "Dung lượng trống bị mất mà không mục đã quét nào giải thích: file ngoài dự án và cache, dữ liệu hệ thống, snapshot.")
                     + (excludedFolders > 0
                        ? L(" Includes the \(excludedFolders) folders you excluded from scanning.", " Gồm cả \(excludedFolders) thư mục bạn đã loại trừ khỏi việc quét.")
                        : ""))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(bytes.map { $0 > 0 ? signedBytes($0) : ByteFormat.string(0) } ?? "—")
                .font(.body.weight(.bold)).monospacedDigit()
                .frame(minWidth: 76, alignment: .trailing)
            Button(L("Find the source", "Tìm nguồn"), action: explain)
                .controlSize(.small)
                .secondaryActionStyle()
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 10)
    }
}

// MARK: Clean up

/// One ranked list of what to clean, safe rows preselected; one button opens the review sheet.
private struct CleanUpCard: View {
    @Bindable var model: AppModel

    var body: some View {
        let rows = model.cleanupSuggestions()
        let picked = rows.filter { model[overviewPick: $0.pick] }
        let pickedBytes = picked.reduce(Int64(0)) { $0 + $1.bytes }
        let abnormal = model.abnormalGrowthIDs
        Card {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Clean up", "Nên dọn")).font(.headline).accessibilityAddTraits(.isHeader)
                    Text(L("Ranked by size and safety", "Xếp theo dung lượng và độ an toàn")).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    model.review(picked)
                } label: {
                    Text(picked.isEmpty ? L("Pick items to clean", "Chọn mục để dọn")
                                        : L("Clean \(ByteFormat.string(pickedBytes)) selected", "Dọn \(ByteFormat.string(pickedBytes)) đã chọn"))
                        .padding(.horizontal, 4)
                }
                .primaryActionStyle()
                .controlSize(.large)
                .disabled(picked.isEmpty || model.isCleaning || model.isScanning)
            }
            if rows.isEmpty {
                Label(model.isScanning || model.caches.report == nil
                      ? L("Looking for space to free…", "Đang tìm chỗ có thể giải phóng…")
                      : L("Nothing to clean right now.", "Hiện không có gì cần dọn."),
                      systemImage: model.isScanning ? "hourglass" : "checkmark.seal")
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Divider() }
                        CleanupSuggestionRow(row: row, isPicked: $model[overviewPick: row.pick],
                                             grewAbnormally: !row.growthIDs.isDisjoint(with: abnormal),
                                             review: row.opensReview ? { model.review([row]) } : nil)
                    }
                }
            }
            HStack(spacing: 8) {
                Text(L("“Safe” items are preselected. There is always a review step before anything is deleted.",
                       "Mục “An toàn” được chọn sẵn. Luôn có bước xem lại trước khi xoá."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(L("See all \(model.detailsItemCount) items →", "Xem tất cả \(model.detailsItemCount) mục →")) {
                    model.showDetails(.all, search: "")
                }
                .buttonStyle(.link)
            }
        }
    }
}

private struct CleanupSuggestionRow: View {
    let row: CleanupSuggestion
    @Binding var isPicked: Bool
    let grewAbnormally: Bool
    var review: (() -> Void)?

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Toggle(isOn: $isPicked) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel(row.title)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.title).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Badge(text: row.tier.title, color: row.tier.color)
                    if grewAbnormally {
                        Badge(text: L("just grew abnormally", "vừa tăng bất thường"), color: .orange, systemImage: "exclamationmark.triangle.fill")
                    }
                }
                Text(row.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    .help(row.detail)
            }
            Spacer(minLength: 8)
            if let review {
                Button(L("Review…", "Xem lại…"), action: review)
                    .controlSize(.small)
                    .secondaryActionStyle()
            }
            Text(ByteFormat.string(row.bytes)).font(.body.weight(.semibold)).monospacedDigit()
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture { isPicked.toggle() }
    }
}
