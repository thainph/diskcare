import AppKit
import DiskCareCore
import SwiftUI

/// Glanceable popover: disk state and trend, one verdict, the top changes and one safe primary action.
/// Anything that needs a decision opens the main window, where the user reviews each item.
struct MenuContent: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Text(model.verdict).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let status = model.scanStatus {
                ScanStatusView(status: status, compact: true)
            }
            changes
            VStack(spacing: 4) {
                Button {
                    model.reviewSafeClean()
                    showMain()
                } label: {
                    Text(safeCleanLabel).frame(maxWidth: .infinity)
                }
                .primaryActionStyle()
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(model.safeCleanBytes == 0 || model.isCleaning)
                Text(L("Developer caches + Docker build cache · always reviewed first", "Cache lập trình + Docker build cache · có bước xem lại"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            footer
        }
        .padding(18)
        .frame(width: 360)
    }

    private var header: some View {
        HStack(spacing: 14) {
            if let space = model.space {
                RingGauge(freeBytes: space.availableBytes, totalBytes: space.totalBytes, level: model.spaceLevel,
                          size: 56, lineWidth: 8, showsLabel: false)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(model.freeBytes.map(ByteFormat.string) ?? "–")
                        .font(.title.weight(.bold)).monospacedDigit()
                    if let total = model.totalBytes {
                        Text(L("free / \(ByteFormat.string(total))", "trống / \(ByteFormat.string(total))"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 6) {
                    StatusPill(status: model.diskStatus)
                    if let trend = model.shortTrendText {
                        Text(trend).font(.caption.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(model.isFillingUp ? Color.orange : .secondary)
                    }
                }
                LastScanLabel(model: model)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var safeCleanLabel: String {
        if model.safeCleanBytes > 0 { return model.safeCleanTitle }
        return model.caches.report == nil ? L("Measuring caches…", "Đang đo cache…") : L("Nothing safe to clean", "Không có gì cần dọn")
    }

    /// The top three shown rows, abnormal first; each opens the Overview.
    @ViewBuilder
    private var changes: some View {
        let sensitivity = model.settings.growthSensitivity
        if let visible = model.growth.visible(at: sensitivity) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(L("What changed · \(model.growth.days) days", "Biến động \(model.growth.days) ngày"))
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    Spacer()
                    if let feed = model.growth.feed, feed.freeSpaceCoversBaseline, case let unexplained = feed.unexplainedBytes, unexplained >= 1_000_000_000 {
                        Text(L("\(ByteFormat.string(unexplained)) unknown", "\(ByteFormat.string(unexplained)) chưa rõ"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 2)
                if visible.shown.isEmpty {
                    Text(L("Nothing grew above the threshold.", "Không có mục nào tăng quá ngưỡng."))
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                }
                ForEach(visible.shown.prefix(3)) { item in
                    ChangeRow(item: item, abnormal: item.isAbnormal(at: sensitivity)) { openMain(.overview) }
                }
                if visible.shown.count > 3 {
                    Button(L("+\(visible.shown.count - 3) more · see all", "+\(visible.shown.count - 3) mục khác · xem tất cả")) { openMain(.overview) }
                        .buttonStyle(.link).font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                }
            }
            .padding(6)
            .contentSurface(cornerRadius: 14)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                openMain(model.selectedSection ?? .overview)
            } label: {
                Text(L("Open DiskCare", "Mở DiskCare")).frame(maxWidth: .infinity)
            }
            Button {
                model.scan()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(model.isScanning || model.isCleaning)
            .help(L("Scan now", "Quét ngay"))
            .accessibilityLabel(L("Scan now", "Quét ngay"))
            Button {
                openWindow(id: SettingsView.windowID)
                NSApp.activate()
                dismiss()
            } label: {
                Image(systemName: "gearshape")
            }
            .help(L("Settings", "Cài đặt"))
            .accessibilityLabel(L("Settings", "Cài đặt"))
            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
            }
            .help(L("Quit DiskCare", "Thoát DiskCare"))
            .accessibilityLabel(L("Quit DiskCare", "Thoát DiskCare"))
        }
        .secondaryActionStyle()
    }

    private func openMain(_ section: MainSection) {
        model.selectedSection = section
        showMain()
    }

    private func showMain() {
        openWindow(id: MainWindow.windowID)
        NSApp.activate()
        dismiss()
    }
}

/// A change as a menu row: warning icon (with a label, not just color), title, reason, delta.
private struct ChangeRow: View {
    let item: GrowthFeedItem
    let abnormal: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .opacity(abnormal ? 1 : 0)
                    .frame(width: 16)
                    .accessibilityLabel(abnormal ? L("Abnormal", "Bất thường") : "")
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.displayTitle).lineLimit(1).truncationMode(.middle)
                    Text(item.reasonText ?? item.category.title).font(.caption)
                        .foregroundStyle(abnormal ? Color.orange : .secondary)
                }
                Spacer(minLength: 8)
                Text(signedBytes(item.delta)).fontWeight(abnormal ? .bold : .semibold).monospacedDigit()
                    .foregroundStyle(abnormal ? Color.orange : .primary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .background(isHovered ? Color.primary.opacity(0.08) : abnormal ? Color.orange.opacity(0.08) : .clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(item.displayDetail)
        .accessibilityElement(children: .combine)
    }
}
