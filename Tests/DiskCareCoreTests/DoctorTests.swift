import Foundation
import Testing
@testable import DiskCareCore

@Suite struct DoctorTests {
    /// Temporary fake home directory; never the real one.
    private final class TempHome {
        let path: String
        init() throws {
            path = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-doctor-\(UUID().uuidString)").path
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(atPath: path) }

        func write(_ relative: String, _ contents: String) throws {
            let url = URL(fileURLWithPath: path + "/" + relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }

        func read(_ relative: String) -> String? { try? String(contentsOfFile: path + "/" + relative, encoding: .utf8) }

        func files(prefix: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { $0.hasPrefix(prefix) }
        }
    }

    private func context(_ home: TempHome, environment: [String: String] = [:], report: ScanReport? = nil) -> DoctorContext {
        // Hermetic: only tools on `environment`'s PATH count, not what is installed on this Mac.
        DoctorContext(home: home.path, environment: environment, report: report, runCommand: { _, _, _ in nil }, measureSizes: false,
                      searchesStandardLocations: false)
    }

    private func report(_ artifacts: [(String, ArtifactKind, Int64)]) -> ScanReport {
        let entries = artifacts.map { path, kind, bytes in
            var totals = Totals()
            totals.bytes = bytes
            return ArtifactEntry(path: path, kind: kind, totals: totals, workspacePath: nil, projectLastChangeAt: nil)
        }
        return ScanReport(roots: ["/w"], scannedAt: Date(), stats: ScanStats(), gitDurationSeconds: 0, artifacts: entries, workspaces: [])
    }

    // MARK: Terraform

    @Test func terraformWarnsWithoutCacheAndFixCreatesFile() throws {
        let home = try TempHome()
        let check = TerraformPluginCacheCheck()
        #expect(check.evaluate(context(home)).status == .warning)

        let applied = try #require(try Doctor.apply(check.id, context: context(home)))
        #expect(applied.backupPath == nil)
        let text = try #require(home.read(".terraformrc"))
        #expect(TerraformRC.value(of: "plugin_cache_dir", in: text) == "$HOME/.terraform.d/plugin-cache")
        #expect(TerraformRC.value(of: "plugin_cache_may_break_dependency_lock_file", in: text) == "true")
        #expect(FileManager.default.fileExists(atPath: home.path + "/.terraform.d/plugin-cache"))
        #expect(check.evaluate(context(home)).status == .ok)

        // Idempotent: nothing left to change, file untouched.
        #expect(try Doctor.apply(check.id, context: context(home)) == nil)
        #expect(home.read(".terraformrc") == text)
    }

    @Test func terraformMergeKeepsExistingValuesAndBacksUp() throws {
        let home = try TempHome()
        let cacheDir = home.path + "/custom-cache"
        let original = """
        # mine
        plugin_cache_dir = "\(cacheDir)" // keep
        provider_installation {
          plugin_cache_may_break_dependency_lock_file = true
          direct {}
        }
        """
        try home.write(".terraformrc", original)
        let check = TerraformPluginCacheCheck()
        // The key inside a block does not count as the top-level setting.
        let result = check.evaluate(context(home))
        #expect(result.status == .info)
        #expect(result.isAutoFixable)

        let change = try #require(try check.proposedChange(context(home)))
        #expect(change.directoriesToCreate == [cacheDir])
        #expect(change.diff.contains("+plugin_cache_may_break_dependency_lock_file = true"))
        #expect(!change.diff.contains("+plugin_cache_dir"))

        let applied = try change.apply(now: Date(timeIntervalSince1970: 0))
        let backup = try #require(applied.backupPath)
        #expect(try String(contentsOfFile: backup, encoding: .utf8) == original)
        #expect(home.files(prefix: ".terraformrc.diskcare-backup-").count == 1)

        let merged = try #require(home.read(".terraformrc"))
        #expect(merged.hasPrefix(original))
        #expect(merged.components(separatedBy: "plugin_cache_dir").count == 2)
        #expect(TerraformRC.merged(merged) == nil)
    }

