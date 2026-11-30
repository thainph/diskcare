import Foundation
import Testing
@testable import DiskCareCore

private let day: TimeInterval = 86_400

@Suite struct BackgroundWorkPolicyTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    @Test func scansRunOnPower() {
        #expect(!BackgroundWorkPolicy.shouldDeferScan(PowerConditions(), lastScan: now - 3600, now: now))
    }

    @Test func batteryWaitsUntilResultsAreAging() {
        let battery = PowerConditions(onBattery: true)
        #expect(BackgroundWorkPolicy.shouldDeferScan(battery, lastScan: now - day, now: now))
        #expect(!BackgroundWorkPolicy.shouldDeferScan(battery, lastScan: now - 3 * day, now: now))
    }

    @Test func lowPowerModeWaitsUntilResultsAreStale() {
        let lowPower = PowerConditions(lowPowerMode: true)
        #expect(BackgroundWorkPolicy.shouldDeferScan(lowPower, lastScan: now - 3 * day, now: now))
        #expect(!BackgroundWorkPolicy.shouldDeferScan(lowPower, lastScan: now - 8 * day, now: now))
    }

    @Test func aFirstScanNeverWaits() {
        #expect(!BackgroundWorkPolicy.shouldDeferScan(PowerConditions(lowPowerMode: true, onBattery: true), lastScan: nil, now: now))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

@Suite struct CoalescingTimerTests {
    @Test func repeatsUntilCancelled() async throws {
        let fired = Counter()
        let timer = CoalescingTimer(interval: 0.05, leeway: 0.01, fireNow: true, queue: DispatchQueue(label: "test")) { fired.increment() }
        for _ in 0..<100 where fired.value < 3 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(fired.value >= 3)
        timer.cancel()
        let atCancel = fired.value
        try await Task.sleep(for: .milliseconds(200))
        #expect(fired.value <= atCancel + 1)
    }

    @Test func waitsAnIntervalUnlessToldToFireNow() async throws {
        let fired = Counter()
        let timer = CoalescingTimer(interval: 3600, queue: DispatchQueue(label: "test")) { fired.increment() }
        defer { timer.cancel() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(fired.value == 0)
    }
}
