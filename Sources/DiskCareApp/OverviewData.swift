import AppKit
import DiskCareCore
import SwiftUI

/// One part of the "Where your space is" bar.
struct SpaceSegment: Identifiable {
    enum Kind: String {
        case applications, projects, appData, caches, docker, otherInHome, system, free
    }

    let kind: Kind
    let bytes: Int64

    var id: String { kind.rawValue }

    var title: String {
        switch kind {
        case .applications: L("Applications", "Ứng dụng")
        case .projects: L("Projects", "Dự án")
        case .appData: L("App data", "Dữ liệu ứng dụng")
        case .caches: L("Developer caches", "Cache lập trình")
        case .docker: "Docker"
        case .otherInHome: L("Other in home", "Khác trong thư mục nhà")
        case .system: L("System & not measured", "Hệ thống & chưa đo")
        case .free: L("Free", "Trống")
        }
    }

    var help: String {
        switch kind {
        case .applications: L("/Applications and Homebrew", "/Applications và Homebrew")
        case .projects: L("Git repositories, worktrees and build folders anywhere in your home folder",
                          "Kho git, worktree và thư mục build ở bất kỳ đâu trong thư mục nhà")
        case .appData: L("~/Library/Application Support: chats, models, app projects. Report only.",
                         "~/Library/Application Support: tin nhắn, mô hình, dự án của ứng dụng. Chỉ xem.")
        case .caches: L("Package manager, browser and Xcode caches", "Cache của trình quản lý gói, trình duyệt và Xcode")
        case .docker: L("Images, containers, volumes and build cache", "Image, container, volume và build cache")
        case .otherInHome: L("Everything else in your home folder: downloads, documents, tools, ~/Library outside caches",
                             "Phần còn lại của thư mục nhà: tải về, tài liệu, công cụ, ~/Library ngoài cache")
        case .system: L("macOS, other volumes, snapshots and anything not measured yet",
                        "macOS, các volume khác, snapshot và phần chưa đo")
        case .free: L("Free space right now", "Dung lượng đang trống")
        }
    }

    var color: Color {
        switch kind {
        case .applications: .indigo
        case .projects: SpaceSource.projects.color
        case .appData: .pink
        case .caches: SpaceSource.caches.color
        case .docker: SpaceSource.docker.color
        case .otherInHome: .gray
        case .system: Color.secondary.opacity(0.4)
        case .free: Color.secondary.opacity(0.14)
        }
    }

    /// Unmeasured space is striped so it reads differently from measured parts without relying on color.
    var isHatched: Bool { kind == .system }

    /// Feed category whose growth this part's legend shows; nil for applications and free space.
    var growthCategory: GrowthCategory? {
        switch kind {
        case .applications, .free: nil
        case .projects: .projects
        case .appData: .appData
        case .caches: .caches
        case .docker: .docker
        case .otherInHome: .otherInHome
        case .system: .system
        }
    }
}


/// Overall state for the status pill: free space, the forecast and unacknowledged abnormal growth.
enum DiskStatus {
    case ok, attention, critical

    init(level: SpaceLevel) {
        switch level {
        case .ok: self = .ok
        case .low: self = .attention
        case .critical: self = .critical
        }
    }

    var title: String {
        switch self {
        case .ok: "OK"
        case .attention: L("Needs attention", "Cần chú ý")
        case .critical: L("Critical", "Nguy cấp")
        }
    }

    var color: Color {
        switch self {
        case .ok: .green
        case .attention: .orange
        case .critical: .red
        }
    }
}

extension GrowthCategory {
    var title: String {
        switch self {
        case .projects: L("Projects", "Dự án")
        case .caches: L("Cache", "Cache")
        case .docker: "Docker"
        case .appData: L("App data", "Dữ liệu ứng dụng")
        case .otherInHome: L("Other in home", "Khác trong home")
        case .system: L("System", "Hệ thống")
        }
    }

    /// Same colors as the space breakdown.
    var color: Color {
        switch self {
        case .projects: SpaceSource.projects.color
        case .caches: SpaceSource.caches.color
        case .docker: SpaceSource.docker.color
        case .appData: .pink
        case .otherInHome: .gray
        case .system: Color.secondary
        }
    }
}

extension GrowthFeedItem {
    /// The rest of a source's change that no single object accounts for ("other:docker").
    var isRemainder: Bool { id.hasPrefix("other:") }

