import AppKit
import DiskCareCore
import Observation
import SwiftUI

/// Runs doctor checks off the main thread, applies auto-fixes and runs check actions after confirmation.
@MainActor
@Observable
final class DoctorModel {
    private(set) var results: [CheckResult] = []
    private(set) var isRunning = false
    private(set) var message: String?
    private(set) var messageIsError = false
    /// Fix awaiting confirmation.
    var pendingChange: (checkID: String, change: ConfigChange)?
    /// Command awaiting confirmation.
    var pendingCommand: CheckAction?
    /// Action currently running (its id), shown as a spinner on its button.
    private(set) var runningActionID: String?

    /// Drive the confirmation dialogs through key paths (see `AppModel` on closure bindings).
    var isConfirmingFix: Bool {
        get { pendingChange != nil }
        set { if !newValue { pendingChange = nil } }
    }

    var isConfirmingCommand: Bool {
        get { pendingCommand != nil }
        set { if !newValue { pendingCommand = nil } }
    }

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

    func proposeFix(_ checkID: String) {
        do {
            if let change = try Doctor.proposedChange(for: checkID) {
                pendingChange = (checkID, change)
            } else {
                show(L("Already configured.", "Đã được cấu hình."))
            }
        } catch {
            show("\(error)", isError: true)
        }
    }

    func applyPendingFix(report: ScanReport?) {
        guard let pending = pendingChange else { return }
        pendingChange = nil
        do {
            let applied = try pending.change.apply()
            show(L("Updated \(applied.path.abbreviatingHome)", "Đã cập nhật \(applied.path.abbreviatingHome)")
                + (applied.backupPath.map { L(" (backup: \(URL(fileURLWithPath: $0).lastPathComponent))", " (bản sao lưu: \(URL(fileURLWithPath: $0).lastPathComponent))") } ?? "")
                + (applied.followUp.first.map { L(". Next: \($0)", ". Bước tiếp: \($0)") } ?? ""))
        } catch {
            show(L("Fix failed: \(error)", "Sửa không thành công: \(error)"), isError: true)
        }
        run(report: report, caches: lastCaches)
    }

    /// Runs the confirmed command in the background, reports its outcome and re-checks.
    func runPendingCommand(report: ScanReport?) {
        guard let action = pendingCommand, case .run(let id, _, let executable, let arguments) = action else { return }
        pendingCommand = nil
        runningActionID = id
        message = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                ProcessRunner.execute(executable, arguments, timeout: 900)
            }.value
            runningActionID = nil
            let title = action.label
            switch result {
            case .some((0, _)):
                show(L("Done: \(title).", "Đã xong: \(title)."))
            case .some((let status, let output)):
                show(L("\(title) failed (exit \(status))", "\(title) không thành công (mã \(status))")
                     + (output.isEmpty ? "" : ": " + (output.split(separator: "\n").last.map(String.init) ?? "")), isError: true)
            case .none:
                show(L("\(title) could not run or timed out.", "\(title) không chạy được hoặc quá thời gian."), isError: true)
            }
            run(report: report, caches: lastCaches)
        }
    }

    func dismissMessage() { message = nil }

    func show(_ text: String, isError: Bool = false) {
        message = text
        messageIsError = isError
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
            return L("Installs sccache with Homebrew. Afterwards use Fix config… to turn it on for Cargo.",
                     "Cài sccache bằng Homebrew. Sau đó bấm Sửa cấu hình… để bật cho Cargo.")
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
/// and the check's first action (fix config, install, open a guide), confirmed by `doctorDialogs`.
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
    /// Runs a check's action: config fixes and commands are confirmed first (`doctorDialogs`).
    func perform(_ action: CheckAction, checkID: String, model: AppModel) {
        switch action {
        case .applyFix:
            proposeFix(checkID)
        case .run:
            pendingCommand = action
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

    var confirmMessage: String {
        guard let change = pendingChange?.change else { return "" }
        let backup = change.originalContents == nil
            ? L("The file will be created.", "File sẽ được tạo mới.")
            : L("The current file is backed up first.", "File hiện tại sẽ được sao lưu trước.")
        let added = change.newContents.split(separator: "\n").map(String.init)
            .filter { !(change.originalContents ?? "").split(separator: "\n").map(String.init).contains($0) }
        return backup + L("\n\nAdds:\n", "\n\nThêm:\n") + added.joined(separator: "\n")
    }
}

extension View {
    /// Confirmations for prevention fixes and commands, attached once to the window.
    /// - Parameter report: read when a fix is confirmed, so the window does not re-render with every report.
    func doctorDialogs(_ doctor: DoctorModel, report: @escaping @MainActor () -> ScanReport?) -> some View {
        modifier(DoctorDialogs(doctor: doctor, report: report))
    }
}

private struct DoctorDialogs: ViewModifier {
    @Bindable var doctor: DoctorModel
    let report: @MainActor () -> ScanReport?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                L("Edit \(doctor.pendingChange?.change.path.abbreviatingHome ?? "config")?",
                  "Sửa \(doctor.pendingChange?.change.path.abbreviatingHome ?? "cấu hình")?"),
                isPresented: $doctor.isConfirmingFix
            ) {
                Button(L("Write config", "Ghi cấu hình")) { doctor.applyPendingFix(report: report()) }
            } message: {
                Text(doctor.confirmMessage)
            }
            .confirmationDialog(doctor.pendingCommand?.label ?? "", isPresented: $doctor.isConfirmingCommand) {
                Button(L("Run", "Chạy")) { doctor.runPendingCommand(report: report()) }
            } message: {
                Text((doctor.pendingCommand?.explanation ?? "") + "\n\n" + (doctor.pendingCommand?.commandLine ?? ""))
            }
            .overlay(alignment: .top) {
                if let message = doctor.message {
                    StatusBanner(message: message, isError: doctor.messageIsError) { doctor.dismissMessage() }
                        .padding(.horizontal, Metrics.pagePadding).padding(.top, 8)
                }
            }
    }
}
