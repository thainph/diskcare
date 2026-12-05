import AppKit
import DiskCareCore
import SwiftUI

// MARK: Shared group and row

/// A tier of items: chip, note, "Select the group", then its rows.
struct ListGroupCard<Rows: View>: View {
    let tier: String
    let style: ChipStyle
    let note: String
    var selectAll: (() -> Void)?
    /// With `selectAll`: unticks the group; the link reads "Deselect the group" while all of it is ticked.
    var deselectAll: (() -> Void)?
    var isAllSelected: @MainActor () -> Bool = { false }
    @ViewBuilder var rows: () -> Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Chip(text: tier, style: style)
                Text(note).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                Spacer()
                if let selectAll {
                    let all = deselectAll != nil && isAllSelected()
                    Button(all ? L("Deselect the group", "Bỏ chọn nhóm") : L("Select the group", "Chọn cả nhóm")) {
                        if all { deselectAll?() } else { selectAll() }
                    }
                    .buttonStyle(.plain).font(Theme.font(11, .medium)).foregroundStyle(Theme.primary)
                }
            }
            .padding(.top, 12).padding(.bottom, 8)
            rows()
        }
        .padding(.horizontal, 16).padding(.bottom, 6)
        .contentSurface(cornerRadius: 14)
    }
}

/// Checkbox, name, short description and size. A selectable row has no buttons: a click anywhere on it
/// toggles it, and cleaning goes through the selection bar and its review. Report-only rows (no checkbox)
/// may keep one harmless action such as "Show in Finder".
struct ListItemRow: View {
    var isSelected: Binding<Bool>?
    let name: String
    let detail: String
    let bytes: Int64?
    /// Report-only rows: one non-destructive action.
    var actionTitle: String?
    /// Read here, not by the page (`isCleaning` flips at the start and end of every cleanup).
    var isDisabled: @MainActor () -> Bool = { false }
    /// Part of the running cleanup: shown next to the size. Read here, not by the page, so a progress
    /// update re-renders the rows only (and not at all on a hidden page).
    var cleanupState: @MainActor () -> RowCleanupState? = { nil }
    var action: (() -> Void)?
    @Environment(\.isPageVisible) private var isVisible

    var body: some View {
        let cleanupState = isVisible ? cleanupState() : nil
        let isDisabled = isVisible && isDisabled()
        VStack(spacing: 0) {
            Rectangle().fill(Theme.glassBorder).frame(height: 1)
            HStack(spacing: 12) {
                if let isSelected {
                    Toggle(isOn: isSelected) { EmptyView() }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .accessibilityLabel(name)
                        .disabled(isDisabled)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(Theme.font(13, .medium)).lineLimit(1).truncationMode(.middle)
                    Text(detail).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground).lineLimit(1).truncationMode(.middle)
                }
                .help(detail)
                Spacer(minLength: 8)
                if let cleanupState { RowCleanupBadge(state: cleanupState) }
                Text(bytes.map(ByteFormat.string) ?? "—").font(Theme.mono(12, .semibold)).frame(minWidth: 76, alignment: .trailing)
                if isSelected == nil, let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .controlSize(.small)
                        .secondaryActionStyle()
                        .disabled(isDisabled)
                }
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
            .onTapGesture {
                guard let isSelected, !isDisabled else { return }
                isSelected.wrappedValue.toggle()
            }
        }
    }
}

/// "Select all" / "Deselect all" at the top of a page with checkboxes.
struct SelectAllButton: View {
    let isAll: Bool
    let select: () -> Void
    let deselect: () -> Void

    var body: some View {
        Button {
            if isAll { deselect() } else { select() }
        } label: {
            Label(isAll ? L("Deselect all", "Bỏ chọn tất cả") : L("Select all", "Chọn tất cả"), systemImage: isAll ? "square" : "checkmark.square")
        }
        .secondaryActionStyle()
        .fixedSize()
    }
}

/// Opens a folder in Finder.
func revealInFinder(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
}

// MARK: Developer caches

struct CachesPage: View {
    @Bindable var model: AppModel

    var body: some View {
        ShownValue(read: { model.caches.report }) { content(report: $0) }
    }