    /// Title in the interface language, worded from `kind` + `name` (the core's `title` is the English
    /// fallback). Used by every growth row, the menu, the verdict and the daily summary.
    var displayTitle: String {
        let name = name ?? title
        switch kind {
        case .artifact, .cache, .dockerImage, .app, .homeFolder: return name
        case .otherProjectFiles: return L("Other files in projects (not build folders)", "File khác trong dự án (không phải thư mục build)")
        case .otherScannedFiles: return L("Other files in your home folder", "File khác trong thư mục nhà")
        case .dockerVolume: return L("Volume \(name)", "Volume \(name)")
        case .dockerBuildCache: return L("Docker build cache", "Docker build cache")
        case .dockerContainers: return L("Docker containers", "Container Docker")
        case .dockerImages: return L("Docker images", "Image Docker")
        case .otherDocker: return L("Other Docker data", "Dữ liệu Docker khác")
        case .otherAppData: return L("Other app data", "Dữ liệu ứng dụng khác")
        case .homeFolderRest: return L("Other files in \(name)", "File khác trong \(name)")
        case .otherHome: return L("Elsewhere in your home folder", "Nơi khác trong thư mục nhà")
        case .repository:
            guard let growth = repository else { return name }
            return growth.worktreesAdded > 0
                ? L("\(name) · +\(growth.worktreesAdded) worktrees", "\(name) · +\(growth.worktreesAdded) worktree")
                : L("\(name) · \(growth.worktreesNow) worktrees", "\(name) · \(growth.worktreesNow) worktree")
        case .worktree: return L("New worktree \(name)", "Worktree mới \(name)")
        case nil:
            return isRemainder ? L("Other \(category.title.lowercased()) data", "Dữ liệu \(category.title.lowercased()) khác") : title
        }
    }

    /// Path when there is one, otherwise a short description in the interface language.
    var displayDetail: String {
        switch kind {
        case .dockerImage: return L("Docker image", "Image Docker")
        case .dockerVolume: return L("Docker volume", "Volume Docker")
        case .dockerBuildCache, .dockerContainers, .dockerImages: return "Docker"
        case .otherDocker: return L("Shared image layers and volumes without a size", "Layer image dùng chung và volume chưa rõ dung lượng")
        case .otherProjectFiles: return L("Source and data in repositories", "Mã nguồn và dữ liệu trong repository")
        case .otherAppData: return L("Smaller apps in Application Support", "Các ứng dụng nhỏ hơn trong Application Support")
        case .otherHome: return L("Not in the largest folders", "Không nằm trong các thư mục lớn nhất")
        case .cache where path == nil: return L("Cache", "Cache")
        case .repository:
            let count = repository?.children.count ?? 0
            return L("\(path?.abbreviatingHome ?? name ?? "") · \(count) growing items", "\(path?.abbreviatingHome ?? name ?? "") · \(count) mục tăng")
        default: return detail
        }
    }

    /// "New", "4× faster than usual", "Grew 6 GB in 1h"; nil for ordinary growth.
    var reasonText: String? {
        switch reason {
        case .new: return L("New", "Mới xuất hiện")
        case .fasterThanUsual(let multiplier):
            let times = multiplier.formatted(.number.precision(.fractionLength(0...1)))
            return L("\(times)× faster than usual", "Nhanh gấp \(times) lần thường lệ")
        case .spike(let bytes, let seconds):
            let minutes = max(1, Int((seconds / 60).rounded()))
            let period = minutes >= 60 ? L("\(minutes / 60)h", "\(minutes / 60) giờ") : L("\(minutes) min", "\(minutes) phút")
            return L("Grew \(ByteFormat.string(bytes)) in \(period)", "Tăng \(ByteFormat.string(bytes)) trong \(period)")
        case .worktreesAdded(let count):
            return L("\(count) new worktrees duplicate build folders", "\(count) worktree mới nhân bản thư mục build")
        case nil: return nil
        }
    }

    /// "1.1 GB → 3.7 GB", "not there → 9.8 GB".
    var changeText: String {
        let then = isNew || bytesThen == 0 ? L("not there", "chưa có") : ByteFormat.string(bytesThen)
        return "\(then) → \(ByteFormat.string(bytesNow))"
    }

    var actionTitle: String {
        switch action {
        case .clean: L("Clean", "Dọn")
        case .reveal: L("Show in Finder", "Mở Finder")
        case .prevent: L("Prevent", "Phòng ngừa")
        case .explain: L("Explain", "Giải thích")
        case .worktrees: L("Worktrees", "Worktree")
        }
    }
}

