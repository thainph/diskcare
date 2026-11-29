import AppKit
import DiskCareCore
import SwiftUI

/// The running scan in the popover; only this view follows its progress.
private struct MenuScanStatus: View {
    let model: AppModel

    var body: some View {
        if let status = model.scanStatus {
            ScanStatusView(status: status, compact: true)
                .followsScanProgress(model)
        }
    }
}

/// Glanceable popover: disk state and trend, one verdict, the top changes and one safe primary action.
/// Anything that needs a decision opens the main window, where the user reviews each item.
struct MenuContent: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Text(model.verdict).font(Theme.font(13)).fixedSize(horizontal: false, vertical: true)
            MenuScanStatus(model: model)
            CleanupStatusLine(model: model)
            abnormal
            VStack(spacing: 4) {
                Button {
                    showMain()
                    model.reviewQuickClean()
                } label: {
                    Label(safeCleanLabel, systemImage: "sparkle").font(Theme.font(14, .bold)).frame(maxWidth: .infinity)
                }
                // Static in the popover: no shimmer.
                .buttonStyle(GlowButtonStyle(shimmers: false))
                .keyboardShortcut(.defaultAction)
                .disabled(model.safeCleanBytes == 0 || model.isCleaning)
                Text(L("Developer caches + Docker build cache · always reviewed first", "Cache lập trình + Docker build cache · có bước xem lại"))
                    .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
            }
            footer
        }
        .padding(18)
        .frame(width: 360)
        .foregroundStyle(Theme.foreground)
        // The aurora, still: the popover never animates.
        .background(AuroraBackground(drifts: false))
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
                        .font(.system(size: 26, weight: .heavy)).monospacedDigit()
                    if let total = model.totalBytes {
                        Text(L("free / \(ByteFormat.string(total))", "trống / \(ByteFormat.string(total))"))
                            .font(Theme.font(13)).foregroundStyle(Theme.mutedForeground)
                    }
                }
                HStack(spacing: 6) {
                    StatusPill(status: model.diskStatus)
                    if let trend = model.shortTrendText {
                        Text(trend).font(Theme.font(11, .semibold)).monospacedDigit()
                            .foregroundStyle(model.isFillingUp ? Theme.abnormal : .secondary)
                    }
                }
                LastScanLabel(model: model)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var safeCleanLabel: String {
        if model.safeCleanBytes > 0 { return L("Quick clean \(ByteFormat.string(model.safeCleanBytes))", "Dọn nhanh \(ByteFormat.string(model.safeCleanBytes))") }
        return model.caches.report == nil ? L("Measuring caches…", "Đang đo cache…") : L("Nothing safe to clean", "Không có gì cần dọn")
    }

    /// Abnormal rows (up to three), each opening its page; the rest are on the Overview.
    @ViewBuilder
    private var abnormal: some View {
        let rows = model.abnormalRows
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Abnormal · \(model.growth.days) days", "Tăng bất thường · \(model.growth.days) ngày"))
                    .font(Theme.font(11, .semibold)).foregroundStyle(Theme.mutedForeground).textCase(.uppercase)
                ForEach(rows.prefix(3)) { row in
                    Button {
                        model.show(row)
                        showMain()
                    } label: {
                        AbnormalRowView(model: model, row: row, compact: true)
                    }
                    .buttonStyle(.plain)
                }
                if rows.count > 3 {
                    Button(L("+\(rows.count - 3) more · see all", "+\(rows.count - 3) mục khác · xem tất cả")) { openMain(.overview) }
                        .buttonStyle(.plain).font(Theme.font(11, .medium)).foregroundStyle(Theme.primary)
                }
            }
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
                openWindow.show(SettingsView.windowID)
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
        openWindow.show(MainWindow.windowID)
        NSApp.activate()
        dismiss()
    }
}
