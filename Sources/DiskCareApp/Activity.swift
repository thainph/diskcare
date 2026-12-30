import AppKit
import DiskCareCore
import Observation
import SwiftUI

/// What one finished action reports at the bottom of the window (and as one line on the Overview and in the
/// menu popover).
struct ActivityNotice: Identifiable {
    enum Style {
        case success, warning, error

        var icon: String {
            switch self {
            case .success: "checkmark.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .error: "xmark.octagon.fill"
            }
        }

        var color: Color {
            switch self {
            case .success: Theme.success
            case .warning: Theme.abnormal
            case .error: Theme.destructive
            }
        }
    }

    /// A follow-up offered right on the notice ("Turn on for Cargo").
    struct Action {
        let title: String
        let perform: @MainActor () -> Void
    }

    let id = UUID()
    var style: Style
    var title: String
    /// Second line, kept short; the full story goes in `details`.
    var message: String?
    var details: ActivityDetails?
    var action: Action?
    /// A success that still asks for something (a follow-up step): it waits for the user too.
    var keepsOpen = false

    /// Successes go away on their own; warnings, errors and offered next steps wait for the user.
    var autoHides: Bool { style == .success && !keepsOpen && action == nil }

    /// "Cleaned 3/4 items · Failed: …" for one-line places.
    var line: String { [title, message].compactMap { $0 }.joined(separator: " · ") }
}

/// The full story behind a notice, shown in a scrollable sheet: a list of failures and/or command output.
struct ActivityDetails {
    var title: String
    var summary: String?
    /// "perm-inline – 1 uncommitted changes".
    var rows: [(title: String, detail: String)] = []
    /// Full command output, monospaced.
    var output: String?
}

/// A long action running now (a doctor command); cleanups keep their own `CleanupProgress`.
struct RunningActivity: Identifiable {
    let id: UUID
    var title: String
    /// The command line, shown until the command prints something.
    var detail: String?
    /// The latest line the command printed.
    var latestLine: String?
}

/// One place for everything long the app does: what runs now and how the last actions ended. Rendered as
/// one queue in the window's bottom bar (`ActivityStack`) and summarised in one line (`ActivityStatusLine`).
@MainActor
@Observable
final class ActivityCenter {
    /// At most this many notices are kept on screen; the oldest (successes first) make room.
    static let maxNotices = 3
    static let successLifetime: Duration = .seconds(6)

    private(set) var running: [RunningActivity] = []
    /// Newest first.
    private(set) var notices: [ActivityNotice] = []
    /// The notice whose details sheet is open.
    var shownDetails: ActivityNotice? {
        didSet {
            // Its hide timer may have fired while the details were open: give it a fresh one on close.
            guard let closed = oldValue, closed.id != shownDetails?.id, closed.autoHides,
                  notices.contains(where: { $0.id == closed.id }) else { return }
            scheduleHide(closed.id)
        }
    }

    // MARK: Running

    @discardableResult
    func begin(_ title: String, detail: String? = nil) -> UUID {
        let id = UUID()
        running.append(RunningActivity(id: id, title: title, detail: detail))
        return id
    }

    func update(_ id: UUID, latestLine: String) {
        guard let index = running.firstIndex(where: { $0.id == id }), running[index].latestLine != latestLine else { return }
        running[index].latestLine = latestLine
    }

    /// Ends a running activity, posting how it went.
    func end(_ id: UUID, with notice: ActivityNotice?) {
        running.removeAll { $0.id == id }
        if let notice { post(notice) }
    }

    func isRunning(_ id: UUID) -> Bool { running.contains { $0.id == id } }

    // MARK: Notices

    func post(_ notice: ActivityNotice) {
        notices.insert(notice, at: 0)
        while notices.count > Self.maxNotices {
            // Drop the oldest success first, so an error is not pushed away by later successes.
            if let index = notices.lastIndex(where: { $0.autoHides }) {
                notices.remove(at: index)
            } else {
                notices.removeLast()
            }
        }
        if notice.autoHides { scheduleHide(notice.id) }
    }

    /// Hides a success after `successLifetime`, unless its details are open then (closing them reschedules).
    private func scheduleHide(_ id: UUID) {
        Task { [weak self] in
            try? await Task.sleep(for: Self.successLifetime)
            guard let self, shownDetails?.id != id else { return }
            dismiss(id)
        }
    }

    func dismiss(_ id: UUID) {
        notices.removeAll { $0.id == id }
    }

    func dismissAll() {
        notices.removeAll()
    }

    func showDetails(_ notice: ActivityNotice) {
        shownDetails = notice
    }

    /// At most `limit` notices for the bottom bar, newest on top. When some must wait, those asking for the
    /// user (errors, warnings, next steps) are kept before successes that hide on their own anyway.
    func visibleNotices(limit: Int) -> [ActivityNotice] {
        guard notices.count > limit else { return notices }
        let kept = Set(notices.indices.sorted { a, b in
            (notices[a].autoHides ? 1 : 0, a) < (notices[b].autoHides ? 1 : 0, b)
        }.prefix(limit))
        return notices.indices.filter(kept.contains).map { notices[$0] }
    }