/// How cleaning a suggestion comes back; the chip on each "Clean up" row.
enum CleanTier: Int, Comparable {
    case safe, rebuild, reinstall, redownload

    var title: String {
        switch self {
        case .safe: L("Safe", "An toàn")
        case .rebuild: L("Rebuild needed", "Cần build lại")
        case .reinstall: L("Reinstall needed", "Cần cài lại")
        case .redownload: L("Re-download needed", "Cần tải lại")
        }
    }

    var color: Color { self == .safe ? .green : .blue }

    static func < (lhs: CleanTier, rhs: CleanTier) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One row of the Overview "Clean up" list: what it selects in the review sheet.
struct CleanupSuggestion: Identifiable {
    let id: String
    let title: String
    let detail: String
    let tier: CleanTier
    let bytes: Int64
    var cacheIDs: [String] = []
    var projectPaths: [String] = []
    var dockerBuildCache = false
    var dockerImages = false
    /// Feed item ids this row cleans, to flag it when one of them just grew abnormally.
    var growthIDs: Set<String> = []
    /// Offers a "Review…" button that opens the review sheet with just this row.
    var opensReview = false

    var isPreselected: Bool { tier == .safe }

    /// Checkbox key: the user's choice, or the default when untouched.
    var pick: Pick { Pick(id: id, preselected: isPreselected) }

    struct Pick: Hashable {
        let id: String
        let preselected: Bool
    }
}

extension AppModel {
    static let appDataEntryID = "app-data"

    /// Used space split by source, ending with free space; sums to the disk size. Anything not measured
    /// yet (no explanation, Docker off) is folded into "System & not measured".
    var spaceBreakdown: [SpaceSegment]? {
        guard let space else { return nil }
        let used = max(0, space.totalBytes - space.availableBytes)
        let cacheReport = caches.report
        let appData = cacheReport?.entry(id: Self.appDataEntryID)?.bytes ?? 0
        let explanation = explain.explanation
        var measured: [SpaceSegment] = [
            SpaceSegment(kind: .applications, bytes: explanation?.outsideHome.reduce(0) { $0 + $1.bytes } ?? 0),
            SpaceSegment(kind: .projects, bytes: report?.projectBytes ?? 0),
            SpaceSegment(kind: .appData, bytes: appData),
            SpaceSegment(kind: .caches, bytes: max(0, (cacheReport?.totalBytes ?? 0) - appData)),
            SpaceSegment(kind: .docker, bytes: dockerReport.map { $0.available ? $0.totalBytes : 0 } ?? 0),
            // The project scan reads all of home; what is not in a project is ordinary home content,
            // as is what the explorer reads outside the scan (~/Library, media folders).
            SpaceSegment(kind: .otherInHome, bytes: (report.map { $0.stats.bytes - $0.projectBytes } ?? 0) + (explanation?.exploredBytes ?? 0)),
        ].filter { $0.bytes > 0 }
        // Never let measurements overlapping each other overflow the used space.
        var remaining = used
        measured = measured.map { segment in
            let bytes = min(segment.bytes, remaining)
            remaining -= bytes
            return SpaceSegment(kind: segment.kind, bytes: bytes)
        }
        return measured + [
            SpaceSegment(kind: .system, bytes: remaining),
            SpaceSegment(kind: .free, bytes: space.availableBytes),
        ]
    }

    /// "Warns below 74 GB (15%) · critical below 40 GB".
    var thresholdText: String? {
        guard let space else { return nil }
        let thresholds = settings.spaceThresholds
        let low = ByteFormat.string(thresholds.lowBytes(total: space.totalBytes))
        let critical = ByteFormat.string(thresholds.criticalBytes(total: space.totalBytes))
        let percent = Int(thresholds.lowPercent.rounded())
        return L("Warns below \(low) (\(percent)%) · critical below \(critical)",
                 "Cảnh báo khi dưới \(low) (\(percent)%) · nguy cấp khi dưới \(critical)")
    }

