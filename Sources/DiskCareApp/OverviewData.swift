import AppKit
import DiskCareCore
import SwiftUI

/// One part of the space breakdown; the sidebar and the bar group them by page (`MainSection.segments`).
struct SpaceSegment: Identifiable {
    enum Kind: String {
        case applications, projects, appData, caches, docker, otherInHome, system, free
    }

    let kind: Kind
    let bytes: Int64

    var id: String { kind.rawValue }
}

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
        case .ok: Theme.success
        case .attention: Theme.abnormal
        case .critical: Theme.destructive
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
        case .dockerVolume:
            // Anonymous volumes are named by a 64-hex id: show its first 12 characters, as `docker` does.
            guard name.count == 64, name.allSatisfy(\.isHexDigit) else { return L("Volume \(name)", "Volume \(name)") }
            let short = name.prefix(12)
            return L("Anonymous volume \(short)", "Volume ẩn danh \(short)")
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
            if isRemainder {
                switch category {
                case .projects: return L("Other project files", "File khác trong dự án")
                case .caches: return L("Other cached data", "Dữ liệu cache khác")
                case .docker: return L("Other Docker data", "Dữ liệu Docker khác")
                case .appData: return L("Other app data", "Dữ liệu ứng dụng khác")
                case .otherInHome: return L("Other home folder items", "Nội dung khác trong thư mục nhà")
                case .system: return L("Other system data", "Dữ liệu hệ thống khác")
                }
            }
            return title
        }
    }

    /// Path when there is one, otherwise a short description in the interface language.
    var displayDetail: String {
        switch kind {
        case .dockerImage: return L("Docker image", "Image Docker")
        case .dockerVolume: return L("Docker volume", "Volume Docker")
        case .dockerBuildCache, .dockerContainers, .dockerImages: return "Docker"
        case .otherDocker: return L("Shared image layers and volumes without a size", "Layer image dùng chung và volume chưa rõ dung lượng")
        case .otherProjectFiles: return L("Source and data in repositories", "Mã nguồn và dữ liệu trong kho git")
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
        // From the projects snapshot: computed once per report off the main thread.
        let projectBytes = projects.projectBytes
        var measured: [SpaceSegment] = [
            SpaceSegment(kind: .applications, bytes: explanation?.outsideHome.reduce(0) { $0 + $1.bytes } ?? 0),
            SpaceSegment(kind: .projects, bytes: projectBytes),
            SpaceSegment(kind: .appData, bytes: appData),
            SpaceSegment(kind: .caches, bytes: max(0, (cacheReport?.totalBytes ?? 0) - appData)),
            SpaceSegment(kind: .docker, bytes: dockerReport.map { $0.available ? $0.totalBytes : 0 } ?? 0),
            // The project scan reads all of home; what is not in a project is ordinary home content,
            // as is what the explorer reads outside the scan (~/Library, media folders).
            SpaceSegment(kind: .otherInHome, bytes: (projects.scannedBytes - projectBytes) + (explanation?.exploredBytes ?? 0)),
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

    /// "npm, uv, Cargo and 3 more".
    static func shortList(_ names: [String], limit: Int) -> String {
        let shown = names.prefix(limit).joined(separator: ", ")
        guard names.count > limit else { return shown }
        return L("\(shown) and \(names.count - limit) more", "\(shown) và \(names.count - limit) mục khác")
    }
}
