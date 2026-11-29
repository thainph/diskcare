import Foundation
import Testing
@testable import DiskCareCore

/// Scan-speed benchmark over a generated tree of about 50k files (JS projects with `node_modules`,
/// Rust projects with `target`, plain folders). Slow, so off by default:
///
///   DISKCARE_BENCH=1 swift test -c release --filter ScanBenchmarkTests
///
/// Optional: `DISKCARE_BENCH_ROUNDS` (default 3), `DISKCARE_BENCH_OUT=<file.json>` to keep the numbers.
/// Every round runs on a warm cache (the fixture was just written), so this measures CPU work of the
/// walker and the analyzer, not cold disk reads.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["DISKCARE_BENCH"] == "1"))
struct ScanBenchmarkTests {
    struct Fixture {
        let root: String
        let files: Int
        let directories: Int
    }

    static func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-bench-\(UUID().uuidString)").path
        let fm = FileManager.default
        var files = 0
        var directories = Set<String>()
        let payload = Data(repeating: 0x61, count: 512)
        func write(_ relative: String) throws {
            let path = root + "/" + relative
            let directory = (path as NSString).deletingLastPathComponent
            if directories.insert(directory).inserted {
                try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
            }
            guard fm.createFile(atPath: path, contents: payload) else { throw CocoaError(.fileWriteUnknown) }
            files += 1
        }
        // 60 JS projects: 20 sources + 25 packages × 2 folders × 10 files in node_modules, and a dist.
        for project in 0..<60 {
            let base = "web/app\(project)"
            try write("\(base)/package.json")
            for file in 0..<20 { try write("\(base)/src/module\(file).ts") }
            for package in 0..<25 {
                for folder in ["lib", "dist"] {
                    for file in 0..<10 { try write("\(base)/node_modules/pkg\(package)/\(folder)/f\(file).js") }
                }
            }
            for file in 0..<5 { try write("\(base)/dist/chunk\(file).js") }
        }
        // 30 Rust projects: sources and a target folder with deps/build/incremental.
        for project in 0..<30 {
            let base = "rust/crate\(project)"
            try write("\(base)/Cargo.toml")
            for file in 0..<10 { try write("\(base)/src/m\(file).rs") }
            for folder in ["deps", "build", "incremental"] {
                for file in 0..<130 { try write("\(base)/target/debug/\(folder)/o\(file).rlib") }
            }
        }
        // Plain folders with documents (no artifacts).
        for folder in 0..<20 {
            for sub in 0..<10 {
                for file in 0..<30 { try write("docs/d\(folder)/s\(sub)/note\(file).md") }
            }
        }
        return Fixture(root: root, files: files, directories: directories.count)
    }

    struct Timing: Codable {
        var name: String
        var seconds: [Double]
        var best: Double { seconds.min() ?? 0 }
        var median: Double { seconds.sorted()[seconds.count / 2] }
    }

    @Test func scanSpeed() async throws {
        let rounds = Int(ProcessInfo.processInfo.environment["DISKCARE_BENCH_ROUNDS"] ?? "") ?? 3
        let created = ContinuousClock.now
        let fixture = try Self.makeFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.root) }
        let setup = created.duration(to: .now)

        func measure(_ name: String, _ body: () -> Int64) -> Timing {
            var timing = Timing(name: name, seconds: [])
            for _ in 0..<rounds {
                let start = ContinuousClock.now
                let files = body()
                timing.seconds.append(start.duration(to: .now).seconds)
                #expect(files == Int64(fixture.files))
            }
            return timing
        }
        let options = { (priority: ScanPriority) in ScanOptions(roots: [fixture.root], priority: priority) }
        var timings = [
            measure("walker userInitiated (4 threads)") { FileSystemScanner.scan(options(.userInitiated)).stats.files },
            measure("walker background (1 thread, throttled)") { FileSystemScanner.scan(options(.background)).stats.files },
        ]
        timings.append(measure("analyze userInitiated, no git") {
            let report = DiskAnalyzer.analyze(options(.userInitiated), inspectGit: false)
            #expect(report.artifacts.count >= 90 + 60)
            return report.stats.files
        })

        print("scan benchmark: \(fixture.files) files, \(fixture.directories) dirs, setup \(String(format: "%.1f", setup.seconds)) s")
        for timing in timings {
            print(String(format: "  %-42@ best %.3f s  median %.3f s  (%.0f files/s)",
                         timing.name as NSString, timing.best, timing.median, Double(fixture.files) / timing.best))
        }
        if let out = ProcessInfo.processInfo.environment["DISKCARE_BENCH_OUT"], !out.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(["files": fixture.files, "directories": fixture.directories]).write(to: URL(fileURLWithPath: out + ".fixture.json"))
            try encoder.encode(timings).write(to: URL(fileURLWithPath: out))
        }
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