    /// Forecast when the disk fills soon, otherwise the weekly trend; nil without enough samples.
    var trendText: String? {
        if let forecastText { return forecastText }
        guard let perDay = forecast?.bytesPerDay else { return nil }
        let rate = ByteFormat.string(Int64(abs(perDay)))
        if abs(perDay) < 200_000_000 { return L("Free space is steady", "Dung lượng trống ổn định") }
        return perDay < 0
            ? L("Free space falls by about \(rate) a day", "Dung lượng trống giảm khoảng \(rate) mỗi ngày")
            : L("Free space grows by about \(rate) a day", "Dung lượng trống tăng khoảng \(rate) mỗi ngày")
    }

    var safeCleanTitle: String {
        L("Clean \(ByteFormat.string(safeCleanBytes)) safely", "Dọn an toàn \(ByteFormat.string(safeCleanBytes))")
    }

    var diskStatus: DiskStatus {
        let level = DiskStatus(level: spaceLevel)
        guard level == .ok else { return level }
        let fillsSoon = (forecast?.daysUntilFull ?? .infinity) < 14
        return fillsSoon || growth.abnormalCount(at: settings.growthSensitivity) > 0 ? .attention : .ok
    }

    /// Free-space trend from one source for the pill, the verdict and the menu: the forecast when there is
    /// one, otherwise the drop measured over the feed's window when free space was known at its start.
    enum SpaceTrend {
        case forecast(bytesPerDay: Double, daysUntilFull: Double?)
        case measured(drop: Int64, days: Int)
        case unknown
    }

    var spaceTrend: SpaceTrend {
        if let forecast { return .forecast(bytesPerDay: forecast.bytesPerDay, daysUntilFull: forecast.daysUntilFull) }
        if let feed = growth.feed, feed.freeSpaceCoversBaseline { return .measured(drop: feed.freeSpaceDrop, days: feed.days) }
        return .unknown
    }

    /// Free space is actually falling: a forecast slope, or a measured drop of at least 1 GB over a covered window.
    var isFillingUp: Bool {
        switch spaceTrend {
        case .forecast(let perDay, _): perDay < -200_000_000
        case .measured(let drop, _): drop >= 1_000_000_000
        case .unknown: false
        }
    }

    /// "▼ 3.3 GB/day · full in ~13 days", or "▼ 6 GB in 7 days (not enough data to forecast)"; nil without data.
    var shortTrendText: String? {
        switch spaceTrend {
        case .forecast(let perDay, let daysUntilFull):
            if abs(perDay) < 200_000_000 { return L("Steady", "Ổn định") }
            let rate = ByteFormat.string(Int64(abs(perDay)))
            guard perDay < 0 else { return L("▲ \(rate)/day", "▲ \(rate)/ngày") }
            var text = L("▼ \(rate)/day", "▼ \(rate)/ngày")
            if let days = daysUntilFull, days < 60 {
                text += L(" · full in ~\(max(1, Int(days.rounded()))) days", " · đầy sau ~\(max(1, Int(days.rounded()))) ngày")
            }
            return text
        case .measured(let drop, let days):
            if abs(drop) < 200_000_000 { return L("Steady", "Ổn định") }
            let amount = ByteFormat.string(abs(drop))
            return drop > 0
                ? L("▼ \(amount) in \(days) days (not enough data to forecast)", "▼ \(amount) trong \(days) ngày (chưa đủ dữ liệu để dự báo)")
                : L("▲ \(amount) in \(days) days", "▲ \(amount) trong \(days) ngày")
        case .unknown:
            return nil
        }
    }

    /// The largest growers among the shown rows, for the verdict sentence.
    private var topGrowers: [GrowthFeedItem] {
        // Named items only: a remainder row ("Other Docker data") does not say what to look at.
        Array((growth.visible(at: settings.growthSensitivity)?.shown ?? []).filter { !$0.isRemainder }.sorted { $0.delta > $1.delta }.prefix(2))
    }

    /// One sentence: is the disk OK, and if it is filling up, what is filling it.
    var verdict: String {
        let filling = isFillingUp
        let opening: String
        switch spaceLevel {
        case .critical: opening = L("The disk is almost out of space.", "Ổ gần hết chỗ.")
        case .low: opening = L("The disk is low on space.", "Ổ sắp đầy.")
        case .ok:
            guard filling else {
                let calm = calmVerdict
                guard let clause = abnormalClause else { return calm }
                return String(calm.dropLast()) + clause
            }
            opening = L("The disk is filling up.", "Ổ đang đầy dần.")
        }
        let growers = topGrowers.map { "\($0.displayTitle) (\(signedBytes($0.delta)))" }
        guard !growers.isEmpty else { return opening }
        let list = growers.joined(separator: L(" and ", " và "))
        let days = growth.feed?.days ?? growth.days
        return opening + L(" Mostly \(list) over the last \(days) days.", " Phần lớn do \(list) trong \(days) ngày qua.")
    }