    /// The newest notice, for one-line places.
    var latest: ActivityNotice? { notices.first }
}

extension ActivityNotice {
    /// Destructive actions are turned off for this copy of DiskCare (`SupportDirectory`).
    static func refusal(_ text: String) -> ActivityNotice {
        ActivityNotice(style: .error, title: L("Cleaning is turned off", "Đã tắt chức năng dọn"), message: text,
                       details: ActivityDetails(title: L("Cleaning is turned off", "Đã tắt chức năng dọn"), summary: text))
    }
}

// MARK: Bottom bar

/// The bottom of the window, top to bottom: notices (newest on top), running actions (cleanup progress
/// with Stop, commands with their latest output line), then the page's selection bar. Three notices show,
/// two above a selection bar so the page keeps its room; the others wait (`visibleNotices`). A running cleanup
/// replaces the selection bar: nothing can be picked while it runs.
struct ActivityStack<Selection: View>: View {
    static var noticesAboveSelection: Int { 2 }

    let model: AppModel
    /// The page has a selection bar to show (`selection` renders it).
    let showsSelection: Bool
    @ViewBuilder let selection: () -> Selection

    var body: some View {
        let activity = model.activity
        let selectionShown = showsSelection && model.cleanupProgress == nil
        let limit = selectionShown ? Self.noticesAboveSelection : ActivityCenter.maxNotices
        VStack(spacing: 8) {
            ForEach(activity.visibleNotices(limit: limit)) { notice in
                NoticeRow(activity: activity, notice: notice)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            ForEach(activity.running) { task in
                RunningActivityRow(task: task)
            }
            if let progress = model.cleanupProgress {
                CleanupProgressBar(model: model, progress: progress)
            } else {
                selection()
            }
        }
        .animation(.snappy(duration: 0.25), value: activity.notices.map(\.id))
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.bottom, 18)
    }
}

/// One finished action: icon, what happened, its follow-up, Details and close.
struct NoticeRow: View {
    let activity: ActivityCenter
    let notice: ActivityNotice

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: notice.style.icon).foregroundStyle(notice.style.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title).font(Theme.font(13, .medium)).lineLimit(1).truncationMode(.tail)
                if let message = notice.message {
                    Text(message).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(notice.line)
            if let action = notice.action {
                Button(action.title) {
                    activity.dismiss(notice.id)
                    action.perform()
                }
                .buttonStyle(ThemeButtonStyle(kind: .primary))
                .controlSize(.small)
            }
            if notice.details != nil {
                Button(L("Details", "Chi tiết")) { activity.showDetails(notice) }
                    .secondaryActionStyle()
                    .controlSize(.small)
            }
            Button { activity.dismiss(notice.id) } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.mutedForeground)
            .help(L("Dismiss", "Đóng"))
            .accessibilityLabel(L("Dismiss", "Đóng"))
        }
        .bottomBarSurface(opaque: true)
        .accessibilityElement(children: .contain)
    }
}

/// A command running now: indeterminate progress and the latest line it printed.
struct RunningActivityRow: View {
    let task: RunningActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title).font(Theme.font(13, .medium)).lineLimit(1)
                    if let line = task.latestLine ?? task.detail {
                        Text(line).font(Theme.mono(11)).foregroundStyle(Theme.mutedForeground)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ProgressView().progressViewStyle(.linear)
        }
        .bottomBarSurface(opaque: true)
    }
}

// MARK: One line

/// One line of what runs now or how the last action ended, for the Overview card and the menu popover.
struct ActivityStatusLine: View {
    let model: AppModel
    @Environment(\.isPageVisible) private var isVisible

    var body: some View {
        if !isVisible {
            EmptyView()
        } else if let progress = model.cleanupProgress {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(progress.line).font(Theme.font(13)).lineLimit(1).truncationMode(.middle)
                }
                ProgressView(value: progress.fraction)
            }
        } else if let task = model.activity.running.last {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text([task.title, task.latestLine].compactMap { $0 }.joined(separator: " · "))
                    .font(Theme.font(13)).lineLimit(1).truncationMode(.middle)
            }
        } else if let notice = model.activity.latest {
            Label(notice.line, systemImage: notice.style.icon)
                .font(Theme.font(13))
                .foregroundStyle(notice.style.color)
                .lineLimit(2)
                .truncationMode(.tail)
        }
    }
}

/// Kept for callers of the old name (menu popover).
typealias CleanupStatusLine = ActivityStatusLine

// MARK: Sheets