    @Test func terraformDetectsEnvironmentAndShellExports() throws {
        let home = try TempHome()
        try home.write(".zshrc", "# export TF_PLUGIN_CACHE_DIR=/commented\nexport TF_PLUGIN_CACHE_DIR=\"$HOME/.tfcache\"\n")
        let result = TerraformPluginCacheCheck().evaluate(context(home))
        #expect(result.status == .info)
        #expect(result.details.contains { $0.contains("$HOME/.tfcache") && $0.contains(".zshrc") })

        let fromEnv = TerraformPluginCacheCheck().evaluate(context(home, environment: ["TF_PLUGIN_CACHE_DIR": "/x"]))
        #expect(fromEnv.details.contains { $0.contains("current environment") })
    }

    @Test func terraformHonoursCliConfigFile() throws {
        let home = try TempHome()
        let env = ["TF_CLI_CONFIG_FILE": "$HOME/tf/cli.tfrc"]
        let change = try #require(try TerraformPluginCacheCheck().proposedChange(context(home, environment: env)))
        #expect(change.path == home.path + "/tf/cli.tfrc")
    }

    @Test func applyRefusesWhenFileChangedSinceProposal() throws {
        let home = try TempHome()
        let change = try #require(try TerraformPluginCacheCheck().proposedChange(context(home)))
        try home.write(".terraformrc", "credentials \"x\" {}\n")
        #expect(throws: DoctorError.self) { try change.apply() }
    }

    @Test func terraformSavingsKeepThreeLargestCopies() {
        let gb: Int64 = 1_000_000_000
        let report = report([
            ("/w/a/.terraform", .terraform, 2 * gb), ("/w/b/.terraform", .terraform, gb),
            ("/w/c/.terraform", .terraform, gb), ("/w/d/.terraform", .terraform, gb),
            ("/w/e/.terraform", .terraform, gb), ("/w/r/target", .cargoTarget, 5 * gb),
        ])
        #expect(TerraformPluginCacheCheck.estimatedSavings(report) == 2 * gb)
        #expect(TerraformPluginCacheCheck.estimatedSavings(nil) == nil)
        #expect(CargoBuildCacheCheck.estimatedSavings(report) == 0)
    }

    // MARK: Cargo

