import Foundation
import SQLite3
import Testing
@testable import DiskCareCore

private func temporaryDatabase() -> String {
    FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-history-\(UUID().uuidString)/history.sqlite").path
}

private func removeDatabase(_ path: String) {
    try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
}

private func report(at date: Date, artifacts count: Int, pathPadding: Int = 0) -> ScanReport {
    var totals = Totals()
    totals.bytes = 2_000_000
    let padding = String(repeating: "p", count: pathPadding)
    return ScanReport(
        roots: ["/w"], scannedAt: date, stats: ScanStats(), gitDurationSeconds: 0,
        artifacts: (0..<count).map {
            ArtifactEntry(path: "/w/\(padding)\($0)/target", kind: .cargoTarget, totals: totals, workspacePath: nil, projectLastChangeAt: nil)
        },
        workspaces: []
    )
}

private func fileSize(_ path: String) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? 0
}

private func pragma(_ store: HistoryStore, _ name: String) throws -> Int64 {
    try store.locked { try store.database.query("PRAGMA \(name)") { $0.int(0) }.first ?? -1 }
}

@Suite struct HistoryRobustnessTests {
    @Test func garbageFileIsSetAsideAndANewDatabaseStarted() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let garbage = Data(repeating: 0x5A, count: 8_192)
        try garbage.write(to: URL(fileURLWithPath: path))