    /// ", but 1 item grew abnormally: src-tauri/target (+13.5 GB)." when the pill needs attention only
    /// because of abnormal growth; nil when nothing is abnormal.
    private var abnormalClause: String? {
        let sensitivity = settings.growthSensitivity
        let abnormal = (growth.visible(at: sensitivity)?.shown ?? []).filter { $0.isAbnormal(at: sensitivity) }.sorted { $0.delta > $1.delta }
        guard !abnormal.isEmpty else { return nil }
        let names = abnormal.prefix(2).map { "\($0.displayTitle) (\(signedBytes($0.delta)))" }.joined(separator: L(" and ", " và "))
        if abnormal.count == 1 {
            return L(", but 1 item grew abnormally: \(names).", ", nhưng có 1 mục tăng bất thường: \(names).")
        }
        return L(", but \(abnormal.count) items grew abnormally, mostly \(names).",
                 ", nhưng có \(abnormal.count) mục tăng bất thường, lớn nhất là \(names).")
    }

    /// The disk is fine and not filling up: the trend in one sentence ending with a period.
    private var calmVerdict: String {
        if growth.feed == nil {
            return L("The disk is fine. Changes appear after the next scans.", "Ổ đang ổn. Biến động sẽ hiện sau vài lần quét.")
        }
        if case .unknown = spaceTrend {
            return L("The disk is fine. Not enough free-space data yet to tell the trend.", "Ổ đang ổn. Chưa đủ dữ liệu dung lượng trống để biết xu hướng.")
        }
        if case .measured(let drop, let days) = spaceTrend, drop <= -1_000_000_000 {
            return L("The disk is fine; free space grew \(ByteFormat.string(-drop)) over \(days) days.",
                     "Ổ đang ổn, dung lượng trống tăng \(ByteFormat.string(-drop)) trong \(days) ngày.")
        }
        if case .forecast(let perDay, _) = spaceTrend, perDay >= 200_000_000 {
            return L("The disk is fine and free space is growing.", "Ổ đang ổn, dung lượng trống đang tăng.")
        }
        return L("The disk is fine and free space is steady.", "Ổ đang ổn, dung lượng trống ổn định.")
    }

    /// Every cleanable item in Details › All items (the sidebar count).
    var detailsItemCount: Int {
        let entries = (caches.report?.entries ?? []).filter { $0.bytes > 0 && $0.tier != .reportOnly }.count
        return entries + plan.count + (dockerBuildCacheBytes > 0 ? 1 : 0) + (dockerImagesBytes > 0 ? 1 : 0)
    }

    // MARK: Clean up list

    /// Ranked "Clean up" rows: safe first, then by size; at most `limit`.
    func cleanupSuggestions(limit: Int = 6) -> [CleanupSuggestion] {
        var rows: [CleanupSuggestion] = []
        if let safe = safeCachesSuggestion { rows.append(safe) }
        if dockerBuildCacheBytes > 0 {
            rows.append(CleanupSuggestion(
                id: "docker-build-cache", title: L("Docker build cache", "Docker build cache"),
                detail: L("Re-created on the next build", "Tạo lại ở lần build sau"), tier: .safe, bytes: dockerBuildCacheBytes,
                dockerBuildCache: true, growthIDs: ["docker:build-cache"]
            ))
        }
        if let report = dockerReport, dockerImagesBytes > 0 {
            rows.append(CleanupSuggestion(
                id: "docker-images", title: dockerImagesTitle,
                detail: L("No container uses the images · pulled or recreated when needed", "Không container nào dùng các image · tải hoặc tạo lại khi cần"),
                tier: .redownload, bytes: dockerImagesBytes, dockerImages: true,
                growthIDs: Set(report.unusedImages.map { "docker:image:\($0.id)" }).union(["docker:images", "docker:containers"])
            ))
        }
        rows += projectSuggestions + regenerableCacheSuggestions
        if let worktrees = staleWorktreeSuggestion { rows.append(worktrees) }
        let ordered = rows.filter { $0.bytes > 0 }.sorted { $0.tier == .safe && $1.tier != .safe || ($0.tier == .safe) == ($1.tier == .safe) && $0.bytes > $1.bytes }
        return Array(ordered.prefix(limit))
    }

