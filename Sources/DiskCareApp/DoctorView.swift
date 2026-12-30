import AppKit
import DiskCareCore
import Observation
import SwiftUI

/// Runs doctor checks off the main thread, applies auto-fixes and runs check actions after confirmation.
/// Outcomes are posted to the app's `ActivityCenter`.
@MainActor
@Observable
final class DoctorModel {
    /// A fix or command waiting for the user in the doctor sheet (`DoctorConfirmationSheet`).
    enum Confirmation: Identifiable {
        case fix(checkID: String, change: ConfigChange)
        case command(checkID: String, action: CheckAction)

        var id: String {
            switch self {
            case .fix(let checkID, let change): "fix:\(checkID):\(change.path)"
            case .command(let checkID, let action): "command:\(checkID):\(action.id)"
            }
        }
    }

    private(set) var results: [CheckResult] = []
    private(set) var isRunning = false
    /// What the doctor sheet asks to confirm now.
    var confirmation: Confirmation?
    /// Action currently running (its id): its button is disabled, its progress is in the bottom bar.
    private(set) var runningActionID: String?

    private var lastReportDate: Date?
    private var lastCaches: CacheReport?
    /// Recorded cache sizes, for growth-based findings (set by `AppModel`).
    var history: HistoryStore?

    func run(report: ScanReport?, caches: CacheReport? = nil) {
        guard !isRunning else { return }
        isRunning = true
        lastReportDate = report?.scannedAt
        lastCaches = caches
        let history = history
        Task {
            results = await Task.detached(priority: .utility) {
                Doctor.run(DoctorContext(report: report, cacheReport: caches, cacheGrowth: DoctorContext.recentCacheGrowth(history)))
            }.value
            isRunning = false
        }
    }

    /// Re-runs only when a newer scan arrives.
    func refreshIfNeeded(report: ScanReport?, caches: CacheReport?) {
        guard results.isEmpty || report?.scannedAt != lastReportDate else { return }
        run(report: report, caches: caches)
    }

    func proposeFix(_ checkID: String, activity: ActivityCenter) {
        do {
            if let change = try Doctor.proposedChange(for: checkID) {
                confirmation = .fix(checkID: checkID, change: change)
            } else {
                activity.post(ActivityNotice(style: .success, title: L("Already configured.", "Đã được cấu hình.")))
            }
        } catch {
            activity.post(ActivityNotice(style: .error, title: L("Cannot propose a fix", "Không đề xuất được cách sửa"), message: "\(error)",
                                         details: ActivityDetails(title: L("Cannot propose a fix", "Không đề xuất được cách sửa"), output: "\(error)")))
        }
    }

    func applyFix(_ change: ConfigChange, report: ScanReport?, activity: ActivityCenter) {
        confirmation = nil
        do {
            let applied = try change.apply()
            var parts: [String] = []
            if let backup = applied.backupPath {
                parts.append(L("Backup: \(URL(fileURLWithPath: backup).lastPathComponent)", "Bản sao lưu: \(URL(fileURLWithPath: backup).lastPathComponent)"))
            }
            if let next = applied.followUp.first { parts.append(L("Next: \(next)", "Bước tiếp: \(next)")) }
            var notice = ActivityNotice(style: .success, title: L("Updated \(applied.path.abbreviatingHome)", "Đã cập nhật \(applied.path.abbreviatingHome)"),
                                        message: parts.isEmpty ? nil : parts.joined(separator: " · "))
            if !applied.followUp.isEmpty {
                // A step left for the user: it stays, with every step under Details.
                notice.keepsOpen = true
                notice.details = ActivityDetails(title: notice.title, summary: applied.backupPath.map { L("Backup: \($0.abbreviatingHome)", "Bản sao lưu: \($0.abbreviatingHome)") },
                                                 rows: applied.followUp.enumerated().map { (title: L("Step \($0.offset + 1)", "Bước \($0.offset + 1)"), detail: $0.element) })
            }
            activity.post(notice)
        } catch {
            let title = L("Fix failed: \(change.path.abbreviatingHome)", "Sửa không thành công: \(change.path.abbreviatingHome)")
            activity.post(ActivityNotice(style: .error, title: title, message: "\(error)",
                                         details: ActivityDetails(title: title, output: "\(error)")))
        }
        run(report: report, caches: lastCaches)
    }

