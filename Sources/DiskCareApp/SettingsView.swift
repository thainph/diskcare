import AppKit
import DiskCareCore
import SwiftUI

/// Five groups: sensitivity, scan scope, cleanup, notifications, general. Everything else keeps its default.
struct SettingsView: View {
    static let windowID = "settings"

    @Bindable var settings: AppSettings
    let onChange: () -> Void
    private let launchAtLogin = LaunchAtLogin.shared

    var body: some View {
        Form {
            SensitivitySection(settings: settings)
            ScanScopeSection(settings: settings)

            Section(L("Cleanup", "Dọn dẹp")) {
                Picker(L("Stale when untouched for (projects, worktrees)", "Coi là cũ khi không đụng tới (dự án, worktree)"), selection: $settings.idleDays) {
                    ForEach(Array(Set([7, 14, 30, 60, settings.idleDays])).sorted(), id: \.self) { days in
                        Text(L("\(days) days", "\(days) ngày")).tag(days)
                    }
                }
                Picker(L("When deleting", "Khi xoá"), selection: $settings.moveToTrash) {
                    Text(L("Move to Trash", "Vào Thùng rác")).tag(true)
                    Text(L("Delete now", "Xoá hẳn")).tag(false)
                }
                .pickerStyle(.segmented)
                Toggle(L("Smart Clean also removes merged worktrees (clean and unlocked only, never --force)",
                         "Dọn thông minh xoá cả worktree đã merge (chỉ khi sạch và không khoá, không bao giờ --force)"),
                       isOn: $settings.removeMergedWorktrees)
                Toggle(L("Automatically clean Safe items after scheduled scans",
                         "Tự động dọn mục An toàn sau mỗi lần quét định kỳ"), isOn: $settings.autoCleanSafe)
                    .help(L("Caches that are re-created automatically and the Docker build cache, once a day at most, when they add up to 500 MB or more. You get a notification.",
                            "Cache tự tạo lại và Docker build cache, tối đa mỗi ngày một lần, khi tổng từ 500 MB trở lên. Có thông báo kèm kết quả."))
            }

            Section(L("Notifications", "Thông báo")) {
                Toggle(L("When something grows abnormally or a new worktree appears (by sensitivity)",
                         "Khi có mục tăng bất thường hoặc worktree mới (theo độ nhạy)"), isOn: $settings.notifyGrowth)
                Toggle(L("Daily summary at 9:00", "Tóm tắt mỗi ngày lúc 9:00"), isOn: $settings.dailyGrowthSummary)
                HStack {
                    Toggle(L("When free space is below", "Khi dung lượng trống dưới"), isOn: $settings.notifyLowSpace)
                    Spacer()
                    Picker(L("Warning level", "Ngưỡng cảnh báo"), selection: $settings.lowSpacePercent) {
                        ForEach(Array(Set([10, 15, 20, settings.lowSpacePercent])).sorted(), id: \.self) { percent in
                            Text(percentLabel(percent)).tag(percent)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!settings.notifyLowSpace)
                }
            }

            Section(L("General", "Chung")) {
                Toggle(L("Launch at login (to keep monitoring)", "Mở cùng máy (để theo dõi liên tục)"), isOn: Bindable(launchAtLogin).isOn)
                if let loginError = launchAtLogin.lastError {
                    Text(loginError).font(Theme.font(11)).foregroundStyle(Theme.destructive)
                }
                LanguagePicker(language: $settings.language)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .tint(Theme.primary)
        .frame(width: 620)
        .background(AuroraBackground(drifts: false))
        .id(settings.language)
        .onAppear { launchAtLogin.refresh() }
        .onChange(of: settings.lowSpacePercent) {
            // The critical level stays below the warning level.
            settings.criticalSpacePercent = min(settings.criticalSpacePercent, max(1, settings.lowSpacePercent - 5))
        }
    }

    /// "15% (74 GB)" for this disk.
    private func percentLabel(_ percent: Int) -> String {
        guard let total = VolumeSpace.measure(at: NSHomeDirectory())?.totalBytes else { return "\(percent)%" }
        return "\(percent)% (\(ByteFormat.string(total * Int64(percent) / 100)))"
    }
}

/// One slider from small to large changes, with what the chosen level reports.
private struct SensitivitySection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section(L("Abnormal growth sensitivity", "Độ nhạy cảnh báo tăng bất thường")) {
            VStack(alignment: .leading, spacing: 4) {
                Slider(value: $settings.sensitivityLevel, in: 1...5, step: 1) {
                    Text(L("Sensitivity", "Độ nhạy"))
                }
                .labelsHidden()
                .accessibilityValue(settings.growthSensitivity.title)
                HStack {
                    ForEach(GrowthSensitivity.allCases, id: \.self) { level in
                        Text(level.title)
                            .font(Theme.font(10))
                            .fontWeight(level == settings.growthSensitivity ? .semibold : .regular)
                            .foregroundStyle(level == settings.growthSensitivity ? .primary : .secondary)
                            .frame(maxWidth: .infinity, alignment: level == .verySensitive ? .leading : level == .largeOnly ? .trailing : .center)
                    }
                }
                .accessibilityHidden(true)
            }
            Text(settings.growthSensitivity.explanation)
                .font(Theme.font(13))
                .foregroundStyle(Theme.primary)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The whole home folder, the Full Disk Access warning and the user's exclusions.
private struct ScanScopeSection: View {
    @Bindable var settings: AppSettings
    @State private var fullDiskAccess = DiskExplorer.hasFullDiskAccess()

    var body: some View {
        Section(L("Scan scope", "Phạm vi quét")) {
            Text(L("DiskCare scans your whole home folder, except ~/Library, the Trash and the folders below.",
                   "DiskCare quét toàn bộ thư mục nhà, trừ ~/Library, Thùng rác và các thư mục bên dưới."))
                .fixedSize(horizontal: false, vertical: true)
            if !fullDiskAccess {
                FullDiskAccessHint()
                let unreadable = settings.privacyScanRoots.filter { !HomeScanScope.isReadable($0) }
                if !unreadable.isEmpty {
                    Text(L("Not scanned until then: ", "Chưa được quét cho tới khi có quyền: ") + unreadable.map(\.abbreviatingHome).joined(separator: ", "))
                        .font(Theme.font(11)).foregroundStyle(Theme.abnormal)
                }
            }
            if !settings.droppedScanRoots.isEmpty {
                Text(L("No longer scanned (outside your home folder): ", "Không còn được quét (ngoài thư mục nhà): ")
                     + settings.droppedScanRoots.joined(separator: ", "))
                    .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Excluded folders", "Loại trừ thư mục")).fontWeight(.semibold)
                ForEach(settings.excludedFolders, id: \.self) { folder in
                    HStack {
                        Text(folder.abbreviatingHome).font(.system(.caption, design: .monospaced))
                        Spacer()
                        Button(L("Remove", "Bỏ")) { settings.excludedFolders.removeAll { $0 == folder } }
                            .buttonStyle(ThemeButtonStyle(kind: .destructive))
                            .controlSize(.small)
                            .accessibilityLabel(L("Stop excluding \(folder.abbreviatingHome)", "Bỏ loại trừ \(folder.abbreviatingHome)"))
                    }
                }
                Button(L("+ Add folder…", "+ Thêm thư mục…"), action: addFolder).secondaryActionStyle()
            }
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

    /// What the level reports, in one sentence (the Settings description).
    var explanation: String {
        let list = ByteFormat.string(listMinimumBytes), new = ByteFormat.string(newItemBytes), live = ByteFormat.string(liveWindowBytes)
        let rate = rateMultiplier.formatted(.number.precision(.fractionLength(0...1)))
        let name = self == .default ? L("\(title) (default)", "\(title) (mặc định)") : title
        return L("\(name): reports items growing from \(list), \(rate)× faster than usual, new worktrees or items from \(new); notifies at once when something grows \(live) within 1 hour.",
                 "\(name): báo mục tăng từ \(list), nhanh gấp \(rate) lần thường lệ, worktree hoặc mục mới từ \(new); báo ngay khi tăng \(live) trong 1 giờ.")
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