    /// Feed ids that are abnormal right now and not ignored.
    var abnormalGrowthIDs: Set<String> {
        let sensitivity = settings.growthSensitivity
        return Set((growth.visible(at: sensitivity)?.shown ?? []).filter { $0.isAbnormal(at: sensitivity) }.map(\.id))
    }

    subscript(overviewPick pick: CleanupSuggestion.Pick) -> Bool {
        get { overviewPicks[pick.id] ?? pick.preselected }
        set { overviewPicks[pick.id] = newValue }
    }

    /// Opens the review sheet with exactly these rows.
    func review(_ rows: [CleanupSuggestion]) {
        review(
            cacheIDs: rows.flatMap(\.cacheIDs), projectPaths: rows.flatMap(\.projectPaths),
            dockerBuildCache: rows.contains(where: \.dockerBuildCache), dockerImages: rows.contains(where: \.dockerImages)
        )
    }

    private var safeCachesSuggestion: CleanupSuggestion? {
        guard let cacheReport = caches.report, cacheReport.safeReclaimableBytes > 0 else { return nil }
        // Largest safe caches first, by entry title ("npm, Chrome, uv…").
        var bytesByEntry: [String: Int64] = [:]
        var entryIDs: Set<String> = []
        for id in cacheReport.allSafeIDs {
            let entry = cacheReport.entry(id: id) ?? cacheReport.item(id: id).flatMap { cacheReport.entry(id: $0.entryID) }
            guard let entry else { continue }
            bytesByEntry[entry.title, default: 0] += cacheReport.entry(id: id)?.bytes ?? cacheReport.item(id: id)?.bytes ?? 0
            entryIDs.insert(entry.id)
        }
        let list = Self.shortList(bytesByEntry.sorted { $0.value > $1.value }.map(\.key), limit: 4)
        return CleanupSuggestion(
            id: "safe-caches", title: L("Developer caches", "Cache lập trình"),
            detail: L("\(list) · re-created when needed", "\(list) · tự tạo lại khi cần"), tier: .safe,
            bytes: cacheReport.safeReclaimableBytes, cacheIDs: cacheReport.allSafeIDs,
            growthIDs: Set(entryIDs.map { "cache:\($0)" })
        )
    }

    /// The project plan, one row per kind of build folder ("14 node_modules", "api-gateway/target").
    private var projectSuggestions: [CleanupSuggestion] {
        let groups = Dictionary(grouping: plan) { candidate in candidate.action == .removeWorktree ? "worktree" : candidate.kind?.rawValue ?? "other" }
        return groups.map { key, items in
            let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
            let kind = items.first?.kind
            let names = Set(items.map { URL(fileURLWithPath: $0.path).lastPathComponent })
            let title: String
            if key == "worktree" {
                title = L("\(items.count) merged worktrees", "\(items.count) worktree đã merge")
            } else if items.count == 1, let only = items.first {
                title = shortPath(only.path, components: 2)
            } else {
                title = "\(items.count) \(names.count == 1 ? names.first ?? "" : kind?.displayName ?? "")"
            }
            let detail = key == "worktree"
                ? L("Removes the worktree, keeps the branch", "Xoá worktree, giữ branch")
                : L("Projects untouched for \(settings.idleDays)+ days · \(kind?.restoreHint ?? "")",
                    "Dự án không đụng tới hơn \(settings.idleDays) ngày · \(kind?.restoreHint ?? "")")
            return CleanupSuggestion(
                id: "projects:\(key)", title: title, detail: detail, tier: kind.map(Self.tier) ?? .rebuild, bytes: bytes,
                projectPaths: items.map(\.path), growthIDs: Set(items.map { "artifact:\($0.path)" })
            )
        }
    }

    private static func tier(_ kind: ArtifactKind) -> CleanTier {
        switch kind {
        case .nodeModules, .composerVendor, .pythonVenv, .cocoaPods: .reinstall
        case .terraform, .terragruntCache: .redownload
        default: .rebuild
        }
    }