    /// Runs a confirmed command in the background with its output streamed to the bottom bar, reports its
    /// outcome (full output under Details) and re-checks. After "Install sccache" it offers turning it on.
    func runCommand(_ action: CheckAction, checkID: String, report: ScanReport?, activity: ActivityCenter) {
        confirmation = nil
        guard runningActionID == nil, case .run(let id, _, let executable, let arguments) = action else { return }
        runningActionID = id
        let title = action.label
        let task = activity.begin(L("Running: \(title)", "Đang chạy: \(title)"), detail: action.commandLine)
        let onLine: @Sendable (String) -> Void = { line in
            Task { @MainActor in activity.update(task, latestLine: line) }
        }
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                ProcessRunner.execute(executable, arguments, timeout: 900, onLine: onLine)
            }.value
            runningActionID = nil
            activity.end(task, with: Self.notice(for: result, action: action, checkID: checkID, activity: activity, doctor: self))
            run(report: report, caches: lastCaches)
        }
    }

    private static func notice(
        for result: (status: Int32, output: String)?, action: CheckAction, checkID: String, activity: ActivityCenter, doctor: DoctorModel
    ) -> ActivityNotice {
        let title = action.label
        let lastLine = result.flatMap { CommandOutputBuffer.latestLine(in: Data($0.output.utf8)) }
        func details(_ heading: String) -> ActivityDetails {
            ActivityDetails(title: heading, summary: action.commandLine.map { "$ " + $0 },
                            output: result?.output.isEmpty == false ? result?.output : L("(no output)", "(không có output)"))
        }
        switch result {
        case .some((0, _)):
            let heading = L("Done: \(title)", "Đã xong: \(title)")
            var notice = ActivityNotice(style: .success, title: heading, message: lastLine, details: details(heading))
            if action.id == "install-sccache" {
                // The next step right on the notice instead of "find Fix config… yourself".
                notice.message = L("Next: turn it on for Cargo (build.rustc-wrapper).", "Bước tiếp: bật cho Cargo (build.rustc-wrapper).")
                notice.action = ActivityNotice.Action(title: L("Turn on for Cargo", "Bật cho Cargo")) { [weak doctor] in
                    doctor?.proposeFix(checkID, activity: activity)
                }
            }
            return notice
        case .some((let status, _)):
            let heading = L("\(title) failed (exit \(status))", "\(title) không thành công (mã \(status))")
            return ActivityNotice(style: .error, title: heading, message: lastLine, details: details(heading))
        case .none:
            let heading = L("\(title) could not run or timed out", "\(title) không chạy được hoặc quá thời gian")
            return ActivityNotice(style: .error, title: heading, message: action.commandLine, details: details(heading))
        }
    }
}

extension CheckAction {
    /// Button label in the app language.
    var label: String {
        switch self {
        case .applyFix: return L("Fix config…", "Sửa cấu hình…")
        case .recheck: return L("Check again", "Kiểm tra lại")
        case .cleanArtifacts(let kinds, let days):
            let names = kinds.map(\.displayName).joined(separator: ", ")
            return L("Clean \(names) stale ≥ \(days) days…", "Dọn \(names) cũ ≥ \(days) ngày…")
        case .run(let id, let title, _, _), .open(let id, let title, _):
            switch id {
            case "install-sccache": return L("Install sccache", "Cài sccache")
            case "sccache-website": return L("sccache website", "Trang sccache")
            case "reveal-shared-target": return L("Show shared build dir", "Mở thư mục build dùng chung")
            case "open-cargo-config": return L("Open Cargo config", "Mở cấu hình Cargo")
            case "pnpm-import-guide": return L("How to switch to pnpm", "Hướng dẫn chuyển sang pnpm")
            case "pnpm-self-update": return L("Upgrade pnpm", "Nâng cấp pnpm")
            case "pnpm-enable-gvs": return L("Enable global virtual store", "Bật global virtual store")
            case "docker-builder-prune": return L("Trim build cache to 20 GB now", "Thu gọn build cache còn 20 GB")
            case "tm-thin-snapshots": return L("Thin local snapshots now", "Giải phóng snapshot cục bộ")
            default: return title
            }
        }
    }

