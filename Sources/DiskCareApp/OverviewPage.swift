import AppKit
import DiskCareCore
import SwiftUI

/// One status card: how the disk is doing, one quick clean of Safe items, what grew abnormally, and the
/// breakdown bar that leads to each page.
struct OverviewView: View {
    @Bindable var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ScanStatusCard(model: model)
                StatusCard(model: model)
            }
            .padding(Metrics.pagePadding)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The running scan, step by step; only this view follows its progress.
private struct ScanStatusCard: View {
    let model: AppModel
    @Environment(\.isPageVisible) private var isVisible

    var body: some View {
        if isVisible, let status = model.scanStatus {
            Card { ScanStatusView(status: status) }
                .followsScanProgress(model)
        }
    }
}

private struct StatusCard: View {
    let model: AppModel
    @ScaledMetric(relativeTo: .largeTitle) private var heroSize: CGFloat = 52

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 24) {
                summary.frame(maxWidth: .infinity, alignment: .leading)
                QuickCleanButton(model: model).frame(width: 260)
            }
            if model.isCleaning || model.cleanupResult != nil {
                CleanupStatusLine(model: model)
            }
            let rows = model.abnormalRows
            if !rows.isEmpty {
                VStack(spacing: 8) {
                    ForEach(rows) { AbnormalRowView(model: model, row: $0) }
                }
            }
            BreakdownBar(model: model)
        }
        .padding(28)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentSurface(cornerRadius: Metrics.cardRadius)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Disk status", "Trạng thái ổ đĩa"))
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                StatusPill(status: model.diskStatus).help(model.thresholdText ?? "")
                if let trend = model.shortTrendText {
                    Text(trend).font(.callout).monospacedDigit()
                        .foregroundStyle(model.isFillingUp ? Color.orange : .secondary)
                        .help(model.trendText ?? "")
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(model.freeBytes.map(ByteFormat.string) ?? "–")
                    .font(.system(size: heroSize, weight: .bold))
                    .monospacedDigit()
                if let total = model.totalBytes {
                    Text(L("free / \(ByteFormat.string(total))", "trống / \(ByteFormat.string(total))"))
                        .font(.title3).foregroundStyle(.secondary)
                }
            }
            .help(model.purgeableBytes.map { L("+\(ByteFormat.string($0)) purgeable (not counted as free)", "+\(ByteFormat.string($0)) có thể giải phóng (không tính là trống)") } ?? "")
            Text(model.verdict).font(.title3.weight(.regular)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "Quick clean X GB": only Safe items (safe caches and the Docker build cache), always reviewed first.
struct QuickCleanButton: View {
    let model: AppModel

    var body: some View {
        let bytes = model.safeCleanBytes
        VStack(spacing: 6) {
            Button {
                model.reviewQuickClean()
            } label: {
                Text(bytes > 0 ? L("Quick clean \(ByteFormat.string(bytes))", "Dọn nhanh \(ByteFormat.string(bytes))")
                               : (model.caches.report == nil ? L("Measuring caches…", "Đang đo cache…") : L("Nothing to clean", "Không có gì cần dọn")))
                    .font(.title3.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
            .primaryActionStyle()
            .controlSize(.large)
            .disabled(bytes == 0 || model.isCleaning)
            Text(bytes > 0 ? L("Safe caches only · always reviewed before deleting", "Chỉ cache an toàn · luôn xem lại trước khi xoá")
                           : L("Everything safe has been cleaned", "Đã dọn hết phần an toàn"))
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }
}

/// An abnormal item: warning icon (with a label), what and why, how much, Show and Ignore.
struct AbnormalRowView: View {
    let model: AppModel
    let row: AppModel.AbnormalRow
    var compact = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityLabel(L("Abnormal", "Bất thường"))
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Text(row.detail).font(.caption).foregroundStyle(Color(red: 0.6, green: 0.27, blue: 0.03))
                    .lineLimit(compact ? 1 : 2).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Text(signedBytes(row.delta)).fontWeight(.bold).monospacedDigit()
                .foregroundStyle(Color(red: 0.6, green: 0.27, blue: 0.03))
            if !compact {
                Button(L("Show", "Xem")) { model.show(row) }
                    .secondaryActionStyle()
                Button(L("Ignore", "Bỏ qua")) { model.ignore(row) }
                    .buttonStyle(.borderless)
                    .help(L("Hide until it grows further", "Ẩn cho tới khi tăng thêm"))
            }
        }
        .padding(.vertical, compact ? 8 : 12)
        .padding(.horizontal, compact ? 10 : 14)
        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// The disk as one bar: projects, caches, Docker, everything else (striped) and free space. A part
/// opens its page.
private struct BreakdownBar: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let total = model.totalBytes, total > 0, model.spaceBreakdown != nil {
                let parts: [(MainSection?, Int64)] = [MainSection.projects, .caches, .docker, .rest].map { ($0, model.size(of: $0) ?? 0) }
                    + [(nil, model.freeBytes ?? 0)]
                GeometryReader { geometry in
                    let visible = parts.filter { $0.1 > 0 }
                    let width = geometry.size.width - CGFloat(max(0, visible.count - 1)) * 2
                    HStack(spacing: 2) {
                        ForEach(Array(visible.enumerated()), id: \.offset) { _, part in
                            segment(part.0, bytes: part.1)
                                .frame(width: max(2, width * CGFloat(part.1) / CGFloat(total)))
                        }
                    }
                }
                .frame(height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(L("Click a color, or an item in the sidebar, to see that group", "Bấm một màu, hoặc mục ở sidebar, để xem chi tiết nhóm đó"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(L("Measuring the disk…", "Đang đo ổ đĩa…")).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func segment(_ section: MainSection?, bytes: Int64) -> some View {
        if let section {
            Button {
                model.selectedSection = section
            } label: {
                Rectangle().fill(section == .rest ? Color.secondary.opacity(0.3) : section.color)
                    .overlay { if section == .rest { Hatch() } }
            }
            .buttonStyle(.plain)
            .help("\(section.title) · \(ByteFormat.string(bytes))")
            .accessibilityLabel("\(section.title) \(ByteFormat.string(bytes))")
        } else {
            Rectangle().fill(Color.secondary.opacity(0.12))
                .help(L("Free · \(ByteFormat.string(bytes))", "Trống · \(ByteFormat.string(bytes))"))
        }
    }
}
