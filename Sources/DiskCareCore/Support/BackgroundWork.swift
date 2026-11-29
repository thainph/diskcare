import Foundation
import IOKit.ps

/// A repeating wall-clock timer with leeway, so macOS can fire it together with other wakeups instead of
/// waking the CPU just for it. Wall-clock time keeps running during sleep: a check that came due while the
/// Mac slept fires once right after wake.
public final class CoalescingTimer: @unchecked Sendable {
    private let source: DispatchSourceTimer

    /// - Parameters:
    ///   - leeway: how late the system may fire it; defaults to a fifth of the interval.
    ///   - fireNow: also fire right away (the first check at launch).
    public init(
        interval: TimeInterval, leeway: TimeInterval? = nil, fireNow: Bool = false, queue: DispatchQueue = .main,
        handler: @escaping @Sendable () -> Void
    ) {
        source = DispatchSource.makeTimerSource(queue: queue)
        source.setEventHandler(handler: handler)
        source.schedule(
            wallDeadline: .now() + (fireNow ? 0 : interval), repeating: interval,
            leeway: .milliseconds(Int((leeway ?? interval / 5) * 1000))
        )
        source.activate()
    }

    deinit {
        source.cancel()
    }

    public func cancel() {
        source.cancel()
    }
}

/// What the power source allows right now.
public struct PowerConditions: Sendable, Equatable {
    public var lowPowerMode: Bool
    public var onBattery: Bool

    public init(lowPowerMode: Bool = false, onBattery: Bool = false) {
        self.lowPowerMode = lowPowerMode
        self.onBattery = onBattery
    }

    public static func current() -> PowerConditions {
        var onBattery = false
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() {
            onBattery = (type as String) == kIOPMBatteryPowerKey
        }
        return PowerConditions(lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled, onBattery: onBattery)
    }
}

/// When automatic work waits for better power conditions. Free-space checks and low-space alerts never wait.
public enum BackgroundWorkPolicy {
    /// Whether an automatic full scan (schedule, launch or wake catch-up) should wait: on battery until the
    /// last scan turns aging (2 days), in Low Power Mode until it turns stale (7 days). A first scan never waits.
    public static func shouldDeferScan(_ power: PowerConditions, lastScan: Date?, now: Date = Date()) -> Bool {
        guard let lastScan, power.lowPowerMode || power.onBattery else { return false }
        let days = now.timeIntervalSince(lastScan) / 86_400
        return days <= (power.lowPowerMode ? ScanFreshness.staleDays : ScanFreshness.agingDays)
    }
}