    /// What running it does, shown in the confirmation.
    var explanation: String {
        guard case .run(let id, _, _, _) = self else { return "" }
        switch id {
        case "install-sccache":
            return L("Installs sccache with Homebrew. When it is done, DiskCare offers to turn it on for Cargo.",
                     "Cài sccache bằng Homebrew. Cài xong, DiskCare sẽ đề nghị bật nó cho Cargo.")
        case "pnpm-self-update":
            return L("Updates pnpm to the latest version.", "Cập nhật pnpm lên bản mới nhất.")
        case "pnpm-enable-gvs":
            return L("Experimental: projects keep only symlinks into the shared store after their next pnpm install. Some tools that resolve real paths may break.",
                     "Thử nghiệm: sau lần pnpm install tiếp theo, dự án chỉ giữ symlink vào store chung. Vài công cụ đọc đường dẫn thật có thể lỗi.")
        case "docker-builder-prune":
            return L("Deletes older BuildKit cache and keeps the most recent 20 GB. The next builds may be slower.",
                     "Xoá build cache BuildKit cũ, giữ lại 20 GB gần nhất. Vài lần build tới có thể chậm hơn.")
        case "tm-thin-snapshots":
            return L("Asks macOS to purge local Time Machine snapshots so space freed by deleting files comes back. Backups on your backup disk are not touched.",
                     "Yêu cầu macOS xoá bớt snapshot Time Machine cục bộ để lấy lại chỗ của các file đã xoá. Bản sao lưu trên ổ backup không bị ảnh hưởng.")
        default:
            return ""
        }
    }
}

/// A prevention check shown where it helps (a repository card, the Caches or Docker page): what to change
/// and the check's first action (fix config, install, open a guide), confirmed in the doctor sheet.
struct PreventionHint: View {
    let model: AppModel
    let text: String
    let checkID: String
    /// Button label when the check offers no action of its own.
    var fallbackTitle: String?
    /// Shown instead, without a button, when the check is already satisfied; nil hides the hint then.
    var okText: String?

