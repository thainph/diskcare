import AppKit
import DiskCareCore
import Observation
import SwiftUI

/// Runs the disk explorer: what fills the disk outside projects and known caches. Report only.
@MainActor
@Observable
final class ExplainModel {
    private(set) var explanation: DiskExplanation?
    private(set) var isRunning = false
    @ObservationIgnored private var progress: ScanProgress?

    func run(_ options: DiskExplorer.Options) async -> DiskExplanation? {
        guard !isRunning else { return nil }
        isRunning = true
        let progress = ScanProgress()
        self.progress = progress
        var options = options
        options.progress = progress
        let result: DiskExplanation = await DiskExplorer.explore(options)
        explanation = result
        isRunning = false
        self.progress = nil
        return result
    }

    func cancel() {
        progress?.cancel()
    }

    /// Restores a saved explanation on launch, only when no exploration has run yet and none is in progress.
    func restore(_ explanation: DiskExplanation) {
        guard self.explanation == nil, !isRunning else { return }
        self.explanation = explanation
    }
}

/// Privacy folders were skipped. Access is checked again whenever DiskCare becomes active, so
/// right after granting it the hint turns into "read them now".
struct FullDiskAccessHint: View {
    let folders: [String]
    let rerun: () -> Void
    @State private var granted = DiskExplorer.hasFullDiskAccess()

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(granted
                     ? L("Full Disk Access is on. Read again to measure \(names) too.",
                         "Đã có quyền Truy cập toàn bộ ổ đĩa. Phân tích lại để đo cả \(names).")
                     : L("\(names) were not measured: they need Full Disk Access.",
                         "Chưa đo \(names): cần quyền Truy cập toàn bộ ổ đĩa."))
                    .font(Theme.font(13, .medium))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: granted ? "checkmark.shield.fill" : "lock.shield").foregroundStyle(granted ? Theme.success : .accentColor)
            }
            if !granted {
                Text(L("Turn on DiskCare in System Settings › Privacy & Security › Full Disk Access, then quit and reopen DiskCare. macOS ties the permission to this exact build: after installing a new build, turn it off and on again.",
                       "Bật DiskCare trong Cài đặt hệ thống › Quyền riêng tư & Bảo mật › Truy cập toàn bộ ổ đĩa, rồi thoát và mở lại DiskCare. macOS gắn quyền với đúng bản build này: sau khi cài bản build mới, hãy tắt rồi bật lại quyền."))
                    .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if granted {
                    Button(L("Explain again", "Phân tích lại"), action: rerun).primaryActionStyle()
                } else {
                    Button(L("Open Privacy Settings", "Mở cài đặt Quyền riêng tư")) {
                        NSWorkspace.shared.open(Self.settingsURL)
                    }
                    .secondaryActionStyle()
                    Button(L("Quit DiskCare", "Thoát DiskCare")) { NSApp.terminate(nil) }
                        .secondaryActionStyle()
                        .help(L("Permissions apply after DiskCare starts again", "Quyền có hiệu lực khi DiskCare mở lại"))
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
        let formatter = ListFormatter()
        formatter.locale = AppLanguage.resolved.locale
        let list = folders.map { URL(fileURLWithPath: $0).lastPathComponent }
        return formatter.string(from: list) ?? list.joined(separator: ", ")
    }
}