    @Test func cargoSuggestsSccacheAndAddsItUnderExistingBuildTable() throws {
        let home = try TempHome()
        try home.write("bin/sccache", "#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path + "/bin/sccache")
        try home.write(".cargo/config.toml", "[net]\ngit-fetch-with-cli = true\n\n[build]\njobs = 8\n\n[alias]\nb = \"build\"\n")
        let environment = ["PATH": home.path + "/bin"]
        let check = CargoBuildCacheCheck()
        let before = check.evaluate(context(home, environment: environment))
        #expect(before.status == .info && before.isAutoFixable)

        let applied = try #require(try Doctor.apply(check.id, context: context(home, environment: environment)))
        let backup = try #require(applied.backupPath)
        #expect(try String(contentsOfFile: backup, encoding: .utf8).hasPrefix("[net]"))
        let text = try #require(home.read(".cargo/config.toml"))
        #expect(text.components(separatedBy: "[build]").count == 2)
        #expect(text.contains("[build]\nrustc-wrapper = \"\(home.path)/bin/sccache\""))
        #expect(CargoConfig.targetDir(in: text) == nil, "no shared target dir any more")
        #expect(check.evaluate(context(home, environment: environment)).status == .ok)
        #expect(try Doctor.apply(check.id, context: context(home, environment: environment)) == nil)
        #expect(check.managedLocations(context(home, environment: environment)) == [home.path + "/Library/Caches/Mozilla.sccache"])
    }

    @Test func cargoAppendsBuildTableOrCreatesFile() throws {
        #expect(CargoConfig.merged(nil, key: "rustc-wrapper", value: "/s", comment: "c")?.hasPrefix("[build]\nrustc-wrapper = \"/s\"") == true)
        let appended = try #require(CargoConfig.merged("[net]\nretry = 3", key: "rustc-wrapper", value: "/s", comment: "c"))
        #expect(appended.hasPrefix("[net]\nretry = 3\n\n[build]\nrustc-wrapper = \"/s\""))
        #expect(CargoConfig.merged("[build]\nrustc-wrapper = \"/x\"", key: "rustc-wrapper", value: "/s", comment: "c") == nil)
    }

    @Test func cargoDetectsAllTargetDirSpellings() {
        #expect(CargoConfig.targetDir(in: "build.target-dir = \"/a\"") == "/a")
        #expect(CargoConfig.targetDir(in: "[build]\n# target-dir = \"/no\"\ntarget-dir = '/b' # yes") == "/b")
        #expect(CargoConfig.targetDir(in: "build = { jobs = 2, target-dir = \"/c\" }") == "/c")
        #expect(CargoConfig.targetDir(in: "[target.x86_64]\ntarget-dir = \"/no\"") == nil)
        #expect(CargoConfig.targetDir(in: "[build]\n# target-dir = \"/no\"") == nil)
    }

    @Test func cargoSharedTargetDirIsReportedNotRecommended() throws {
        let home = try TempHome()
        let target = home.path + "/shared"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        try home.write(".cargo/config", "[build]\ntarget-dir = \"\(target)\"\n")  // legacy file name
        let result = CargoBuildCacheCheck().evaluate(context(home))
        #expect(result.status == .info && !result.isAutoFixable)
        #expect(result.fix?.contains("never goes stale") == true)
        #expect(result.details.contains { $0.contains("shared build dir") })
        let custom = CargoBuildCacheCheck().configPath(context(home, environment: ["CARGO_HOME": "/opt/cargo"]))
        #expect(custom == "/opt/cargo/config.toml")
    }

    /// What doctor versions before 0.2.0 wrote to `~/.cargo/config.toml`.
    private func doctorAddedTargetDir(_ path: String) -> String {
        "target-dir = \"\(path)\"  # shared by all projects (added by diskcare doctor)"
    }

    private func installSccache(_ home: TempHome) throws -> [String: String] {
        try home.write("bin/sccache", "#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path + "/bin/sccache")
        return ["PATH": home.path + "/bin"]
    }

    @Test func cargoRevertsTheSharedTargetDirDoctorAddedAndAddsSccache() throws {
        let home = try TempHome()
        let target = home.path + "/.cargo/target-shared"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        let original = "[net]\nretry = 3\n\n[build]\n\(doctorAddedTargetDir(target))\n"
        try home.write(".cargo/config.toml", original)
        let environment = try installSccache(home)
        let check = CargoBuildCacheCheck()

        let before = check.evaluate(context(home, environment: environment))
        #expect(before.status == .warning && before.isAutoFixable)
        #expect(before.actions.first == .applyFix)
        #expect(before.details.contains { $0.contains("build.target-dir was added by an older diskcare doctor") })
        #expect(before.fix?.contains("diskcare doctor --fix cargo-build-cache") == true)

        let change = try #require(try Doctor.proposedChange(for: check.id, context: context(home, environment: environment)))
        #expect(change.diff.contains("-\(doctorAddedTargetDir(target))"))
        #expect(change.diff.contains("+rustc-wrapper = \"\(home.path)/bin/sccache\""))
        #expect(change.followUp.first?.contains("rm -rf '\(target)'") == true)
        let applied = try change.apply(now: Date(timeIntervalSince1970: 0))
        #expect(try String(contentsOfFile: try #require(applied.backupPath), encoding: .utf8) == original)
        let text = try #require(home.read(".cargo/config.toml"))
        #expect(text == "[net]\nretry = 3\n\n[build]\nrustc-wrapper = \"\(home.path)/bin/sccache\"  # shared compiler cache with a size cap (added by diskcare doctor)\n")
        #expect(FileManager.default.fileExists(atPath: target), "the dir itself is left to the user")

        // Cargo no longer uses the dir: only sccache is reported.
        try FileManager.default.removeItem(atPath: target)
        #expect(check.evaluate(context(home, environment: environment)).status == .ok)
        #expect(try Doctor.apply(check.id, context: context(home, environment: environment)) == nil)
    }

    @Test func cargoRevertWithoutSccacheDropsTheEmptyBuildTable() throws {
        let home = try TempHome()
        // The dir is gone already, but the next build would create it again.
        try home.write(".cargo/config.toml", "[net]\nretry = 3\n\n[build]\n\(doctorAddedTargetDir(home.path + "/gone"))\n")
        let check = CargoBuildCacheCheck()
        let before = check.evaluate(context(home))
        #expect(before.status == .warning && before.isAutoFixable)
        #expect(before.fix?.contains("brew install sccache") == true)

        _ = try #require(try Doctor.apply(check.id, context: context(home)))
        #expect(home.read(".cargo/config.toml") == "[net]\nretry = 3\n")
        let after = check.evaluate(context(home))
        #expect(after.status == .info && !after.isAutoFixable, "back to the plain sccache suggestion")
    }

    @Test func cargoNeverTouchesATargetDirTheUserSet() throws {
        let home = try TempHome()
        let target = home.path + "/mine"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        let original = "[build]\ntarget-dir = \"\(target)\"  # my choice\n"
        try home.write(".cargo/config.toml", original)
        try home.write(".zshrc", "export CARGO_TARGET_DIR=\"\(target)-env\"  # (added by diskcare doctor)\n")
        let environment = try installSccache(home)
        let check = CargoBuildCacheCheck()

        let result = check.evaluate(context(home, environment: environment))
        #expect(!result.isAutoFixable)
        #expect(result.fix?.contains("Remove the setting") == true)
        #expect(result.fix?.contains("cargo-target-shared/<profile>/stale") == true)
        // The sccache part of the fix still applies; the user's target-dir line stays as it was.
        let change = try #require(try check.proposedChange(context(home, environment: environment)))
        #expect(change.newContents.contains("target-dir = \"\(target)\"  # my choice"))
        #expect(!change.diff.contains("-target-dir"))
        #expect(home.read(".zshrc")?.contains("CARGO_TARGET_DIR") == true)
    }

    @Test func cargoRemovesOnlyMarkedBuildDirLines() throws {
        let marker = "# (added by diskcare doctor)"
        // Dotted key at top level, build-dir too; other keys keep the table.
        let dotted = try #require(CargoConfig.removingDoctorBuildDirs("build.target-dir = \"/t\" \(marker)\n[net]\nretry = 3\n"))
        #expect(dotted.text == "[net]\nretry = 3\n" && dotted.removedKeys == ["build.target-dir"])
        let both = try #require(CargoConfig.removingDoctorBuildDirs("[build]\njobs = 8\nbuild-dir = \"/b\" \(marker)\ntarget-dir = \"/t\" \(marker)\n"))
        #expect(both.text == "[build]\njobs = 8\n" && both.removedKeys == ["build.build-dir", "build.target-dir"])
        // Table in the middle: one blank line stays between its neighbours.
        let middle = try #require(CargoConfig.removingDoctorBuildDirs("[a]\nx = 1\n\n[build]\ntarget-dir = \"/t\" \(marker)\n\n[b]\ny = 2\n"))
        #expect(middle.text == "[a]\nx = 1\n\n[b]\ny = 2\n")
        #expect(CargoConfig.removingDoctorBuildDirs("[build]\ntarget-dir = \"/t\" \(marker)\n")?.text == "")
        // No marker in the comment, marker only inside the value, other tables, inline tables: untouched.
        #expect(CargoConfig.removingDoctorBuildDirs("[build]\ntarget-dir = \"/t\"\n") == nil)
        #expect(CargoConfig.removingDoctorBuildDirs("[build]\ntarget-dir = \"/t (added by diskcare doctor)\"\n") == nil)
        #expect(CargoConfig.removingDoctorBuildDirs("[target.x]\ntarget-dir = \"/t\" \(marker)\n") == nil)
        #expect(CargoConfig.removingDoctorBuildDirs("build = { target-dir = \"/t\" } \(marker)\n") == nil)
        // A table with a comment left is kept.
        #expect(CargoConfig.removingDoctorBuildDirs("[build]\n# mine\ntarget-dir = \"/t\" \(marker)\n")?.text == "[build]\n# mine\n")
    }

    @Test func cargoConfigHandlesCRLFLineEndings() throws {
        let marker = "# (added by diskcare doctor)"
        #expect(CargoConfig.targetDir(in: "[build]\r\ntarget-dir = \"/t\"\r\n") == "/t")
        let reverted = try #require(CargoConfig.removingDoctorBuildDirs("[net]\r\nretry = 3\r\n\r\n[build]\r\ntarget-dir = \"/t\" \(marker)\r\n"))
        #expect(reverted.text == "[net]\r\nretry = 3\r\n")
        // The wrapper joins the existing table instead of adding a second `[build]` Cargo would reject.
        #expect(CargoConfig.merged("[build]\r\njobs = 8\r\n", key: "rustc-wrapper", value: "/s", comment: "c")
                == "[build]\r\nrustc-wrapper = \"/s\"  # c\r\njobs = 8\r\n")
        #expect(CargoConfig.merged("[net]\r\nretry = 3\r\n", key: "rustc-wrapper", value: "/s", comment: "c")
                == "[net]\r\nretry = 3\r\n\r\n[build]\r\nrustc-wrapper = \"/s\"  # c\r\n")
    }