    var body: some View {
        // Nothing until the check has run; then only while it is not satisfied (or with `okText`).
        let result = model.doctor.results.first { $0.id == checkID }
        let isOK = result?.status == .ok
        if result != nil, !isOK || okText != nil {
            HStack(spacing: 10) {
                Image(systemName: "lightbulb").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.primary)
                Text(isOK ? okText ?? "" : text).font(Theme.font(11)).foregroundStyle(Theme.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !isOK, let action = result.flatMap(Self.primaryAction) {
                    Button(action == .applyFix ? (fallbackTitle ?? action.label) : action.label) {
                        model.doctor.perform(action, checkID: checkID, model: model)
                    }
                    .controlSize(.small)
                    .secondaryActionStyle()
                    .disabled(model.doctor.runningActionID != nil)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Theme.primarySoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

/// A prevention check placed on a page, with its text in the interface language.
struct PageHint {
    let checkID: String
    let text: String
    var fallbackTitle: String?
}

extension AppModel {
    /// Every prevention check of a page (the hint hides itself once the check is satisfied). Worktree
    /// duplication is shown per repository card instead.
    func pageHints(_ section: MainSection) -> [PageHint] {
        switch section {
        case .projects:
            [PageHint(checkID: "cargo-build-cache",
                      text: L("Each Rust project and worktree compiles its dependencies into its own target/. sccache shares compiled crates.",
                              "Mỗi dự án Rust và worktree build dependency vào target/ riêng. sccache dùng chung kết quả biên dịch."),
                      fallbackTitle: L("Turn on sccache", "Bật sccache")),
             PageHint(checkID: "npm-to-pnpm",
                      text: L("npm and yarn projects copy every dependency into their own node_modules; pnpm hard-links them from one store.",
                              "Dự án npm và yarn sao chép dependency vào node_modules riêng; pnpm hard-link từ một kho chung."))]
        case .caches:
            [PageHint(checkID: "terraform-plugin-cache",
                      text: L("Each .terraform folder downloads its own providers. A shared plugin cache stores each version once.",
                              "Mỗi thư mục .terraform tải provider riêng. Plugin cache dùng chung chỉ lưu mỗi phiên bản một lần."),
                      fallbackTitle: L("Turn on plugin cache", "Bật plugin cache")),
             PageHint(checkID: "pnpm-global-virtual-store",
                      text: L("pnpm's global virtual store lets projects link installed packages instead of keeping their own copies.",
                              "Global virtual store của pnpm cho dự án liên kết tới gói đã cài thay vì giữ bản riêng."))]
        case .docker:
            [PageHint(checkID: "docker-build-cache-gc",
                      text: L("The build cache grows without limit. A garbage-collection cap keeps it at 20 GB.",
                              "Build cache tăng không giới hạn. Đặt giới hạn dọn tự động để giữ ở mức 20 GB."),
                      fallbackTitle: L("Set the cap", "Đặt giới hạn"))]
        case .rest:
            [PageHint(checkID: "time-machine-local-snapshots",
                      text: L("Local Time Machine snapshots keep the space of deleted files until macOS thins them.",
                              "Snapshot Time Machine cục bộ giữ chỗ của file đã xoá cho tới khi macOS dọn chúng."))]
        case .overview:
            []
        }
    }
}

extension PreventionHint {
    /// The action that prevents the problem: a config fix, a command or a guide before cleaning or rechecking.
    static func primaryAction(_ result: CheckResult) -> CheckAction? {
        func rank(_ action: CheckAction) -> Int {
            switch action {
            case .applyFix: 0
            case .run: 1
            case .open: 2
            case .cleanArtifacts: 3
            case .recheck: 4
            }
        }
        return result.actions.min { rank($0) < rank($1) }
    }
}

extension DoctorModel {
    /// Runs a check's action: config fixes and commands are confirmed first (`DoctorConfirmationSheet`).
    func perform(_ action: CheckAction, checkID: String, model: AppModel) {
        switch action {
        case .applyFix:
            proposeFix(checkID, activity: model.activity)
        case .run:
            confirmation = .command(checkID: checkID, action: action)
        case .recheck:
            run(report: model.report, caches: model.caches.report)
        case .open(_, _, let target):
            let url = target.hasPrefix("http") ? URL(string: target) : URL(fileURLWithPath: target)
            guard let url else { return }
            var isDirectory: ObjCBool = false
            if url.isFileURL, FileManager.default.fileExists(atPath: target, isDirectory: &isDirectory), isDirectory.boolValue {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else if !NSWorkspace.shared.open(url) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        case .cleanArtifacts(let kinds, let days):
            let projects = model.projectsNow()
            let builds = (projects.plan + projects.manualCandidates.values.joined()).filter { candidate in
                candidate.action == .deleteArtifact && candidate.kind.map(kinds.contains) == true && (candidate.idleDays ?? 0) >= days
            }
            var seen = Set<String>()
            model.reviewProjectBuilds(builds.filter { seen.insert($0.path).inserted })
        }
    }
}

extension View {
    /// The doctor sheet (fix or command confirmation), attached once to the window.
    func doctorDialogs(_ model: AppModel) -> some View {
        background {
            // Its own view: one sheet per view (the window also presents the review and details sheets).
            DoctorSheetHost(model: model)
        }
    }
}

private struct DoctorSheetHost: View {
    let model: AppModel

    var body: some View {
        @Bindable var doctor = model.doctor
        Color.clear.sheet(item: $doctor.confirmation) { DoctorConfirmationSheet(model: model, confirmation: $0) }
    }
}

/// Confirms a config fix (the full diff, scrollable) or a command (what it does and its exact command line),
/// in the same layout as the review sheet.
struct DoctorConfirmationSheet: View {
    let model: AppModel
    let confirmation: DoctorModel.Confirmation
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        switch confirmation {
        case .fix(_, let change):
            ActionSheetLayout(
                title: L("Edit \(change.path.abbreviatingHome)?", "Sửa \(change.path.abbreviatingHome)?"),
                subtitle: change.originalContents == nil
                    ? L("The file will be created.", "File sẽ được tạo mới.")
                    : L("The current file is backed up first.", "File hiện tại sẽ được sao lưu trước.")
            ) {
                MonospacedBlock(text: change.diff, diff: true)
                if !change.directoriesToCreate.isEmpty {
                    Text(L("Also creates: ", "Tạo thêm: ") + change.directoriesToCreate.map(\.abbreviatingHome).joined(separator: ", "))
                        .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } footer: {
                if !change.followUp.isEmpty {
                    Text(L("Afterwards: ", "Sau đó: ") + change.followUp.joined(separator: " "))
                        .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                        .lineLimit(3)
                }
            } buttons: {
                cancel
                Button(L("Write config", "Ghi cấu hình")) {
                    model.doctor.applyFix(change, report: model.report, activity: model.activity)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(ThemeButtonStyle(kind: .primary))
            }
        case .command(let checkID, let action):
            ActionSheetLayout(title: action.label, subtitle: nil) {
                if !action.explanation.isEmpty {
                    Text(action.explanation).font(Theme.font(13)).fixedSize(horizontal: false, vertical: true)
                }
                MonospacedBlock(text: "$ " + (action.commandLine ?? ""))
            } footer: {
                Text(L("Runs in the background; its progress and output show at the bottom of the window.",
                       "Chạy nền; tiến trình và output hiện ở cuối cửa sổ."))
                    .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            } buttons: {
                cancel
                Button(L("Run", "Chạy")) {
                    model.doctor.runCommand(action, checkID: checkID, report: model.report, activity: model.activity)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(ThemeButtonStyle(kind: .primary))
                .disabled(model.doctor.runningActionID != nil)
            }
        }
    }

    private var cancel: some View {
        Button(L("Cancel", "Huỷ")) { dismiss() }
            .keyboardShortcut(.cancelAction)
            .secondaryActionStyle()
    }
}