    private func content(report: CacheReport?) -> some View {
        @Bindable var caches = model.caches
        return Page(model: model, section: .caches) {
            Text(L("Package manager, browser and Xcode caches. Safe items are preselected.",
                   "Cache của trình quản lý gói, trình duyệt và Xcode. Mục An toàn được chọn sẵn."))
            ForEach(model.pageHints(.caches), id: \.checkID) { hint in
                PreventionHint(model: model, text: hint.text, checkID: hint.checkID, fallbackTitle: hint.fallbackTitle)
            }
            if let report {
                let safeRows = entries(.safe, report)
                let rebuildRows = entries(.rebuild, report)
                let reportOnly = entries(.reportOnly, report).filter { $0.id != AppModel.appDataEntryID }
                if safeRows.isEmpty && rebuildRows.isEmpty && reportOnly.isEmpty {
                    EmptyState(icon: "checkmark.circle", title: L("Nothing to clean", "Không có gì cần dọn"),
                               message: L("All caches are empty.", "Tất cả cache đều trống."))
                } else {
                    CachesSelectAll(caches: caches, ids: [SafetyTier.safe, .rebuild].flatMap { tier in entries(tier, report).flatMap { ids($0, tier: tier) } })
                        .disabled(model.isCleaning)
                    group(.safe, report: report, caches: caches)
                    group(.rebuild, report: report, caches: caches)
                    if !reportOnly.isEmpty {
                        ListGroupCard(tier: L("Report only", "Chỉ xem"), style: .muted, note: L("never cleaned by DiskCare", "DiskCare không xoá")) {
                            ForEach(reportOnly) { entry in
                                ListItemRow(name: entry.title, detail: Self.keptWhole(entry) ?? entry.note ?? entry.paths.first?.abbreviatingHome ?? "", bytes: entry.bytes,
                                            actionTitle: L("Show in Finder", "Hiện trong Finder"), action: { revealInFinder(entry.paths.first ?? "") })
                            }
                        }
                    }
                }
            } else if model.isScanning {
                Card { Label { Text(L("Measuring caches…", "Đang đo cache…")) } icon: { PageSpinner() } }
            } else {
                EmptyState(icon: "circle.dashed", title: L("Caches appear after the first scan.", "Cache sẽ hiện sau lần quét đầu tiên."))
            }
        }
    }

    private func entries(_ tier: SafetyTier, _ report: CacheReport) -> [CacheEntry] {
        report.entries.filter { entry in
            entry.bytes > 0 && entry.tier == tier && (tier == .reportOnly || !ids(entry, tier: tier).isEmpty || !entry.manualItems.isEmpty)
        }
        .sorted { offered($0, tier: tier) > offered($1, tier: tier) }
    }

    /// What ticking the row cleans: the whole cache, or its recommended parts (old versions…). Never the
    /// manual picks, which have rows of their own.
    private func ids(_ entry: CacheEntry, tier: SafetyTier) -> [String] {
        entry.bulkSelectionIDs
    }

    private func offered(_ entry: CacheEntry, tier: SafetyTier) -> Int64 {
        size(entry, tier: tier) + entry.manualItems.reduce(0) { $0 + $1.estimatedFreedBytes }
    }

    private func size(_ entry: CacheEntry, tier: SafetyTier) -> Int64 {
        tier == .safe && entry.isCleanable ? entry.bytes : entry.recommendedItems.filter(\.isCleanable).reduce(0) { $0 + $1.estimatedFreedBytes }
    }

