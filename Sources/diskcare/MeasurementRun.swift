import ArgumentParser
import DiskCareCore

/// Commands that delete or rewrite anything call this first: a run with `DISKCARE_SUPPORT_DIR` set is read-only.
func refuseInMeasurementRun() throws {
    if let refusal = SupportDirectory.destructiveActionsRefusal() { throw ValidationError(refusal) }
}