    @Test func cargoRevertFollowUpNamesTheResolvedDir() throws {
        let home = try TempHome()
        let check = CargoBuildCacheCheck()
        try home.write(".cargo/config.toml", "[build]\n\(doctorAddedTargetDir("rel/shared"))\n")
        let relative = try #require(try check.proposedChange(context(home)))
        #expect(relative.followUp.first?.contains("rm -rf '\(home.path)/rel/shared'") == true)
        #expect(relative.followUp.first?.contains("under Caches") == false, "only the well-known dir stays measured")

        // Cargo does not expand `~`: the dir really is named `~`, below the dir containing CARGO_HOME.
        try home.write(".cargo/config.toml", "[build]\n\(doctorAddedTargetDir("~/shared"))\n")
        #expect(try check.proposedChange(context(home))?.followUp.first?.contains("rm -rf '\(home.path)/~/shared'") == true)

        try home.write(".cargo/config.toml", "[build]\n\(doctorAddedTargetDir(home.path + "/.cargo/target-shared"))\n")
        #expect(try check.proposedChange(context(home))?.followUp.first?.contains("under Caches") == true)
    }

    @Test func cargoWarnsWhenTheSharedDirGrowsFast() throws {
        let home = try TempHome()
        let target = home.path + "/shared"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        try home.write(".cargo/config.toml", "[build]\ntarget-dir = \"\(target)\"\n")
        let gb: Int64 = 1_000_000_000
        let now = Date()
        func growth(_ delta: Int64) -> GrowthSource {
            GrowthSource(origin: .cache, name: "cargo-target-shared", kind: nil, bytesThen: 10 * gb, bytesNow: 10 * gb + delta,
                         since: now.addingTimeInterval(-19 * 3_600), until: now)
        }
        func evaluate(_ growth: [String: GrowthSource]) -> CheckResult {
            var withGrowth = context(home)
            withGrowth.cacheGrowth = growth
            return CargoBuildCacheCheck().evaluate(withGrowth)
        }

        #expect(evaluate([:]).status == .info)
        #expect(evaluate([target: growth(5 * gb)]).status == .info, "below the threshold")
        #expect(evaluate([home.path + "/other": growth(30 * gb)]).status == .info, "another dir")
        let fast = evaluate([target: growth(30 * gb)])
        #expect(fast.status == .warning && !fast.isAutoFixable)
        #expect(fast.finding.contains("grew 30") && fast.finding.contains("in 19 h"))
        #expect(fast.details.contains { $0.contains("grew 30") })

        // Measured smaller than before the growth: cleaned since.
        var measured = context(home)
        measured.cacheGrowth = [target: growth(30 * gb)]
        measured.cacheReport = CacheReport(scannedAt: now, durationSeconds: 0, entries: [cacheEntry("cargo-target-shared", path: target, bytes: gb)])
        #expect(CargoBuildCacheCheck().evaluate(measured).status == .info)
    }