        let store = try HistoryStore(path: path)
        #expect(FileManager.default.contents(atPath: path + HistoryStore.corruptSuffix) == garbage)
        try store.record(report: report(at: Date(), artifacts: 2), freeBytes: 1)
        #expect(try store.scans().count == 1)
        #expect(try pragma(store, "user_version") == HistoryStore.schemaVersion)
    }

    /// A corrupt database that cannot be moved aside (read-only folder) is left untouched; history for this run
    /// is kept in memory instead.
    @Test func corruptDatabaseThatCannotBeMovedIsNeverDeleted() throws {
        let path = temporaryDatabase()
        let folder = (path as NSString).deletingLastPathComponent
        defer { chmod(folder, 0o700); removeDatabase(path) }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let garbage = Data(repeating: 0x5A, count: 8_192)
        try garbage.write(to: URL(fileURLWithPath: path))
        chmod(folder, 0o500)

        let store = try HistoryStore(path: path)
        try store.record(report: report(at: Date(), artifacts: 1), freeBytes: 1)
        #expect(try store.scans().count == 1)
        #expect(FileManager.default.contents(atPath: path) == garbage)
        #expect(!FileManager.default.fileExists(atPath: path + HistoryStore.corruptSuffix))
    }

    @Test func damagedPagesAreDetectedAndRecovered() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        do {
            let store = try HistoryStore(path: path, minimumStoredBytes: 0)
            for index in 0..<5 { try store.record(report: report(at: Date().addingTimeInterval(Double(index)), artifacts: 300), freeBytes: 1) }
        }
        // Scribble over everything past the first two pages (header and schema stay readable).
        let size = fileSize(path)
        #expect(size > 16_384)
        let handle = try #require(FileHandle(forWritingAtPath: path))
        try handle.seek(toOffset: 8_192)
        try handle.write(contentsOf: Data(repeating: 0xFF, count: size - 8_192))
        try handle.close()

        let store = try HistoryStore(path: path)
        #expect(FileManager.default.fileExists(atPath: path + HistoryStore.corruptSuffix))
        #expect(try store.scans().isEmpty)
        try store.record(report: report(at: Date(), artifacts: 1), freeBytes: 1)
        #expect(try store.scans().count == 1)
    }

    @Test func emptyFileIsJustANewDatabase() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data())
        let store = try HistoryStore(path: path)
        #expect(try pragma(store, "user_version") == HistoryStore.schemaVersion)
        #expect(!FileManager.default.fileExists(atPath: path + HistoryStore.corruptSuffix))
    }

    /// A database from a newer DiskCare (downgrade): kept as is, still readable and writable, never reset.
    @Test func newerSchemaIsUsedAsIs() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        do {
            let store = try HistoryStore(path: path)
            try store.record(report: report(at: Date().addingTimeInterval(-60), artifacts: 1), freeBytes: 5)
            try store.locked {
                try store.database.execute("ALTER TABLE scans ADD COLUMN future_column TEXT")
                try store.database.execute("CREATE TABLE future_table (x INTEGER)")
                try store.database.execute("PRAGMA user_version = \(HistoryStore.schemaVersion + 3)")
            }
        }
        let store = try HistoryStore(path: path)
        #expect(try pragma(store, "user_version") == HistoryStore.schemaVersion + 3)
        #expect(try store.scans().count == 1)
        try store.record(report: report(at: Date(), artifacts: 1), freeBytes: 6)
        #expect(try store.scans().map(\.freeBytes) == [5, 6])
        #expect(!FileManager.default.fileExists(atPath: path + HistoryStore.corruptSuffix))
    }

    /// The disk fills up mid-write (simulated with `max_page_count`): the write fails cleanly, earlier history is
    /// intact, the connection stays usable, and writing works again once there is room.
    @Test func fullDiskFailsTheWriteButKeepsHistory() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path, minimumStoredBytes: 0)
        let first = try store.record(report: report(at: Date().addingTimeInterval(-60), artifacts: 3), freeBytes: 1)
        let pages = try pragma(store, "page_count")
        _ = try pragma(store, "max_page_count = \(pages)")

        var thrown: (any Error)?
        do {
            try store.record(report: report(at: Date(), artifacts: 2_000, pathPadding: 200), freeBytes: 0)
        } catch {
            thrown = error
        }
        #expect((thrown as? SQLiteError)?.isFull == true)
        #expect(try store.scans() == [first], "the failed scan was rolled back as a whole")
        #expect(try store.artifactSizes(scanID: first.id).count == 3)
        // A small write may still fit in a free slot; either way it must not damage anything.
        try? store.record(sample: FreeSample(date: Date(), availableBytes: 0, importantBytes: nil, volumeUsedBytes: nil))

        _ = try pragma(store, "max_page_count = 1073741823")
        try store.record(report: report(at: Date(), artifacts: 2_000, pathPadding: 200), freeBytes: 0)
        #expect(try store.scans().count == 2)
        #expect(try store.locked { try store.database.query("PRAGMA integrity_check") { $0.text(0) } } == ["ok"])
    }

    @Test func recordingAScanCheckpointsAndTruncatesTheWAL() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path, minimumStoredBytes: 0)
        #expect(try pragma(store, "journal_size_limit") == Int64(HistoryStore.walSizeLimit))
        for index in 0..<3 {
            try store.record(report: report(at: Date().addingTimeInterval(Double(index)), artifacts: 500, pathPadding: 50), freeBytes: 1)
        }
        #expect(fileSize(path + "-wal") == 0, "a TRUNCATE checkpoint ran after the scan")
        #expect(fileSize(path) > 0)
        // Samples alone leave the WAL to SQLite's automatic checkpoints.
        try store.record(sample: FreeSample(date: Date(), availableBytes: 1, importantBytes: nil, volumeUsedBytes: nil))
        #expect(fileSize(path + "-wal") > 0)
        try store.checkpoint()
        #expect(fileSize(path + "-wal") == 0)
    }

    @Test func pruningManyOldScansShrinksTheFile() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path, minimumStoredBytes: 0)
        let now = Date()
        // 40 scans 200 days ago, past retention; inserted directly so record()'s own pruning does not drop them.
        for index in 0..<40 {
            let old = report(at: now.addingTimeInterval(-200 * 86_400 + Double(index)), artifacts: 400, pathPadding: 100)
            try store.locked {
                try store.database.run("INSERT INTO scans (time, roots, scanned_bytes, regenerable_bytes, artifact_count) VALUES (?, '[\"/w\"]', 0, 0, 0)",
                                       [.double(old.scannedAt.timeIntervalSince1970)])
                let id = store.database.lastInsertRowID
                try store.database.run("INSERT INTO artifact_sizes (scan_id, path, kind, bytes) VALUES (?, ?, 'cargo-target', 1)",
                                       old.artifacts.map { [.int(id), .text($0.path)] })
            }
        }
        try store.checkpoint()
        let before = fileSize(path)
        #expect(before > 2_000_000)

        try store.record(report: report(at: now, artifacts: 1), freeBytes: 1)
        #expect(try store.scans().count == 1, "history older than 90 days is gone")
        let freed = try pragma(store, "freelist_count")
        #expect(freed > 0, "a scan never vacuums: that stays out of the user-initiated path")

        #expect(!store.compactIfDue(now: now, powerAllows: false), "not on battery / Low Power Mode")
        #expect(try pragma(store, "freelist_count") == freed)
        #expect(store.compactIfDue(now: now, powerAllows: true))
        #expect(try pragma(store, "freelist_count") == 0, "freed pages were reclaimed")
        #expect(fileSize(path) < before / 4)
    }

    @Test func compactionRunsAtMostOncePerInterval() throws {
        let path = temporaryDatabase()
        defer { removeDatabase(path) }
        let store = try HistoryStore(path: path, minimumStoredBytes: 0)
        let now = Date()
        func freeManyPages() throws {
            try store.locked {
                try store.database.run("INSERT INTO scans (time, roots, scanned_bytes, regenerable_bytes, artifact_count) VALUES (?, '[]', 0, 0, 0)", [.double(1)])
                let id = store.database.lastInsertRowID
                try store.database.run("INSERT INTO artifact_sizes (scan_id, path, kind, bytes) VALUES (?, ?, 'cargo-target', 1)",
                                       (0..<8_000).map { [.int(id), .text("/w/\(String(repeating: "p", count: 100))/\($0)")] })
                try store.database.run("DELETE FROM scans WHERE id = ?", [.int(id)])
            }
        }
        try freeManyPages()
        #expect(store.compactIfDue(now: now, powerAllows: true))
        try freeManyPages()
        #expect(!store.compactIfDue(now: now.addingTimeInterval(6 * 86_400), powerAllows: true), "within a week of the last one")
        #expect(try pragma(store, "freelist_count") > 0)
        #expect(store.compactIfDue(now: now.addingTimeInterval(8 * 86_400), powerAllows: true))
        // Few free pages: never worth a rewrite.
        #expect(!store.compactIfDue(now: now.addingTimeInterval(30 * 86_400), powerAllows: true))
    }

    @Test func corruptionCodesAreRecognised() {
        #expect(SQLiteError(code: SQLITE_CORRUPT, message: "").isCorruption)
        #expect(SQLiteError(code: SQLITE_NOTADB, message: "").isCorruption)
        #expect(SQLiteError(code: SQLITE_CORRUPT | (1 << 8), message: "").isCorruption, "extended code")
        #expect(!SQLiteError(code: SQLITE_BUSY, message: "").isCorruption, "a locked database is not corrupt")
        #expect(!SQLiteError(code: SQLITE_CANTOPEN, message: "").isCorruption)
        #expect(SQLiteError(code: SQLITE_FULL, message: "").isFull)
    }
}
