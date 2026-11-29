import Foundation

/// Watches and stops a running cleanup: each cleaner reports the item it starts (`Cleaner`: the candidate
/// path, `CacheCleaner`: the target id, `DockerCleaner`: the item id) and checks `isCancelled` before
/// starting the next one. Cancelling never interrupts an item halfway: items already started finish, the
/// rest are skipped and get no outcome.
public final class CleanupControl: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let onStart: (@Sendable (String) -> Void)?

    public init(onStart: (@Sendable (String) -> Void)? = nil) {
        self.onStart = onStart
    }

    public var isCancelled: Bool { lock.withLock { cancelled } }

    public func cancel() {
        lock.withLock { cancelled = true }
    }

    /// Called by a cleaner right before an item: false when cancelled (skip it), otherwise reports the start.
    func begin(_ id: String) -> Bool {
        guard !isCancelled else { return false }
        onStart?(id)
        return true
    }
}
