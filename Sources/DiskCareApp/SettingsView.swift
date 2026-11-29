import AppKit
import DiskCareCore
import SwiftUI

struct SettingsView: View {
    static let windowID = "settings"

    @Bindable var settings: AppSettings
    let onChange: () -> Void
    private let launchAtLogin = LaunchAtLogin.shared

    var body: some View {
        Form {
            Section {
                LanguagePicker(language: $settings.language)
            }

            GrowthSensitivitySection(settings: settings)

            ScanScopeSection(settings: settings)

            Section(L("Cleanup suggestions", "Gợi ý dọn dẹp")) {
                Stepper(L("Idle for at least \(settings.idleDays) days", "Không dùng ít nhất \(settings.idleDays) ngày"), value: $settings.idleDays, in: 1...365)
                Stepper(L("Ignore artifacts under \(settings.minimumArtifactMB) MB", "Bỏ qua mục dưới \(settings.minimumArtifactMB) MB"), value: $settings.minimumArtifactMB, in: 1...10_000, step: 50)
                Toggle(L("Suggest removing merged, clean worktrees", "Gợi ý xoá worktree đã merge và không có thay đổi"), isOn: $settings.removeMergedWorktrees)
                Toggle(L("Move to Trash instead of deleting", "Chuyển vào Thùng rác thay vì xoá hẳn"), isOn: $settings.moveToTrash)
            }

            Section(L("Background", "Chạy nền")) {
                Stepper(L("Scan every \(settings.scanIntervalHours) hours", "Quét mỗi \(settings.scanIntervalHours) giờ"), value: $settings.scanIntervalHours, in: 1...48)
                Toggle(L("Launch at login", "Mở cùng máy"), isOn: Bindable(launchAtLogin).isOn)
                if let loginError = launchAtLogin.lastError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
            }

            Section {
                Stepper(L("At least \(settings.lowSpaceThresholdGB) GB", "Tối thiểu \(settings.lowSpaceThresholdGB) GB"), value: $settings.lowSpaceThresholdGB, in: 5...500, step: 5)
                Stepper(L("Or \(settings.lowSpacePercent)% of the disk, if larger", "Hoặc \(settings.lowSpacePercent)% dung lượng ổ, nếu lớn hơn"), value: $settings.lowSpacePercent, in: 1...50)
                Stepper(L("Critical below \(settings.criticalSpacePercent)% of the disk", "Nguy cấp khi dưới \(settings.criticalSpacePercent)% dung lượng ổ"), value: $settings.criticalSpacePercent, in: 1...max(1, settings.lowSpacePercent))
            } header: {
                Text(L("Warn when free space is low", "Cảnh báo khi sắp hết dung lượng"))
            } footer: {
                Text(L("Free space is checked every 15 minutes. Warnings repeat at most daily, critical alerts every 6 hours.",
                       "Dung lượng trống được kiểm tra mỗi 15 phút. Cảnh báo lặp lại tối đa mỗi ngày một lần, cảnh báo nguy cấp mỗi 6 giờ."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .id(settings.language)
        .onAppear { launchAtLogin.refresh() }
        .onChange(of: settings.scanIntervalHours) { onChange() }
    }
}

/// "What DiskCare scans": the whole home folder, the Full Disk Access hint and the user's exclusions.
private struct ScanScopeSection: View {
    @Bindable var settings: AppSettings
    @State private var fullDiskAccess = DiskExplorer.hasFullDiskAccess()

    var body: some View {
        Section {
            Text(L("DiskCare scans your whole home folder for projects, build folders and worktrees, wherever they are. ~/Library, the Trash, media folders and known caches are measured separately.",
                   "DiskCare quét toàn bộ thư mục nhà để tìm dự án, thư mục build và worktree, dù chúng nằm ở đâu. ~/Library, Thùng rác, thư mục ảnh/nhạc/phim và các cache đã biết được đo riêng."))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if !fullDiskAccess {
                HStack(alignment: .firstTextBaseline) {
                    Text(L("Desktop, Documents and Downloads are skipped until DiskCare has Full Disk Access.",
                           "Desktop, Documents và Downloads bị bỏ qua cho đến khi DiskCare có quyền Truy cập toàn bộ ổ đĩa."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("Open Privacy Settings", "Mở cài đặt Quyền riêng tư")) { NSWorkspace.shared.open(FullDiskAccessHint.settingsURL) }
                        .controlSize(.small)
                }
            }
            let unreadable = fullDiskAccess ? [] : settings.privacyScanRoots.filter { !HomeScanScope.isReadable($0) }
            if !unreadable.isEmpty {
                Text(L("Not scanned until DiskCare has Full Disk Access (macOS does not let it read them): ",
                       "Chưa được quét cho tới khi DiskCare có quyền Truy cập toàn bộ ổ đĩa (macOS không cho đọc): ")
                     + unreadable.map(\.abbreviatingHome).joined(separator: ", "))
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if !settings.droppedScanRoots.isEmpty {
                Text(L("No longer scanned (outside your home folder): ", "Không còn được quét (ngoài thư mục nhà): ")
                     + settings.droppedScanRoots.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup(L("Exclude folders (\(settings.excludedFolders.count))", "Loại trừ thư mục (\(settings.excludedFolders.count))")) {
                ForEach(settings.excludedFolders, id: \.self) { folder in
                    HStack {
                        Text(folder.abbreviatingHome)
                        Spacer()
                        Button(role: .destructive) {
                            settings.excludedFolders.removeAll { $0 == folder }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help(L("Scan this folder again", "Quét lại thư mục này"))
                        .accessibilityLabel(L("Stop excluding \(folder.abbreviatingHome)", "Thôi loại trừ \(folder.abbreviatingHome)"))
                    }
                }
                Button(L("Add folder…", "Thêm thư mục…"), action: addFolder)
            }
        } header: {
            Text(L("What DiskCare scans", "DiskCare quét gì"))
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            fullDiskAccess = DiskExplorer.hasFullDiskAccess()
        }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        panel.message = L("Choose folders DiskCare should not scan (large data, network shares)",
                          "Chọn thư mục DiskCare không cần quét (dữ liệu lớn, thư mục mạng)")
        panel.prompt = L("Exclude", "Loại trừ")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !settings.excludedFolders.contains(url.path) {
            settings.excludedFolders.append(url.path)
        }
    }
}

/// "Growth sensitivity": one slider from small to large changes, with what the chosen level means.
private struct GrowthSensitivitySection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Slider(value: level, in: 1...5, step: 1) {
                    Text(L("Growth sensitivity", "Độ nhạy biến động"))
                }
                .labelsHidden()
                .accessibilityValue(settings.growthSensitivity.title)
                HStack {
                    ForEach(GrowthSensitivity.allCases, id: \.self) { level in
                        Text(level.title)
                            .font(.caption2)
                            .fontWeight(level == settings.growthSensitivity ? .semibold : .regular)
                            .foregroundStyle(level == settings.growthSensitivity ? .primary : .secondary)
                            .frame(maxWidth: .infinity, alignment: level == .verySensitive ? .leading : level == .largeOnly ? .trailing : .center)
                    }
                }
                .accessibilityHidden(true)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                row(L("Listed when it grows (7 days)", "Hiện trong danh sách khi tăng (7 ngày)"), "≥ \(ByteFormat.string(sensitivity.listMinimumBytes))")
                row(L("Abnormal when faster than usual", "Bất thường khi nhanh hơn thường lệ"),
                    "× \(sensitivity.rateMultiplier.formatted(.number.precision(.fractionLength(0...1))))")
                row(L("New items", "Mục mới xuất hiện"), "≥ \(ByteFormat.string(sensitivity.newItemBytes))")
                row(L("Notify at once when it grows within 1 hour", "Thông báo ngay khi tăng trong 1 giờ"), "≥ \(ByteFormat.string(sensitivity.liveWindowBytes))")
            }
            .font(.callout)
            Toggle(L("Daily summary at 9:00", "Tóm tắt biến động mỗi ngày lúc 9:00"), isOn: $settings.dailyGrowthSummary)
        } header: {
            Text(L("Growth sensitivity", "Độ nhạy biến động"))
        } footer: {
            Text(L("At every level, the “Unknown source” row and the overall reconciliation are always shown.",
                   "Ở mọi mức, dòng “Không rõ nguồn” và đối soát tổng luôn hiện."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var sensitivity: GrowthSensitivity { settings.growthSensitivity }

    /// The slider works on a Double; the setting stays an enum.
    private var level: Binding<Double> {
        $settings.sensitivityLevel
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).fontWeight(.semibold).monospacedDigit().gridColumnAlignment(.trailing)
        }
    }
}

extension AppSettings {
    /// `growthSensitivity` as 1…5 for a slider (key-path binding, see `AppModel` on closure bindings).
    var sensitivityLevel: Double {
        get { Double(growthSensitivity.rawValue) }
        set { growthSensitivity = GrowthSensitivity(rawValue: Int(newValue.rounded())) ?? .default }
    }
}

/// "Language / Ngôn ngữ": labelled in both languages so it can be found whichever is active.
struct LanguagePicker: View {
    @Binding var language: AppLanguage

    var body: some View {
        Picker("Language / Ngôn ngữ", selection: $language) {
            ForEach(AppLanguage.allCases) { option in
                Text(option.title).tag(option)
            }
        }
    }
}
