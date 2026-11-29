import Darwin
import Foundation
import Testing
@testable import DiskCareCore

private func temporaryFolder(_ name: String) throws -> String {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-\(name)-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return ScanOptions.normalize(path)
}

private func remove(_ path: String) {
    _ = chmod(path, 0o700)
    try? FileManager.default.removeItem(atPath: path)
}

@Suite struct DurableFileTests {
    @Test func writesAtomicallyAndLeavesNoTemporary() throws {
        let folder = try temporaryFolder("durable")
        defer { remove(folder) }
        let path = folder + "/state.json"
        try DurableFile.writeJSON(["a", "b"], to: path)
        try DurableFile.writeJSON(["c"], to: path)
        #expect(DurableFile.loadJSON([String].self, from: path) == ["c"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["state.json"])
    }

    @Test func missingFileIsNilWithoutCorruptCopy() throws {
        let folder = try temporaryFolder("durable")
        defer { remove(folder) }
        #expect(DurableFile.loadJSON([String].self, from: folder + "/none.json") == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder).isEmpty)
    }

    @Test(arguments: ["garbage", "", "[\"trunc"])
    func unreadableFileIsSetAsideAndReplaced(content: String) throws {
        let folder = try temporaryFolder("durable")
        defer { remove(folder) }
        let path = folder + "/last-scan.json"
        try Data(content.utf8).write(to: URL(fileURLWithPath: path))

        #expect(DurableFile.loadJSON([String].self, from: path) == nil)
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(FileManager.default.contents(atPath: path + DurableFile.corruptSuffix) == Data(content.utf8), "kept for diagnosis")

        try DurableFile.writeJSON(["fresh"], to: path)
        #expect(DurableFile.loadJSON([String].self, from: path) == ["fresh"])
    }

    @Test func dataFromAnIncompatibleVersionFallsBack() throws {
        struct Old: Codable { let version: Int; let items: [String] }
        struct New: Codable { let version: Int; let items: [Int]; let extra: String }
        let folder = try temporaryFolder("durable")
        defer { remove(folder) }
        let path = folder + "/state.json"
        try DurableFile.writeJSON(New(version: 9, items: [1], extra: "x"), to: path)
        #expect(DurableFile.loadJSON(Old.self, from: path) == nil)
        #expect(FileManager.default.fileExists(atPath: path + DurableFile.corruptSuffix))
    }

    /// A write that cannot complete (here: the folder became read-only; on a full disk: ENOSPC) throws and
    /// leaves the previous file intact, with no temporary behind.
    @Test func failedWriteKeepsThePreviousFile() throws {
        let folder = try temporaryFolder("durable")
        defer { remove(folder) }
        let path = folder + "/state.json"
        try DurableFile.writeJSON(["old"], to: path)
        chmod(folder, 0o500)
        #expect(throws: (any Error).self) { try DurableFile.writeJSON(["new"], to: path) }
        chmod(folder, 0o700)
        #expect(DurableFile.loadJSON([String].self, from: path) == ["old"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["state.json"])
    }

    @Test func failedRenameRemovesTheTemporary() throws {
        let folder = try temporaryFolder("durable")
        defer { remove(folder) }
        let path = folder + "/state.json"
        // A non-empty directory where the file should go: the rename fails after the data was written.
        try FileManager.default.createDirectory(atPath: path + "/inside", withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try DurableFile.writeJSON(["x"], to: path) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["state.json"])
    }

    @Test func temporariesOfAKilledWriteAreSweptOnlyWhenStale() throws {
        let folder = try temporaryFolder("durable")
        defer { remove(folder) }
        let path = folder + "/state.json"
        let stale = DurableFile.temporaryPrefix(of: path) + "stale"
        let inFlight = DurableFile.temporaryPrefix(of: path) + "in-flight"
        for file in [stale, inFlight] { try Data("partial".utf8).write(to: URL(fileURLWithPath: file)) }
        let old = Date().addingTimeInterval(-DurableFile.staleTemporaryAge - 60)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: stale)