    @ViewBuilder
    private func group(_ tier: SafetyTier, report: CacheReport, caches: CachesModel) -> some View {
        @Bindable var caches = caches
        let rows = entries(tier, report)
        if !rows.isEmpty {
            ListGroupCard(
                tier: tier == .safe ? L("Safe", "An toàn") : L("Re-download", "Cần tải lại"), style: tier == .safe ? .ok : .info,
                note: tier == .safe ? L("re-created when needed", "tự tạo lại khi cần") : L("downloaded again the next time it is used", "tải lại ở lần dùng sau"),
                selectAll: { caches.selection.formUnion(rows.flatMap { ids($0, tier: tier) }) },
                deselectAll: { caches.selection.subtract(rows.flatMap { ids($0, tier: tier) }) },
                isAllSelected: { rows.flatMap { ids($0, tier: tier) }.allSatisfy(caches.selection.contains) }
            ) {
                ForEach(rows) { entry in
                    let ids = ids(entry, tier: tier)
                    if ids.isEmpty {
                        // Only manual picks: the row just names the cache, its parts are ticked below.
                        ListItemRow(name: entry.title, detail: Self.keptWhole(entry) ?? entry.note ?? "", bytes: nil)
                    } else {
                        ListItemRow(isSelected: $caches[allSelected: ids], name: entry.title, detail: detail(entry, tier: tier),
                                    bytes: size(entry, tier: tier), isDisabled: { model.isCleaning },
                                    cleanupState: { model.cleanupState(cacheIDs: ids) })
                    }
                    ForEach(entry.manualItems) { item in
                        ListItemRow(isSelected: $caches[selected: item.id], name: item.name, detail: item.reason ?? item.path.abbreviatingHome,
                                    bytes: item.estimatedFreedBytes, isDisabled: { model.isCleaning },
                                    cleanupState: { model.cleanupState(cacheIDs: [item.id]) })
                    }
                }
            }
        }
    }

    private func detail(_ entry: CacheEntry, tier: SafetyTier) -> String {
        if !(tier == .safe && entry.isCleanable) {
            let items = entry.recommendedItems.filter(\.isCleanable)
            let list = L("\(items.count) unused: ", "\(items.count) mục không dùng: ") + AppModel.shortList(items.map(\.name), limit: 3)
            return Self.keptWhole(entry).map { list + " · " + $0 } ?? list
        }
        switch entry.method {
        case .native: return entry.command ?? L("its own cleanup command", "lệnh dọn của công cụ")
        case .deleteContents: return entry.paths.first?.abbreviatingHome ?? ""
        case .reportOnly: return entry.note ?? ""
        }
    }
}

extension CachesPage {
    /// A Cargo profile left whole because something other than Cargo wrote folders into it (sidecars a
    /// build script copies in): what stays, and what to clean instead. Nil for every other entry.
    static func keptWhole(_ entry: CacheEntry) -> String? {
        let blocked = entry.items.filter { !$0.foreignEntries.isEmpty }
        guard !blocked.isEmpty else { return nil }
        let foreign = blocked.flatMap { item in item.foreignEntries.map { item.name + "/" + $0 + "/" } }.joined(separator: ", ")
        let offered = entry.items.filter { item in item.isCleanable && blocked.contains { item.path.hasPrefix($0.path + "/") } }
        let names = Set(offered.map { ($0.path as NSString).lastPathComponent })
        let parts = ["deps", "build", ".fingerprint", "examples", "incremental"].filter(names.contains).map { $0 + "/" }.joined(separator: ", ")
        if parts.isEmpty {
            return L("Contains \(foreign), which Cargo does not create: run `cargo clean` in the project.",
                     "Có \(foreign) không do Cargo tạo: hãy chạy `cargo clean` trong dự án.")
        }
        return L("Contains \(foreign), which Cargo does not create: clean \(parts) here (kept: those folders and the binaries), or run `cargo clean` in the project.",
                 "Có \(foreign) không do Cargo tạo: hãy dọn \(parts) ở đây (giữ lại các thư mục đó và file chạy), hoặc chạy `cargo clean` trong dự án.")
    }
}

/// Its own view: reading the selection here keeps the Caches page body out of every tick.
private struct CachesSelectAll: View {
    let caches: CachesModel
    let ids: [String]

    var body: some View {
        if !ids.isEmpty {
            SelectAllButton(isAll: ids.allSatisfy(caches.selection.contains),
                            select: { caches.selection.formUnion(ids) }, deselect: { caches.selection.subtract(ids) })
        }
    }
}

// MARK: Docker

struct DockerPage: View {
    @Bindable var model: AppModel

    var body: some View {
        ShownValue(read: { model.dockerReport }) { content(report: $0) }
    }