    /// Unused parts of regenerable caches (old toolchains, browsers, provider versions), one row per cache.
    private var regenerableCacheSuggestions: [CleanupSuggestion] {
        let safe = Set(caches.report?.allSafeIDs ?? [])
        return (caches.report?.entries ?? []).filter { $0.tier == .rebuild }.compactMap { entry in
            let items = entry.recommendedItems.filter { $0.isCleanable && !safe.contains($0.id) }
            guard !items.isEmpty else { return nil }
            let names = Self.shortList(items.map(\.name), limit: 3)
            return CleanupSuggestion(
                id: "cache:\(entry.id)", title: L("Old \(entry.title)", "\(entry.title) cũ"),
                detail: L("\(items.count) unused: \(names) · downloaded again if needed", "\(items.count) mục không dùng: \(names) · tải lại khi cần"),
                tier: .redownload, bytes: items.reduce(0) { $0 + $1.bytes }, cacheIDs: items.map(\.id),
                growthIDs: ["cache:\(entry.id)"]
            )
        }
    }

    /// "npm, uv, Cargo and 3 more".
    static func shortList(_ names: [String], limit: Int) -> String {
        let shown = names.prefix(limit).joined(separator: ", ")
        guard names.count > limit else { return shown }
        return L("\(shown) and \(names.count - limit) more", "\(shown) và \(names.count - limit) mục khác")
    }

    // MARK: Feed actions

    /// "image:<id>" of an image no container uses: the only images "Unused Docker images" removes.
    private func isUnusedDockerImage(_ name: String) -> Bool {
        guard name.hasPrefix("image:") else { return false }
        let id = String(name.dropFirst("image:".count))
        return dockerReport?.unusedImages.contains { $0.id == id } ?? false
    }

    /// The row's button label; Docker rows DiskCare cannot remove (an image in use, volumes) open the Docker tab.
    func actionTitle(for item: GrowthFeedItem) -> String {
        guard item.action == .clean, item.id.hasPrefix("docker:") else { return item.actionTitle }
        let name = String(item.id.dropFirst("docker:".count))
        let cleanable = name == "build-cache" && dockerBuildCacheBytes > 0 || isUnusedDockerImage(name)
            || name == "containers" && !(dockerReport?.stoppedContainers.isEmpty ?? true)
        return cleanable ? item.actionTitle : L("Open Docker", "Mở Docker")
    }

    /// Runs a "What changed" row's button.
    func perform(_ item: GrowthFeedItem) {
        switch item.action {
        case .clean: clean(item)
        case .reveal: reveal(item)
        case .prevent(let checkID): showPrevention(checkID)
        case .explain: explainTheRest()
        case .worktrees: showWorktrees(of: item.repository?.mainPath ?? (item.kind == .repository ? item.path : nil))
        }
    }

    /// The review sheet for exactly this item when DiskCare can clean it, otherwise All items searched for it.
    private func clean(_ item: GrowthFeedItem) {
        let (source, name) = Self.split(item.id)
        switch source {
        case "artifact" where selectableCandidates.contains { $0.path == name }:
            reviewProjects([name])
        case "cache":
            if let entry = caches.report?.entry(id: name) {
                let ids = entry.isCleanable ? [entry.id] : entry.recommendedItems.filter(\.isCleanable).map(\.id)
                if !ids.isEmpty { return review(cacheIDs: ids, projectPaths: []) }
            }
            showDetails(.all, search: item.displayTitle)
        case "docker" where name == "build-cache" && dockerBuildCacheBytes > 0:
            review(cacheIDs: [], projectPaths: [], dockerBuildCache: true)
        case "docker" where isUnusedDockerImage(name) || (name == "containers" && !(dockerReport?.stoppedContainers.isEmpty ?? true)):
            review(cacheIDs: [], projectPaths: [], dockerImages: true)
        case "docker", "other" where name == "docker":
            // Volumes need a backup decision; shared layers are freed with the images using them.
            cleanupFilter = .docker
            showDetails(.all)
        case "other":
            showDetails(.all, search: "")
        default:
            showDetails(.all, search: item.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? item.displayTitle)
        }
    }

    private func reveal(_ item: GrowthFeedItem) {
        let (source, name) = Self.split(item.id)
        let path = item.path ?? (source == "cache" ? caches.report?.entry(id: name)?.paths.first : nil)
        guard let path else { return showDetails(.rest) }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// "artifact:/a/b" → ("artifact", "/a/b").
    private static func split(_ id: String) -> (String, String) {
        guard let colon = id.firstIndex(of: ":") else { return (id, "") }
        return (String(id[..<colon]), String(id[id.index(after: colon)...]))
    }
}