        try DurableFile.writeJSON(["x"], to: path)
        #expect(!FileManager.default.fileExists(atPath: stale))
        #expect(FileManager.default.fileExists(atPath: inFlight), "may belong to a concurrent writer")
    }

    /// When the unreadable file cannot be moved aside (read-only folder), it is never deleted nor overwritten.
    @Test func unreadableFileThatCannotBeMovedIsKept() throws {
        let folder = try temporaryFolder("durable")
        defer { remove(folder) }
        let path = folder + "/kept.json"
        try Data("garbage".utf8).write(to: URL(fileURLWithPath: path))
        chmod(folder, 0o500)
        defer { chmod(folder, 0o700) }
        #expect(DurableFile.loadJSON([String].self, from: path) == nil)
        chmod(folder, 0o700)
        #expect(FileManager.default.contents(atPath: path) == Data("garbage".utf8))
        #expect(throws: (any Error).self) { try DurableFile.writeJSON(["new"], to: path) }
        #expect(FileManager.default.contents(atPath: path) == Data("garbage".utf8), "not overwritten either")
    }

    @Test func squashMergeCacheSurvivesACorruptFile() throws {
        let folder = try temporaryFolder("squash")
        defer { remove(folder) }
        let path = folder + "/squash-merge-cache.json"
        try Data("[[\"a:b\",\"1\"],[\"c".utf8).write(to: URL(fileURLWithPath: path))
        let cache = SquashMergeCache(path: path)
        #expect(cache.verdict(head: "a", base: "b") == nil)
        cache.store(true, head: "h", base: "b")
        cache.save()
        #expect(SquashMergeCache(path: path).verdict(head: "h", base: "b") == true)
        #expect(FileManager.default.fileExists(atPath: path + DurableFile.corruptSuffix))
    }
}

@Suite struct DeletionLogRobustnessTests {
    private func record(_ path: String, _ result: String, at time: TimeInterval = 0) -> DeletionRecord {
        DeletionRecord(time: Date(timeIntervalSince1970: 1_700_000_000 + time), path: path, bytes: 1, mode: "delete", source: "artifact", result: result)
    }

    /// A crash or a full disk mid-write leaves a torn last line; the next record must not be glued to it.
    @Test func tornLastLineDoesNotSwallowTheNextRecord() throws {
        let folder = try temporaryFolder("log")
        defer { remove(folder) }
        let log = DeletionLog(path: folder + "/deletions.jsonl")
        log.append(record("/a", "ok"))
        let handle = try #require(FileHandle(forWritingAtPath: log.path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"bytes":1,"mode":"del"#.utf8))
        try handle.close()

        log.append(record("/b", "started", at: 1))
        log.append(record("/b", "ok", at: 2))
        #expect(log.records().map(\.path) == ["/a", "/b", "/b"])
    }

    @Test func rotatesPastTheSizeLimitKeepingThePreviousLog() throws {
        let folder = try temporaryFolder("log")
        defer { remove(folder) }
        let log = DeletionLog(path: folder + "/deletions.jsonl", rotationBytes: 400)
        for index in 0..<12 { log.append(record("/p\(index)", "ok", at: Double(index))) }
        #expect(FileManager.default.fileExists(atPath: folder + "/deletions.1.jsonl"))
        let size = try #require(try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int)
        #expect(size < 800)
        let paths = log.records().map(\.path)
        #expect(paths.last == "/p11")
        #expect(paths == paths.sorted { Int($0.dropFirst(2))! < Int($1.dropFirst(2))! }, "oldest first across both files")
    }

    @Test func concurrentAppendsKeepEveryLineIntact() throws {
        let folder = try temporaryFolder("log")
        defer { remove(folder) }
        let log = DeletionLog(path: folder + "/deletions.jsonl", rotationBytes: 1 << 30)
        DispatchQueue.concurrentPerform(iterations: 200) { log.append(record("/p\($0)", "ok")) }
        #expect(Set(log.records().map(\.path)).count == 200)
    }

    /// Writers on separate descriptors (as the app and the CLI are) rotate exactly once between them: no record
    /// is lost to a second rotation replacing the first one's `.1` file.
    @Test func concurrentWritersRotateOnceAndLoseNothing() throws {
        let folder = try temporaryFolder("log")
        defer { remove(folder) }
        let probe = DeletionLog(path: folder + "/probe.jsonl")
        probe.append(record("/p000", "ok"))
        let lineBytes = try #require(try FileManager.default.attributesOfItem(atPath: probe.path)[.size] as? Int)
        // 400 lines; the limit sits at 70% of them, so one rotation is needed and a second would lose records.
        let log = DeletionLog(path: folder + "/deletions.jsonl", rotationBytes: Int64(lineBytes * 280))
        DispatchQueue.concurrentPerform(iterations: 400) { log.append(record(String(format: "/p%03d", $0), "ok")) }
        let paths = log.records().map(\.path)
        #expect(paths.count == 400)
        #expect(Set(paths).count == 400)
    }