    private func content(report: DockerReport?) -> some View {
        Page(model: model, section: .docker) {
            if let report {
                if report.available {
                    Text(intro(report))
                    ForEach(model.pageHints(.docker), id: \.checkID) { hint in
                        PreventionHint(model: model, text: hint.text, checkID: hint.checkID, fallbackTitle: hint.fallbackTitle)
                    }
                    DockerSelectAll(model: model, all: Self.everything(report))
                        .disabled(model.isCleaning)
                    groups(report)
                } else {
                    EmptyState(
                        icon: "shippingbox",
                        title: L("Docker isn't running", "Docker chưa chạy"),
                        message: L("Start Docker Desktop or OrbStack, then scan again.", "Hãy mở Docker Desktop hoặc OrbStack rồi quét lại.")
                    ) {
                        Button(L("Scan now", "Quét ngay")) { model.scan() }
                            .secondaryActionStyle()
                            .disabled(model.isScanning || model.isCleaning)
                    }
                }
            } else {
                Card { Label { Text(L("Checking Docker…", "Đang kiểm tra Docker…")) } icon: { PageSpinner() } }
            }
        }
    }

    /// What "Select all" ticks: every part the page offers except named volumes, whose data is deleted
    /// for good. Those are only ever ticked one by one (or with their group's link).
    static func everything(_ report: DockerReport) -> DockerCleanupSelection {
        let anonymous = report.unusedVolumeGroups.filter(\.isAnonymous).reduce(Int64(0)) { $0 + $1.bytes }
        return DockerCleanupSelection(
            images: report.imagesBytes > 0, buildCache: report.buildCacheBytes > 0, containers: report.imagesBytes > 0,
            anonymousVolumes: anonymous > 0
        )
    }

    private func intro(_ report: DockerReport) -> String {
        let engine = (report.socketPath ?? "").lowercased().contains("orbstack") ? "OrbStack" : "Docker"
        return L("Read from \(engine). Named volumes are deleted for good, without a backup: tick them one by one.",
                 "Đọc từ \(engine). Volume có tên bị xoá vĩnh viễn, không sao lưu: hãy chọn từng cái.")
    }

    @ViewBuilder
    private func groups(_ report: DockerReport) -> some View {
        let anonymous = report.unusedVolumeGroups.filter(\.isAnonymous)
        let anonymousBytes = anonymous.reduce(Int64(0)) { $0 + $1.bytes }
        let named = report.unusedVolumeGroups.filter { !$0.isAnonymous }.flatMap(\.volumes)
        if report.buildCacheBytes > 0 {
            ListGroupCard(tier: L("Safe", "An toàn"), style: .ok, note: L("re-created on the next build", "tạo lại khi build"),
                          selectAll: { model.dockerBuildCacheSelected = true }, deselectAll: { model.dockerBuildCacheSelected = false },
                          isAllSelected: { model.dockerBuildCacheSelected }) {
                ListItemRow(isSelected: $model.dockerBuildCacheSelected, name: L("Build cache", "Build cache"),
                            detail: "docker builder prune", bytes: report.buildCacheBytes, isDisabled: { model.isCleaning },
                            cleanupState: { model.cleanupState(dockerPrefix: "pruneBuildCache:") })
            }
        }
        if report.imagesBytes > 0 || anonymousBytes > 0 {
            ListGroupCard(tier: L("Re-download", "Cần tải lại"), style: .info, note: L("no container uses them", "không container nào đang dùng"),
                          selectAll: {
                              if report.imagesBytes > 0 { model.dockerImagesSelected = true }
                              if anonymousBytes > 0 { model.dockerAnonymousVolumesSelected = true }
                          },
                          deselectAll: {
                              model.dockerImagesSelected = false
                              model.dockerAnonymousVolumesSelected = false
                          },
                          isAllSelected: {
                              (report.imagesBytes == 0 || model.dockerImagesSelected) && (anonymousBytes == 0 || model.dockerAnonymousVolumesSelected)
                          }) {
                if report.imagesBytes > 0 {
                    ListItemRow(isSelected: $model.dockerImagesSelected, name: report.imagesTitle,
                                detail: AppModel.shortList(report.unusedImages.map { $0.tags.first ?? $0.shortID }, limit: 4),
                                bytes: report.imagesBytes, isDisabled: { model.isCleaning },
                                cleanupState: { model.cleanupState(dockerPrefix: "removeImage:") ?? model.cleanupState(dockerPrefix: "removeContainer:") })
                }
                if anonymousBytes > 0 {
                    ListItemRow(isSelected: $model.dockerAnonymousVolumesSelected,
                                name: L("\(anonymous.flatMap(\.volumes).count) anonymous volumes", "\(anonymous.flatMap(\.volumes).count) volume ẩn danh"),
                                detail: L("scratch data of removed containers", "dữ liệu tạm của container đã xoá"),
                                bytes: anonymousBytes, isDisabled: { model.isCleaning })
                }
            }
        }
        if !named.isEmpty {
            ListGroupCard(tier: L("Named volumes", "Volume có tên"), style: .stale,
                          note: L("deleted for good · no backup", "xoá vĩnh viễn · không sao lưu"),
                          selectAll: { for volume in named { model[dockerVolume: volume.name] = true } },
                          deselectAll: { for volume in named { model[dockerVolume: volume.name] = false } },
                          isAllSelected: { named.allSatisfy { model[dockerVolume: $0.name] } }) {
                ForEach(named, id: \.name) { volume in
                    ListItemRow(isSelected: $model[dockerVolume: volume.name], name: volume.name,
                                detail: L("unused · may hold a database", "không dùng · có thể chứa database"),
                                bytes: volume.bytes, isDisabled: { model.isCleaning },
                                cleanupState: { model.cleanupState(dockerPrefix: "removeVolume:" + volume.name) })
                }
            }
        }
        if report.buildCacheBytes == 0 && report.imagesBytes == 0 && anonymousBytes == 0 && named.isEmpty {
            Card { Label(L("Nothing unused in Docker right now.", "Hiện không có gì thừa trong Docker."), systemImage: "checkmark.seal").foregroundStyle(Theme.mutedForeground) }
        }
    }
}

