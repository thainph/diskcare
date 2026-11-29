import Foundation
import IOKit.ps

/// Whether optional heavy housekeeping (rewriting the history file) may run now.
public enum PowerState {
    /// On AC power and not in Low Power Mode.
    public static var allowsMaintenance: Bool {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return (source as String) == "AC Power"  // kIOPMACPowerValue (a macro Swift does not import)
    }
}