    /// Another process holding the log's lock (the CLI mid-append) makes this writer wait instead of racing it.
    @Test func appendWaitsForALockHeldByAnotherProcess() throws {
        let folder = try temporaryFolder("log")
        defer { remove(folder) }
        let log = DeletionLog(path: folder + "/deletions.jsonl")
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = ["-e", #"use Fcntl ":flock"; open(F, ">>", $ARGV[0]) or die; flock(F, LOCK_EX) or die; print "locked\n"; $| = 1; sleep 1"#, log.lockPath]
        let output = Pipe()
        holder.standardOutput = output
        try holder.run()
        _ = output.fileHandleForReading.availableData  // "locked"
        let clock = ContinuousClock.now
        log.append(record("/after", "ok"))
        #expect(ContinuousClock.now - clock >= .milliseconds(500), "blocked until the other process released the lock")
        #expect(log.records().map(\.path) == ["/after"])
        holder.waitUntilExit()
    }

    @Test func reportsDeletionsThatNeverFinished() throws {
        let folder = try temporaryFolder("log")
        defer { remove(folder) }
        let log = DeletionLog(path: folder + "/deletions.jsonl")
        log.append(record("/done", "started", at: 0))
        log.append(record("/done", "ok", at: 1))
        log.append(record("/killed", "started", at: 2))
        #expect(log.unfinished().map(\.path) == ["/killed"])
    }
}

/// DiskCare killed mid-delete: the directory was already renamed to `.diskcare-deleting-<UUID>`. The next scan
/// must find it as a leftover and the next cleanup must finish it, through the same guard as any deletion.
@Suite struct InterruptedCleanupTests {
    @Test func leftoverOfAKilledCleanupIsFoundAndFinished() throws {
        let root = try temporaryFolder("interrupted")
        defer { remove(root) }
        let project = root + "/app"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: project + "/package.json"))
        let staging = project + "/" + Cleaner.stagingPrefix + UUID().uuidString
        try FileManager.default.createDirectory(atPath: staging + "/pkg/lib", withIntermediateDirectories: true)
        try Data(count: 50_000).write(to: URL(fileURLWithPath: staging + "/pkg/lib/index.js"))
        // The log shows the start only, as after a kill.
        let log = DeletionLog(path: root + "/deletions.jsonl")
        log.append(DeletionRecord(path: project + "/node_modules", bytes: 50_000, mode: "delete", source: "artifact", result: "started"))

        let report = DiskAnalyzer.analyze(ScanOptions(roots: [root]), inspectGit: false)
        let leftover = try #require(report.artifacts.first { $0.kind == .cleanupLeftover })
        #expect(leftover.path == staging)

        let candidate = CleanupCandidate(
            action: .deleteArtifact, path: leftover.path, kind: .cleanupLeftover, bytes: leftover.totals.bytes, hardlinkedBytes: 0,
            idleDays: nil, workspacePath: nil, mainRepositoryPath: nil, reason: "interrupted cleanup"
        )
        let outcomes = Cleaner.execute([candidate], roots: [root], mode: .delete, log: log)
        #expect(outcomes.map(\.succeeded) == [true])
        #expect(!FileManager.default.fileExists(atPath: staging))
        #expect(FileManager.default.fileExists(atPath: project + "/package.json"), "only the leftover goes")
        #expect(log.unfinished().map(\.path) == [project + "/node_modules"], "the killed run stays visible in the audit log")
    }

    @Test func directoryThatOnlyLooksLikeALeftoverIsNotOne() {
        #expect(!Cleaner.isStagingName(Cleaner.stagingPrefix + "my-notes"))
        #expect(ArtifactRules.classify(directoryName: Cleaner.stagingPrefix + "backup", parentMarkers: [], vendored: false) == nil)
    }
}

