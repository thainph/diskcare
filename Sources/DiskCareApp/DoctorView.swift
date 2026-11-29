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

    func run(report: ScanReport?, caches: CacheReport? = nil) {
        guard !isRunning else { return }
        isRunning = true
        lastReportDate = report?.scannedAt
        lastCaches = caches
        Task {
            results = await Task.detached(priority: .utility) {
                Doctor.run(DoctorContext(report: report, cacheReport: caches))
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
            return L("Clean \(names) idle ≥ \(days) days…", "Dọn \(names) bỏ ≥ \(days) ngày…")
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

/// Prevention advisor: config checks with estimated savings and one-click actions.
/// Self-contained: pass the latest scan report; the view owns its model.
struct DoctorView: View {
    let report: ScanReport?
    var caches: CacheReport?
    var showsHeader = true
    /// nil = no inner scroll view (the host page scrolls).
    var listMaxHeight: CGFloat? = 260
    /// Check to mark (and let the host scroll to, rows carry their check id).
    var highlightedCheck: String?
    /// Called once results are on screen, so the host can scroll to `highlightedCheck`.
    var onResultsShown: (() -> Void)?
    /// Opens the cleanup review for build folders of these kinds; returns how many were selected.
    var onCleanArtifacts: ((Set<ArtifactKind>, Int) -> Int)?
    @State private var model = DoctorModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsHeader { HStack {
                Text(L("Doctor", "Kiểm tra cấu hình")).font(.headline)
                Spacer()
                if model.isRunning { ProgressView().controlSize(.small) }
                Button {
                    model.run(report: report, caches: caches)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(model.isRunning)
                .help(L("Run checks again", "Kiểm tra lại"))
                .accessibilityLabel(L("Run checks again", "Kiểm tra lại"))
            } }
            if let message = model.message {
                StatusBanner(message: message, isError: model.messageIsError)
            }
            if model.results.isEmpty {
                HStack(spacing: 8) {
                    if model.isRunning { ProgressView().controlSize(.small) }
                    Text(model.isRunning ? L("Checking…", "Đang kiểm tra…") : L("No results yet", "Chưa có kết quả"))
                }
                .font(.callout).foregroundStyle(.secondary)
            } else {
                let list = VStack(alignment: .leading, spacing: 0) {
                    ForEach(sortedResults) { result in
                        if result.id != sortedResults.first?.id { Divider() }
                        CheckRow(result: result, runningActionID: model.runningActionID, isBusy: model.isRunning) { perform($0, for: result) }
                            .padding(.vertical, 12)
                            .padding(.horizontal, result.id == highlightedCheck ? 8 : 0)
                            .background(result.id == highlightedCheck ? Color.accentColor.opacity(0.1) : .clear,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .id(result.id)
                    }
                }
                if let listMaxHeight {
                    ScrollView { list }.frame(maxHeight: listMaxHeight)
                } else {
                    list
                }
            }
        }
        .task(id: report?.scannedAt) { model.refreshIfNeeded(report: report, caches: caches) }
        .onChange(of: model.results.count) { onResultsShown?() }
        .onAppear { if !model.results.isEmpty { onResultsShown?() } }
        .confirmationDialog(
            L("Edit \(model.pendingChange?.change.path.abbreviatingHome ?? "config")?",
              "Sửa \(model.pendingChange?.change.path.abbreviatingHome ?? "cấu hình")?"),
            isPresented: $model.isConfirmingFix
        ) {
            Button(L("Write config", "Ghi cấu hình")) { model.applyPendingFix(report: report) }
        } message: {
            Text(confirmMessage)
        }
        .confirmationDialog(
            model.pendingCommand?.label ?? "",
            isPresented: $model.isConfirmingCommand
        ) {
            Button(L("Run", "Chạy")) { model.runPendingCommand(report: report) }
        } message: {
            Text((model.pendingCommand?.explanation ?? "") + "\n\n" + (model.pendingCommand?.commandLine ?? ""))
        }
    }

    private func perform(_ action: CheckAction, for result: CheckResult) {
        switch action {
        case .applyFix:
            model.proposeFix(result.id)
        case .run:
            model.pendingCommand = action
        case .recheck:
            model.run(report: report, caches: caches)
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
            let count = onCleanArtifacts?(Set(kinds), days) ?? 0
            if count == 0 {
                model.show(L("Nothing to clean: no \(kinds.map(\.displayName).joined(separator: ", ")) idle for \(days) days.",
                             "Không có gì để dọn: không có \(kinds.map(\.displayName).joined(separator: ", ")) nào bỏ ≥ \(days) ngày."))
            }
        }
    }

    /// Actionable items first: warnings, then suggestions with savings, then OK.
    private var sortedResults: [CheckResult] {
        func rank(_ status: CheckStatus) -> Int {
            switch status {
            case .warning: 0
            case .info: 1
            case .ok: 2
            }
        }
        return model.results.sorted {
            (rank($0.status), -($0.estimatedSavingsBytes ?? 0)) < (rank($1.status), -($1.estimatedSavingsBytes ?? 0))
        }
    }

    private var confirmMessage: String {
        guard let change = model.pendingChange?.change else { return "" }
        let backup = change.originalContents == nil
            ? L("The file will be created.", "File sẽ được tạo mới.")
            : L("The current file is backed up first.", "File hiện tại sẽ được sao lưu trước.")
        let added = change.newContents.split(separator: "\n").map(String.init)
            .filter { !(change.originalContents ?? "").split(separator: "\n").map(String.init).contains($0) }
        return backup + L("\n\nAdds:\n", "\n\nThêm:\n") + added.joined(separator: "\n")
    }
}

/// One check: status, finding, savings, its action buttons and expandable details.
private struct CheckRow: View {
    let result: CheckResult
    let runningActionID: String?
    let isBusy: Bool
    let perform: (CheckAction) -> Void
    @State private var expanded = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color)
                .accessibilityLabel(statusText)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(result.title).fontWeight(.medium)
                    Spacer()
                    if let savings = result.estimatedSavingsBytes, savings > 0, result.status != .ok {
                        Text(L("saves ~\(ByteFormat.string(savings))", "tiết kiệm ~\(ByteFormat.string(savings))"))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Text(result.finding).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if result.status != .ok, !result.actions.isEmpty {
                    actionButtons.padding(.top, 2)
                }
                if hasDetails {
                    DisclosureGroup(isExpanded: $expanded) {
                        VStack(alignment: .leading, spacing: 6) {
                            if let fix = result.fix, result.status != .ok {
                                Text(fix).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            if !result.details.isEmpty {
                                Text(result.details.joined(separator: "\n"))
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.top, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        Text(L("Details", "Chi tiết")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.callout)
    }

    private var hasDetails: Bool { !result.details.isEmpty || (result.fix != nil && result.status != .ok) }

    private var actionButtons: some View {
        HStack(spacing: 8) {
            ForEach(Array(result.actions.enumerated()), id: \.element.id) { index, action in
                let button = Button {
                    perform(action)
                } label: {
                    HStack(spacing: 5) {
                        if runningActionID == action.id { ProgressView().controlSize(.mini) }
                        Text(action.label)
                    }
                }
                .controlSize(.small)
                .disabled(runningActionID != nil || isBusy)
                if index == 0 {
                    button.primaryActionStyle()
                } else {
                    button.secondaryActionStyle()
                }
            }
        }
    }

    private var statusText: String {
        switch result.status {
        case .ok: L("OK", "Ổn")
        case .warning: L("Warning", "Cảnh báo")
        case .info: L("Suggestion", "Gợi ý")
        }
    }

    private var icon: String {
        switch result.status {
        case .ok: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    private var color: Color {
        switch result.status {
        case .ok: .green
        case .warning: .orange
        case .info: .blue
        }
    }
}