    private func cacheEntry(_ id: String, path: String, bytes: Int64) -> CacheEntry {
        CacheEntry(
            id: id, title: id, category: .build, safety: .regenerable, paths: [path], bytes: bytes,
            hardlinkedBytes: 0, files: 1, lastModifiedAt: nil, method: .deleteContents, command: nil, nativeCommand: nil,
            fallback: .deleteContents, note: nil, items: []
        )
    }

    private func historyStore() throws -> (store: HistoryStore, directory: String) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("diskcare-doctor-history-\(UUID().uuidString)").path
        return (try HistoryStore(path: directory + "/history.sqlite"), directory)
    }

    @Test func recentCacheGrowthComesFromCacheScansOfTheLastDay() throws {
        let (store, directory) = try historyStore()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let gb: Int64 = 1_000_000_000
        let now = Date()
        func record(hoursAgo: Double, _ bytes: Int64) throws {
            try store.record(caches: CacheReport(scannedAt: now.addingTimeInterval(-hoursAgo * 3_600), durationSeconds: 0,
                                                 entries: [cacheEntry("cargo-target-shared", path: "/t", bytes: bytes)]))
        }
        #expect(DoctorContext.recentCacheGrowth(nil).isEmpty)
        try record(hoursAgo: 24 * 10, 10 * gb)
        try record(hoursAgo: 1, 150 * gb)
        #expect(DoctorContext.recentCacheGrowth(store, now: now).isEmpty, "ten days of growth is not sudden")
        try record(hoursAgo: 30, 120 * gb)
        let growth = try #require(DoctorContext.recentCacheGrowth(store, now: now)["/t"])
        #expect(growth.name == "cargo-target-shared" && growth.delta == 30 * gb)
        #expect(DoctorContext.recentCacheGrowth(store, now: now.addingTimeInterval(3 * 86_400)).isEmpty, "measured too long ago")
    }

