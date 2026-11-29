import DiskCareCore
import Foundation
import UserNotifications

/// "Daily summary at 9:00": decided on the 15-minute free-space tick rather than with a repeating
/// calendar trigger. A calendar trigger's content is fixed when it is scheduled, so it would announce
/// stale numbers (or fire with nothing to report); the tick builds the text from the feed at send
/// time, posts only when there is something worth saying, and still runs after a Mac slept through 9:00.
extension AppModel {
    private static let dailySummaryDayKey = "dailySummaryDay"
    static let dailySummaryHour = 9

    /// The first tick at or after 9:00 decides, once per day: post when shown abnormal items wait to be
    /// looked at or free space fell by more than the sensitivity's list minimum.
    func postDailySummaryIfDue(now: Date = Date()) {
        guard settings.dailyGrowthSummary, let feed = growth.feed else { return }
        let calendar = Calendar.current
        guard calendar.component(.hour, from: now) >= Self.dailySummaryHour else { return }
        let defaults = UserDefaults.standard
        if let last = defaults.object(forKey: Self.dailySummaryDayKey) as? Date, last >= calendar.startOfDay(for: now) { return }
        defaults.set(now, forKey: Self.dailySummaryDayKey)

        let sensitivity = settings.growthSensitivity
        guard let visible = growth.visible(at: sensitivity) else { return }
        let abnormal = visible.shown.filter { $0.isAbnormal(at: sensitivity) }.count
        guard abnormal > 0 || feed.freeSpaceDrop > sensitivity.listMinimumBytes else { return }

        let content = UNMutableNotificationContent()
        content.title = feed.freeSpaceDrop > 0
            ? L("Free space fell \(ByteFormat.string(feed.freeSpaceDrop)) in \(feed.days) days",
                "Dung lượng trống giảm \(ByteFormat.string(feed.freeSpaceDrop)) trong \(feed.days) ngày")
            : L("\(abnormal) abnormal changes on your disk", "\(abnormal) biến động bất thường trên ổ")
        // Shown rows are abnormal first, then by size.
        var lines = [visible.shown.prefix(3).map { "\($0.displayTitle) \(signedBytes($0.delta))" }.joined(separator: ", ")]
        if abnormal > 0 {
            lines.append(L("\(abnormal) grew abnormally.", "\(abnormal) mục tăng bất thường."))
        }
        content.body = lines.filter { !$0.isEmpty }.joined(separator: ". ")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "daily-summary", content: content, trigger: nil))
    }
}
