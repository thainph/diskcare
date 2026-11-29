import DiskCareCore
import Observation
import ServiceManagement
import SwiftUI

/// "Launch at login" through `SMAppService.mainApp`, shared by Settings, the welcome screen and the
/// sidebar's monitoring status. The status can change in System Settings, so call `refresh()`.
@MainActor
@Observable
final class LaunchAtLogin {
    static let shared = LaunchAtLogin()

    private(set) var status = SMAppService.mainApp.status

    var isEnabled: Bool { status == .enabled }

    /// Off in a way the user can fix. `.notFound` (not running from an app bundle, e.g. `swift run`)
    /// is not reported: registering cannot work there.
    var needsAttention: Bool { status == .notRegistered || status == .requiresApproval }

    var requiresApproval: Bool { status == .requiresApproval }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func set(_ enabled: Bool) throws {
        defer { refresh() }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Why the last change failed, shown under the toggle.
    private(set) var lastError: String?

    /// For a `Toggle`: `Bindable(LaunchAtLogin.shared).isOn`.
    var isOn: Bool {
        get { isEnabled }
        set {
            do {
                try set(newValue)
                lastError = nil
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// The one-click fix: approve in System Settings, or turn it on.
    func fix() {
        if requiresApproval { return openSystemSettings() }
        isOn = true
    }
}

extension ScanStaleness {
    /// Yellow after 2 days, red after 7.
    var color: Color {
        switch self {
        case .fresh, .never: .secondary
        case .aging: .yellow
        case .stale: .red
        }
    }
}

/// "Last full scan: N days ago", colored by age and kept current while shown.
struct LastScanLabel: View {
    let model: AppModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            Text(model.lastScanText)
                .font(.caption)
                .foregroundStyle(model.scanStaleness.color)
        }
    }
}