    @Test func recentCacheGrowthMatchesPathsAndSkipsRefills() throws {
        let (store, directory) = try historyStore()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let gb: Int64 = 1_000_000_000
        let now = Date()
        func record(hoursAgo: Double, _ entries: [CacheEntry]) throws {
            try store.record(caches: CacheReport(scannedAt: now.addingTimeInterval(-hoursAgo * 3_600), durationSeconds: 0, entries: entries))
        }
        try record(hoursAgo: 50, [cacheEntry("cargo-target-shared", path: "/t", bytes: 200 * gb)])
        // Cleaned; `-2` measures /a for now.
        try record(hoursAgo: 30, [
            cacheEntry("cargo-target-shared", path: "/t", bytes: 10 * gb), cacheEntry("cargo-target-shared-2", path: "/a", bytes: 5 * gb),
            cacheEntry("cargo-target-shared-3", path: "/c", bytes: 1 * gb),
        ])
        try record(hoursAgo: 1, [
            cacheEntry("cargo-target-shared", path: "/t", bytes: 40 * gb),      // refill after the clean
            cacheEntry("cargo-target-shared-2", path: "/b", bytes: 40 * gb),    // same id, another dir
            cacheEntry("cargo-target-shared-4", path: "/new", bytes: 30 * gb),  // not measured before
            cacheEntry("cargo-target-shared-3", path: "/c", bytes: 31 * gb),
        ])
        let growth = DoctorContext.recentCacheGrowth(store, now: now)
        #expect(Array(growth.keys) == ["/c"])
        #expect(growth["/c"]?.delta == 30 * gb)
    }

    // MARK: Node / system

    @Test func npmProjectsAreDetectedFromLockFiles() throws {
        let home = try TempHome()
        for (dir, lock) in [("npm", "package-lock.json"), ("yarn", "yarn.lock"), ("pnpm", "pnpm-lock.yaml"), ("none", "package.json")] {
            try home.write("\(dir)/\(lock)", "{}")
        }
        try home.write("mixed/package-lock.json", "{}")
        try home.write("mixed/pnpm-lock.yaml", "")
        let report = report(["npm", "yarn", "pnpm", "none", "mixed"].enumerated().map { index, dir in
            ("\(home.path)/\(dir)/node_modules", .nodeModules, Int64(100 - index))
        })
        let projects = NpmToPnpmCheck.projects(in: report)
        #expect(projects.map(\.manager) == ["npm", "yarn"])
        #expect(projects.first?.path == home.path + "/npm")

        let result = NpmToPnpmCheck().evaluate(context(home, report: report))
        #expect(result.status == .info)
        #expect(!result.isAutoFixable)
    }