@Suite struct ScanLifecycleTests {
    @Test func cancelledScanStopsEarlyAndStillReports() throws {
        let root = try temporaryFolder("cancel")
        defer { remove(root) }
        for index in 0..<50 {
            try FileManager.default.createDirectory(atPath: root + "/d\(index)/a/b", withIntermediateDirectories: true)
        }
        let progress = ScanProgress()
        progress.cancel()
        let report = DiskAnalyzer.analyze(ScanOptions(roots: [root], progress: progress), inspectGit: false)
        #expect(report.stats.directories < 50, "no descent after cancellation")
        #expect(report.roots == [root])
    }

    @Test func unreadableDirectoryIsCountedAsAnErrorAndSkipped() throws {
        let root = try temporaryFolder("tcc")
        let locked = root + "/locked"
        defer { remove(locked); remove(root) }
        try FileManager.default.createDirectory(atPath: locked + "/inner", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/open", withIntermediateDirectories: true)
        try Data(count: 8_192).write(to: URL(fileURLWithPath: root + "/open/file"))
        chmod(locked, 0)
        defer { chmod(locked, 0o700) }

        let tree = FileSystemScanner.scan(ScanOptions(roots: [root]))
        #expect(tree.stats.errors >= 1)
        #expect(tree.stats.files == 1)
        #expect(tree.stats.bytes > 0)
    }
}

@Suite struct SubprocessTests {
    @Test func hungProcessIsStoppedAtTheTimeout() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let clock = ContinuousClock.now
        let result = Subprocess.collect(process, pipe: pipe, timeout: 0.3)
        #expect(result.timedOut)
        #expect(!process.isRunning)
        #expect(ContinuousClock.now - clock < .seconds(5))
    }

    @Test func processIgnoringSIGTERMIsKilled() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; while :; do sleep 0.05; done"]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let clock = ContinuousClock.now
        let result = Subprocess.collect(process, pipe: nil, timeout: 0.3, grace: 0.3)
        #expect(result.timedOut)
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(ContinuousClock.now - clock < .seconds(5))
    }

    /// The child exits but leaves a grandchild holding its stdout: the output is complete, nothing waits for it.
    @Test func grandchildHoldingThePipeDoesNotBlock() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "echo done; sleep 30 &"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let clock = ContinuousClock.now
        let result = Subprocess.collect(process, pipe: pipe, timeout: 20)
        #expect(!result.timedOut)
        #expect(String(decoding: result.output, as: UTF8.self) == "done\n")
        #expect(ContinuousClock.now - clock < .seconds(5))
    }

    @Test func hungGitCommandReturnsNilWithinTheTimeout() throws {
        let folder = try temporaryFolder("git-hang")
        defer { remove(folder) }
        let clock = ContinuousClock.now
        let output = GitInspector.run(folder, ["-c", "alias.hang=!sleep 30", "hang"], timeout: 0.5)
        #expect(output == nil)
        #expect(ContinuousClock.now - clock < .seconds(8))
    }

    @Test func gitOutputLargerThanTheLimitIsUnknown() throws {
        let folder = try temporaryFolder("git-big")
        defer { remove(folder) }
        #expect(GitInspector.run(folder, ["--version"], maxOutputBytes: 4) == nil)
        #expect(GitInspector.run(folder, ["--version"])?.hasPrefix("git version") == true)
    }
}

@Suite struct HTTPParserHardeningTests {
    /// Lengths near Int.max from a broken or hostile daemon used to overflow (a trap, i.e. a crash).
    @Test func hugeContentLengthDoesNotTrap() throws {
        let bytes = Array("HTTP/1.1 200 OK\r\nContent-Length: 9223372036854775807\r\n\r\n{}".utf8)
        let head = try #require(try HTTPResponseParser.parseHead(bytes))
        #expect(!head.mayBeComplete(bytes))
        #expect(try HTTPResponseParser.parse(bytes, isComplete: false) == nil)
        #expect(throws: HTTPClientError.self) { try HTTPResponseParser.parse(bytes, isComplete: true) }
    }

    @Test func hugeChunkSizeDoesNotTrap() throws {
        let bytes = Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7fffffffffffffff\r\nab".utf8)
        #expect(try HTTPResponseParser.parse(bytes, isComplete: false) == nil)
        #expect(throws: HTTPClientError.self) { try HTTPResponseParser.parse(bytes, isComplete: true) }
    }
}
