import Foundation
import Testing
@testable import DiskCareCore

/// `DISKCARE_SUPPORT_DIR` relocates DiskCare's files for measurement runs, which must never delete or
/// rewrite anything (the deletion log would not be in its real place). The environment is passed in,
/// never set on the process, so parallel tests are unaffected.
@Suite struct SupportDirectoryTests {
    let measuring = [SupportDirectory.environmentKey: "/tmp/diskcare-measure"]

    @Test func inertWhenUnset() {
        #expect(SupportDirectory.override(environment: [:]) == nil)
        #expect(SupportDirectory.override(environment: [SupportDirectory.environmentKey: ""]) == nil)
        #expect(SupportDirectory.destructiveActionsRefusal(environment: [:]) == nil)
        #expect(SupportDirectory.override(environment: measuring) == "/tmp/diskcare-measure")
        #expect(SupportDirectory.destructiveActionsRefusal(environment: measuring) != nil)
    }

    @Test func deletionGuardRefusesEverythingInMeasurementRun() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-support-\(UUID().uuidString)").path
        let target = root + "/project/node_modules"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }

        #expect(DeletionGuard(roots: [root], environment: [:]).checkRemoval(target) == nil)
        let guarded = DeletionGuard(roots: [root], environment: measuring)
        #expect(guarded.checkRemoval(target)?.contains(SupportDirectory.environmentKey) == true)
        #expect(guarded.checkEmptying(target)?.contains(SupportDirectory.environmentKey) == true)
        #expect(FileManager.default.fileExists(atPath: target))
    }

    @Test func configFixRefusedInMeasurementRun() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-support-\(UUID().uuidString).rc").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let change = ConfigChange(path: path, originalContents: nil, newContents: "x = 1\n")

        #expect(throws: DoctorError.self) { try change.apply(environment: measuring) }
        #expect(!FileManager.default.fileExists(atPath: path))
        _ = try change.apply(environment: [:])
        #expect(FileManager.default.fileExists(atPath: path))
    }
}