    @Test func pnpmVersionGate() {
        #expect(PnpmGlobalVirtualStoreCheck.supports(version: "10.12.0"))
        #expect(PnpmGlobalVirtualStoreCheck.supports(version: "11.0.1"))
        #expect(!PnpmGlobalVirtualStoreCheck.supports(version: "10.11.9"))
        #expect(!PnpmGlobalVirtualStoreCheck.supports(version: "9.15.9"))
        #expect(!PnpmGlobalVirtualStoreCheck.supports(version: "garbage"))
    }

    @Test func dockerGCAndSnapshotParsing() {
        let parsed = DockerBuildCacheGCCheck.gcSettings(#"{"builder":{"gc":{"enabled":true,"defaultKeepStorage":"20GB"}}}"#)
        #expect(parsed?.enabled == true && parsed?.keepStorage == "20GB")
        #expect(DockerBuildCacheGCCheck.gcSettings("{}") == nil)
        let output = "Snapshots for disk /:\ncom.apple.TimeMachine.2026-10-27-101010.local\ncom.apple.TimeMachine.2026-10-27-111010.local\n"
        #expect(TimeMachineSnapshotsCheck.snapshotCount(output) == 2)
        #expect(TimeMachineSnapshotsCheck.snapshotCount("Snapshots for disk /:") == 0)
    }

    @Test func dockerGCFixMergesIntoExistingConfig() throws {
        let home = try TempHome()
        try home.write(".orbstack/config/docker.json", #"{"features":{"buildkit":true}}"#)
        let check = DockerBuildCacheGCCheck()
        let result = check.evaluate(context(home))
        #expect(result.isAutoFixable)
        #expect(result.actions.first == .applyFix)
        let applied = try Doctor.apply(check.id, context: context(home))
        #expect(applied?.backupPath != nil)
        let gc = DockerBuildCacheGCCheck.gcSettings(home.read(".orbstack/config/docker.json") ?? "")
        #expect(gc?.enabled == true && gc?.keepStorage == "20GB")
        #expect(home.read(".orbstack/config/docker.json")?.contains("buildkit") == true)
        #expect(check.evaluate(context(home)).status == .ok)
        // Unparseable config is never rewritten.
        try home.write(".orbstack/config/docker.json", "{ not json")
        #expect(try Doctor.proposedChange(for: check.id, context: context(home)) == nil)
    }

    @Test func checksOfferActionsWhenNotOK() throws {
        let home = try TempHome()
        let terraform = TerraformPluginCacheCheck().evaluate(context(home, report: report([("/w/a/.terraform", .terraform, 700_000_000)])))
        #expect(terraform.actions == [.applyFix, .cleanArtifacts(kinds: [.terraform], minimumIdleDays: 7)])
        let failing = DoctorContext(home: home.path, environment: [:], runCommand: { _, _, _ in nil }, measureSizes: false)
        #expect(TimeMachineSnapshotsCheck().evaluate(failing).actions == [.recheck])
        let snapshots = DoctorContext(home: home.path, environment: [:],
                                      runCommand: { _, _, _ in "com.apple.TimeMachine.2026-10-27-101010.local" }, measureSizes: false)
        let thin = TimeMachineSnapshotsCheck().evaluate(snapshots).actions.first
        #expect(thin?.commandLine == "/usr/bin/tmutil thinlocalsnapshots / 999999999999 4")
    }

    @Test func nonFixableChecksRejectApply() throws {
        let home = try TempHome()
        #expect(throws: DoctorError.self) { try Doctor.apply("npm-to-pnpm", context: context(home)) }
        #expect(throws: DoctorError.self) { try Doctor.apply("nope", context: context(home)) }
    }

    @Test func diffShowsOnlyChangedLinesWithContext() {
        let diff = LineDiff.unified(old: "a\nb\nc\nd\ne\nf\n", new: "a\nb\nc\nd\ne\nf\ng\n", path: "x", isNewFile: false)
        #expect(diff == "--- x\n+++ x\n e\n f\n+g")
    }
}