/// Its own view: reading the selection here keeps the Docker page body out of every tick.
private struct DockerSelectAll: View {
    let model: AppModel
    let all: DockerCleanupSelection

    var body: some View {
        let current = model.dockerSelection
        let isAll = (!all.buildCache || current.buildCache) && (!all.images || current.images) && (!all.containers || current.containers)
            && (!all.anonymousVolumes || current.anonymousVolumes) && Set(all.volumes).isSubset(of: current.volumes)
        if all.buildCache || all.images || all.anonymousVolumes || !all.volumes.isEmpty {
            SelectAllButton(isAll: isAll, select: { model.dockerSelection = all }, deselect: { model.dockerSelection = DockerCleanupSelection() })
        }
    }
}

// MARK: Everything else

/// Report only: app data, large folders the explorer found, and the system share nobody can measure.
struct RestPage: View {
    @Bindable var model: AppModel
    @Environment(\.isPageVisible) private var isVisible

    var body: some View {
        ShownValue(read: {
            (explanation: model.explain.explanation, apps: appData, systemBytes: model.spaceBreakdown?.first { $0.kind == .system }?.bytes)
        }) { shown in
            content(explanation: shown.explanation, apps: shown.apps, systemBytes: shown.systemBytes)
        }
        // The explorer runs on demand: an unexplained drop in free space is looked into once the page shows.
        .onChange(of: isVisible, initial: true) { _, shown in if shown { model.explainIfWanted() } }
        // Also when the request comes while the page is already showing.
        .onChange(of: model.isExplainWanted) { _, wanted in if wanted, isVisible { model.explainIfWanted() } }
    }