/// Title, a scrollable body, an explanation and the button row; the header and buttons always show and
/// the whole sheet fits the window. Shared by the review, doctor and details sheets.
struct ActionSheetLayout<Content: View, Footer: View, Buttons: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer
    @ViewBuilder let buttons: () -> Buttons
    /// Measured heights: the scrolling part takes what it needs up to what the header, footer and buttons leave.
    @State private var contentHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 40
    @State private var footerHeight: CGFloat = 0

    var body: some View {
        // The sheet never grows past the window it is attached to (or the screen).
        let maxHeight = max(360, ActionSheetLayout.availableHeight - 40)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Theme.font(15, .bold)).lineLimit(2).truncationMode(.middle)
                if let subtitle {
                    Text(subtitle).font(Theme.font(12)).foregroundStyle(Theme.mutedForeground).lineLimit(2)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(contentHeight, 40), max(120, maxHeight - chrome)))
            footer()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
            HStack(spacing: 8) {
                Spacer()
                buttons()
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 560)
        .frame(maxHeight: maxHeight)
        .foregroundStyle(Theme.foreground)
        .background(AuroraBackground(drifts: false))
    }

    /// Everything but the scrolling part: padding, header, footer, buttons and the spacing between them.
    private var chrome: CGFloat { 44 + headerHeight + footerHeight + 32 + 36 }

    @MainActor
    static var availableHeight: CGFloat {
        let window = NSApp.windows.first { $0.identifier?.rawValue.contains(MainWindow.windowID) == true && $0.isVisible }
        return window?.contentLayoutRect.height ?? NSScreen.main?.visibleFrame.height ?? 640
    }
}

/// Monospaced text that scrolls with the sheet and can be selected. Up to 256 KB of command output: only the
/// last `maxLines` lines are shown (Copy in the details sheet copies everything), rendered lazily, and a
/// single huge line is cut.
struct MonospacedBlock: View {
    static let maxLineLength = 2_000

    let diff: Bool
    private let lines: [Substring]
    private let hiddenLines: Int

    init(text: String, diff: Bool = false, maxLines: Int = 500) {
        self.diff = diff
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        lines = Array(all.suffix(maxLines))
        hiddenLines = all.count - lines.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if hiddenLines > 0 {
                Text(L("Showing the last \(lines.count) lines; \(hiddenLines) earlier lines are left out (Copy copies everything).",
                       "Chỉ hiện \(lines.count) dòng cuối; bỏ qua \(hiddenLines) dòng trước đó (Sao chép sẽ chép đủ)."))
                    .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines.indices, id: \.self) { index in
                    let line = lines[index]
                    Text(line.isEmpty ? " " : line.count > Self.maxLineLength ? String(line.prefix(Self.maxLineLength)) + " …" : String(line))
                        .font(Theme.mono(11))
                        .foregroundStyle(color(line))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .textSelection(.enabled)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentSurface(cornerRadius: 10)
        }
    }

    private func color(_ line: Substring) -> Color {
        guard diff else { return Theme.foreground }
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("@@") { return Theme.mutedForeground }
        if line.hasPrefix("+") { return Theme.success }
        if line.hasPrefix("-") { return Theme.destructive }
        return Theme.foreground
    }
}

extension View {
    /// The details sheet of the activity center, attached once to the window.
    func activityDetailsSheet(_ activity: ActivityCenter) -> some View {
        background {
            // Its own view: one sheet per view (the window also presents the review and doctor sheets).
            ActivityDetailsHost(activity: activity)
        }
    }
}

private struct ActivityDetailsHost: View {
    @Bindable var activity: ActivityCenter

    var body: some View {
        Color.clear.sheet(item: $activity.shownDetails) { ActivityDetailsSheet(notice: $0) }
    }
}

/// The full failure list or command output behind a notice.
struct ActivityDetailsSheet: View {
    let notice: ActivityNotice
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let details = notice.details ?? ActivityDetails(title: notice.title, summary: notice.message)
        ActionSheetLayout(title: details.title, subtitle: details.summary) {
            if !details.rows.isEmpty {
                LazyVStack(spacing: 0) {
                    ForEach(Array(details.rows.enumerated()), id: \.offset) { index, row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).font(Theme.font(13, .semibold)).lineLimit(1).truncationMode(.middle)
                            Text(row.detail).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8).padding(.horizontal, 12)
                        .overlay(alignment: .top) {
                            if index > 0 { Rectangle().fill(Theme.glassBorder).frame(height: 1) }
                        }
                    }
                }
                .contentSurface(cornerRadius: 12)
            }
            if let output = details.output, !output.isEmpty {
                MonospacedBlock(text: output)
            }
        } footer: {
            EmptyView()
        } buttons: {
            Button(L("Copy", "Sao chép")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(copyText(details), forType: .string)
            }
            .secondaryActionStyle()
            Button(L("Close", "Đóng")) { dismiss() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(ThemeButtonStyle(kind: .primary))
        }
    }

    private func copyText(_ details: ActivityDetails) -> String {
        ([details.title, details.summary].compactMap { $0 } + details.rows.map { "\($0.title) – \($0.detail)" } + [details.output].compactMap { $0 })
            .joined(separator: "\n")
    }
}
