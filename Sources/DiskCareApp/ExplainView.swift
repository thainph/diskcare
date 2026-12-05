import AppKit
import DiskCareCore
import Observation
import SwiftUI

/// Runs the disk explorer: what fills the disk outside projects and known caches. Report only.
@MainActor
@Observable
final class ExplainModel {
    private(set) var explanation: DiskExplanation?
    private(set) var isRunning = false
    @ObservationIgnored private var progress: ScanProgress?

    func run(_ options: DiskExplorer.Options) async -> DiskExplanation? {
        guard !isRunning else { return nil }
        isRunning = true
        let progress = ScanProgress()
        self.progress = progress
        var options = options
        options.progress = progress
        let result: DiskExplanation = await DiskExplorer.explore(options)
        explanation = result
        isRunning = false
        self.progress = nil
        return result
    }

    func cancel() {
        progress?.cancel()
    }
}