    private func content(explanation: DiskExplanation?, apps: [CacheItem], systemBytes: Int64?) -> some View {
        Page(model: model, section: .rest) {
            Text(L("DiskCare never deletes these: they may be your data. Each row says where to clean it properly.",
                   "DiskCare không tự xoá những thứ này vì có thể là dữ liệu của bạn. Mỗi dòng chỉ ra cách dọn đúng chỗ."))
            ExplainerBar(model: model)
            if let explanation, !explanation.notReadWithoutFullDiskAccess.isEmpty {
                FullDiskAccessHint(folders: explanation.notReadWithoutFullDiskAccess, rerun: {
                    Task { await model.explainDiskUsage(priority: .userInitiated) }
                })
            }
            ForEach(model.pageHints(.rest), id: \.checkID) { hint in
                PreventionHint(model: model, text: hint.text, checkID: hint.checkID, fallbackTitle: hint.fallbackTitle)
            }
            if !apps.isEmpty {
                SectionGroupCard(header: L("App data", "Dữ liệu ứng dụng"), note: L("clean it from inside each app", "dọn từ bên trong từng app")) {
                    ForEach(apps, id: \.id) { item in
                        ListItemRow(name: item.name, detail: item.reason ?? item.path.abbreviatingHome, bytes: item.bytes,
                                    actionTitle: L("Show in Finder", "Hiện trong Finder"), action: { revealInFinder(item.path) })
                    }
                }
            }
            SectionGroupCard(header: L("Other large folders", "Thư mục lớn khác"), note: L("look and delete yourself", "tự xem và xoá")) {
                ForEach(explanation?.unexplained ?? [], id: \.path) { folder in
                    ListItemRow(name: folder.path.abbreviatingHome + (folder.isRemainder ? L(" (other files)", " (các file khác)") : ""),
                                detail: folder.containsProjects ? L("contains git repositories", "có kho git bên trong") : L("not a project or a known cache", "không phải dự án hay cache đã biết"),
                                bytes: folder.bytes, actionTitle: L("Show in Finder", "Hiện trong Finder"), action: { revealInFinder(folder.path) })
                }
                ForEach((explanation?.outsideHome ?? []).filter { $0.bytes > 0 }, id: \.name) { source in
                    ListItemRow(name: source.name, detail: L("apps and tools outside your home folder", "ứng dụng và công cụ ngoài thư mục nhà"),
                                bytes: source.bytes, actionTitle: L("Show in Finder", "Hiện trong Finder"), action: { revealInFinder(source.name) })
                }
                ListItemRow(name: L("System & not measured", "Hệ thống & chưa đo"),
                            detail: L("macOS, snapshots, what is not measured yet · managed by macOS", "macOS, snapshot, phần chưa đo · macOS tự quản lý"),
                            bytes: systemBytes, actionTitle: L("Analyze", "Phân tích"),
                            isDisabled: { model.explain.isRunning }, action: { model.explainTheRest() })
            }
        }
    }

    /// Apps in Application Support, largest first.
    private var appData: [CacheItem] {
        (model.caches.report?.entry(id: AppModel.appDataEntryID)?.items ?? []).sorted { $0.bytes > $1.bytes }.prefix(12).map { $0 }
    }
}

/// Group card using SectionHeader instead of a Chip, for non-cleanable sections.
private struct SectionGroupCard<Rows: View>: View {
    let header: String
    let note: String
    @ViewBuilder var rows: () -> Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                SectionHeader(header)
                Text(note).font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
                Spacer()
            }
            .padding(.top, 12).padding(.bottom, 8)
            rows()
        }
        .padding(.horizontal, 16).padding(.bottom, 6)
        .contentSurface(cornerRadius: 14)
    }
}

/// Runs the explainer ("where is the rest?") and says when it last read the disk.
private struct ExplainerBar: View {
    let model: AppModel

    var body: some View {
        let explain = model.explain
        HStack(spacing: 10) {
            if explain.isRunning {
                PageSpinner()
                Text(L("Reading your home folder outside projects and caches…", "Đang đọc thư mục nhà, ngoài dự án và cache…"))
                    .font(Theme.font(13)).foregroundStyle(Theme.mutedForeground)
                Spacer()
                Button(L("Stop", "Dừng")) { explain.cancel() }.secondaryActionStyle()
            } else {
                Text(explain.explanation.map { L("Analyzed \(relative($0.exploredAt)).", "Đã phân tích \(relative($0.exploredAt)).") }
                     ?? L("Find the large folders outside your projects and known caches. Nothing is deleted.",
                          "Tìm các thư mục lớn ngoài dự án và cache đã biết. Không xoá gì cả."))
                    .font(Theme.font(13)).foregroundStyle(Theme.mutedForeground)
                Spacer()
                Button(explain.explanation == nil ? L("Analyze disk usage", "Phân tích dung lượng") : L("Analyze again", "Phân tích lại")) {
                    Task { await model.explainDiskUsage(priority: .userInitiated) }
                }
                .secondaryActionStyle()
            }
        }
    }
}
