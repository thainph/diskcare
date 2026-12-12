import Foundation

enum Savings {
    /// Total size of `kind` artifacts minus the `keepCopies` largest, which a shared cache/target still holds.
    static func duplicates(of kind: ArtifactKind, in report: ScanReport?, keepCopies: Int) -> (count: Int, total: Int64, savings: Int64)? {
        guard let report else { return nil }
        let sizes = report.artifacts.filter { $0.kind == kind }.map(\.totals.bytes).sorted(by: >)
        guard !sizes.isEmpty else { return (0, 0, 0) }
        let total = sizes.reduce(0, +)
        let kept = sizes.prefix(keepCopies).reduce(0, +)
        return (sizes.count, total, total - kept)
    }

    static let significant: Int64 = 1_000_000_000

    /// Savings worth reporting; tiny remainders (symlink-only dirs) are noise.
    static func shown(_ bytes: Int64?) -> Int64? {
        bytes.flatMap { $0 >= 1_000_000 ? $0 : nil }
    }
}

/// Terraform downloads every provider (the AWS one is ~0.7 GB) into each working dir's `.terraform`
/// unless a plugin cache is configured; with it, `.terraform` only holds symlinks.
public struct TerraformPluginCacheCheck: DoctorCheck {
    public let id = "terraform-plugin-cache"
    public let title = "Terraform provider plugin cache"
    public var supportsAutoFix: Bool { true }

    public init() {}

    /// `TF_CLI_CONFIG_FILE` (environment, then shell rc files) or `~/.terraformrc`.
    func configPath(_ context: DoctorContext) -> String {
        if let path = context.environment["TF_CLI_CONFIG_FILE"], !path.isEmpty { return TerraformRC.expand(path, home: context.home) }
        if let export = context.shellExports(of: "TF_CLI_CONFIG_FILE").first, !export.value.isEmpty {
            return TerraformRC.expand(export.value, home: context.home)
        }
        return context.home + "/.terraformrc"
    }

    /// Three kept copies approximate the distinct provider sets the cache will still hold.
    public static func estimatedSavings(_ report: ScanReport?) -> Int64? {
        Savings.duplicates(of: .terraform, in: report, keepCopies: 3)?.savings
    }

    public func evaluate(_ context: DoctorContext) -> CheckResult {
        let path = configPath(context)
        let text = context.read(path)
        let fileCache = text.flatMap { TerraformRC.value(of: TerraformRC.cacheDirKey, in: $0) }
        let lockFlag = text.flatMap { TerraformRC.value(of: TerraformRC.lockFileKey, in: $0) }
        let envCache = context.environment["TF_PLUGIN_CACHE_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let shellCache = context.shellExports(of: "TF_PLUGIN_CACHE_DIR")
        let usage = Savings.duplicates(of: .terraform, in: context.report, keepCopies: 3)

        var details: [String] = []
        details.append(text == nil ? "\(path.abbreviatingHome): not found" : "\(path.abbreviatingHome): \(TerraformRC.cacheDirKey) = \(fileCache.map { "\"\($0)\"" } ?? "(unset)")")
        if let envCache { details.append("TF_PLUGIN_CACHE_DIR=\(envCache) (current environment)") }
        for export in shellCache { details.append("TF_PLUGIN_CACHE_DIR=\(export.value) exported in \(export.file.abbreviatingHome)") }
        if let usage, usage.count > 0 {
            details.append("\(usage.count) .terraform dirs use \(ByteFormat.string(usage.total))")
        }
        let reinitHint = "Existing .terraform dirs keep full provider copies until re-initialised: run `terraform init` in active ones, "
            + "delete idle ones with `diskcare clean --kind .terraform --idle-days 7 --apply`."

        var missingKeys: [String] = []
        if fileCache == nil { missingKeys.append("`\(TerraformRC.cacheDirKey) = \"\(TerraformRC.defaultCacheDir)\"`") }
        if lockFlag == nil { missingKeys.append("`\(TerraformRC.lockFileKey) = true`") }
        let fix = "Add \(missingKeys.joined(separator: " and ")) to \(path.abbreviatingHome) "
            + (text == nil ? "(new file). " : "(existing file backed up first). ") + reinitHint
        let savings = Savings.shown(usage?.savings)
        let cleanIdle: [CheckAction] = (usage?.count ?? 0) > 0 ? [.cleanArtifacts(kinds: [.terraform], minimumIdleDays: 7)] : []

        if let fileCache {
            let cacheDir = TerraformRC.expand(fileCache, home: context.home)
            if !context.fileExists(cacheDir) { details.append("cache dir \(cacheDir.abbreviatingHome) does not exist (Terraform ignores a missing cache dir)") }
            if lockFlag == nil {
                return CheckResult(
                    id: id, title: title, status: .info,
                    finding: "Plugin cache is enabled, but \(TerraformRC.lockFileKey) is unset: Terraform ≥ 1.4 re-downloads providers whose checksums are missing from .terraform.lock.hcl.",
                    details: details, estimatedSavingsBytes: savings, fix: fix, isAutoFixable: true, fixTargetPath: path, actions: cleanIdle
                )
            }
            if let savings, savings >= Savings.significant {
                return CheckResult(
                    id: id, title: title, status: .info,
                    finding: "Plugin cache is enabled, but \(ByteFormat.string(savings)) of .terraform dirs still hold their own provider copies.",
                    details: details, estimatedSavingsBytes: savings, fix: reinitHint, isAutoFixable: false, fixTargetPath: path, actions: cleanIdle
                )
            }
            return CheckResult(id: id, title: title, status: .ok, finding: "Plugin cache is enabled in \(path.abbreviatingHome).", details: details, estimatedSavingsBytes: savings)
        }
        if envCache != nil || !shellCache.isEmpty {
            return CheckResult(
                id: id, title: title, status: .info,
                finding: "Plugin cache is only set through TF_PLUGIN_CACHE_DIR; IDEs, GUI apps and wrappers that drop the environment still download providers per directory.",
                details: details, estimatedSavingsBytes: savings, fix: fix, isAutoFixable: true, fixTargetPath: path, actions: cleanIdle
            )
        }
        return CheckResult(
            id: id, title: title, status: .warning,
            finding: "No provider plugin cache configured: every `terraform init` (each worktree, each module) downloads its own provider binaries.",
            details: details, estimatedSavingsBytes: savings, fix: fix, isAutoFixable: true, fixTargetPath: path, actions: cleanIdle
        )
    }

    /// The plugin cache dir in effect (config file first, as Terraform reads it).
    public static func pluginCacheDirectory(home: String, environment: [String: String]) -> String? {
        let check = TerraformPluginCacheCheck()
        let context = DoctorContext(home: home, environment: environment, measureSizes: false)
        if let value = context.read(check.configPath(context)).flatMap({ TerraformRC.value(of: TerraformRC.cacheDirKey, in: $0) }) {
            return TerraformRC.expand(value, home: home)
        }
        return ShellRC.value(of: "TF_PLUGIN_CACHE_DIR", environment: environment, home: home).map { TerraformRC.expand($0, home: home) }
    }

    public func managedLocations(_ context: DoctorContext) -> [String] {
        Self.pluginCacheDirectory(home: context.home, environment: context.environment).map { [$0] } ?? []
    }

    public func proposedChange(_ context: DoctorContext) throws -> ConfigChange? {
        let path = configPath(context)
        let original = context.read(path)
        guard let merged = TerraformRC.merged(original) else { return nil }
        let cacheDir = TerraformRC.expand(
            original.flatMap { TerraformRC.value(of: TerraformRC.cacheDirKey, in: $0) } ?? TerraformRC.defaultCacheDir,
            home: context.home
        )
        return ConfigChange(
            path: path, originalContents: original, newContents: merged, directoriesToCreate: [cacheDir],
            followUp: [
                "Re-run `terraform init` in active working dirs so .terraform links into \(cacheDir.abbreviatingHome).",
                "Delete idle .terraform dirs: `diskcare clean --kind .terraform --idle-days 7 --apply`.",
            ]
        )
    }
}

/// Rust builds: a shared `target-dir` saves compiling dependencies twice but never goes stale (every
/// build touches it), so it grows until the disk is full. sccache shares compiled crates instead,
/// under a size cap, while each project keeps a `target/` that idle-day cleanup can remove.
/// Older versions of this check added a shared `target-dir` themselves: the auto-fix takes that line
/// out again (only lines carrying the doctor's marker; never the user's own setting).
public struct CargoBuildCacheCheck: DoctorCheck {
    public let id = "cargo-build-cache"
    public let title = "Cargo build cache"
    public var supportsAutoFix: Bool { true }

    public init() {}

    /// A shared build dir above this is reported as a warning.
    public static let largeSharedDirBytes: Int64 = 15_000_000_000
    /// A shared build dir that grew more than this within `DoctorContext.recentGrowthWindow` is reported
    /// as a warning: every worktree path rebuilds its crates there and old copies never go away.
    public static let fastGrowthBytes: Int64 = 20_000_000_000

    func cargoHome(_ context: DoctorContext) -> String {
        CargoBuildLocator.cargoHome(home: context.home, environment: context.environment)
    }

    /// `config.toml`, or the legacy extensionless `config` when it exists (Cargo prefers it when both do).
    func configPath(_ context: DoctorContext) -> String {
        let home = cargoHome(context)
        if context.fileExists(home + "/config") { return home + "/config" }
        return home + "/config.toml"
    }

    /// `build.rustc-wrapper` from the config file, else `RUSTC_WRAPPER` (environment or shell rc).
    func rustcWrapper(_ context: DoctorContext) -> String? {
        context.read(configPath(context)).flatMap { CargoConfig.value(of: "build.rustc-wrapper", in: $0) }
            ?? ShellRC.value(of: "RUSTC_WRAPPER", environment: context.environment, home: context.home)
    }

    /// The config file without the build dirs an older diskcare doctor added; nil when it has none.
    func revertedConfig(_ context: DoctorContext) -> (text: String, removedKeys: [String])? {
        context.read(configPath(context)).flatMap(CargoConfig.removingDoctorBuildDirs)
    }

    /// The cache entry measuring `location` (`cargo-target-shared`), from the cache report, else the catalog.
    func cacheEntryID(for location: CargoBuildLocation, _ context: DoctorContext) -> String? {
        if let entry = context.cacheReport?.entries.first(where: { $0.paths.contains(location.path) }) { return entry.id }
        let roots = context.report.map { $0.roots + $0.workspaces.map(\.path) } ?? [context.home]
        return CacheCatalog.cargoBuild(home: context.home, environment: context.environment, scanRoots: roots)
            .first { $0.paths.contains(location.path) }?.id
    }

    func sccache(_ context: DoctorContext) -> String? {
        ProcessRunner.locate("sccache", environment: context.environment, home: context.home)
    }

    /// Where sccache keeps its cache (`SCCACHE_DIR`, else the macOS default).
    public static func sccacheDirectory(home: String, environment: [String: String]) -> String {
        ShellRC.value(of: "SCCACHE_DIR", environment: environment, home: home) ?? home + "/Library/Caches/Mozilla.sccache"
    }

    public func managedLocations(_ context: DoctorContext) -> [String] {
        guard rustcWrapper(context)?.hasSuffix("sccache") == true else { return [] }
        return [Self.sccacheDirectory(home: context.home, environment: context.environment)]
    }

    /// Kept for the Overview: roughly what per-project target dirs duplicate.
    public static func estimatedSavings(_ report: ScanReport?) -> Int64? {
        Savings.duplicates(of: .cargoTarget, in: report, keepCopies: 1)?.savings
    }

    public func evaluate(_ context: DoctorContext) -> CheckResult {
        let path = configPath(context)
        let wrapper = rustcWrapper(context)
        let located = CargoBuildLocator.locate(home: context.home, environment: context.environment, scanRoots: context.report?.roots ?? [])
            .filter { context.fileExists($0.path) }
        // A leftover dir no config uses is a cache matter only (measured and cleaned under Caches).
        let shared = located.filter { !$0.isLeftover }
        let usage = Savings.duplicates(of: .cargoTarget, in: context.report, keepCopies: 1)

        var details: [String] = []
        details.append("\(path.abbreviatingHome): build.rustc-wrapper = \(wrapper.map { "\"\($0)\"" } ?? "(unset)")")
        if let usage, usage.count > 0 { details.append("\(usage.count) per-project target dirs use \(ByteFormat.string(usage.total))") }
        var largest: (location: CargoBuildLocation, bytes: Int64)?
        var fastest: (location: CargoBuildLocation, growth: GrowthSource)?
        for location in shared {
            // A shared dir can hold hundreds of GB: reuse the cache scan, measure only when there is none.
            let measured = context.cacheReport?.entries.first { $0.paths.contains(location.path) }?.bytes
            let bytes = measured ?? (context.measureSizes
                ? FileSystemScanner.scan(ScanOptions(roots: [location.path], priority: .background)).stats.bytes : nil)
            details.append("shared build dir \(location.path.abbreviatingHome) (\(location.source))" + (bytes.map { ": \(ByteFormat.string($0))" } ?? ""))
            if let bytes, bytes > (largest?.bytes ?? -1) { largest = (location, bytes) }
            // A dir now smaller than before the growth was cleaned since.
            if let growth = context.cacheGrowth[location.path], bytes.map({ $0 >= growth.bytesThen }) ?? true {
                details.append("\(location.path.abbreviatingHome) grew \(ByteFormat.string(growth.delta)) in \(Self.duration(growth))")
                if growth.delta > (fastest?.growth.delta ?? 0) { fastest = (location, growth) }
            }
        }
        // Also without the dir on disk: the next build would create it again.
        for leftover in located where leftover.isLeftover {
            details.append("\(leftover.path.abbreviatingHome) is left over (no Cargo config uses it): clean its profiles under Caches "
                + "(`diskcare caches clean '\(cacheEntryID(for: leftover, context) ?? "cargo-target-shared")/debug' --apply`) or delete it")
        }
        let reverted = revertedConfig(context)
        if let reverted {
            details.append("\(path.abbreviatingHome): \(reverted.removedKeys.joined(separator: ", ")) was added by an older diskcare doctor")
        }

        let sccache = self.sccache(context)
        let usesSccache = wrapper?.hasSuffix("sccache") == true
        let installHint = sccache == nil ? "Install it (`brew install sccache`), then run `diskcare doctor --fix \(id)`. " : ""
        let fix = usesSccache ? nil
            : "Use sccache: \(installHint)It adds `[build] rustc-wrapper = \"\(sccache ?? "/opt/homebrew/bin/sccache")\"` to \(path.abbreviatingHome) "
                + "(file backed up first). Compiled crates are shared between projects and worktrees with a 10 GB cap (`SCCACHE_CACHE_SIZE`)."
        let canFix = !usesSccache && sccache != nil && wrapper == nil
        let cleanTargets: [CheckAction] = (usage?.count ?? 0) > 0 ? [.cleanArtifacts(kinds: [.cargoTarget], minimumIdleDays: 14)] : []
        var install: [CheckAction] = []
        if sccache == nil, wrapper == nil {
            if let brew = ProcessRunner.locate("brew", environment: context.environment, home: context.home) {
                install = [.run(id: "install-sccache", title: "Install sccache", executable: brew, arguments: ["install", "sccache"])]
            } else {
                install = [.open(id: "sccache-website", title: "sccache website", target: "https://github.com/mozilla/sccache")]
            }
        }

        if !shared.isEmpty || reverted != nil {
            let primary = largest?.location ?? shared.first
            let entryID = primary.flatMap { cacheEntryID(for: $0, context) } ?? "cargo-target-shared"
            let stale = "A shared build dir never goes stale: every build touches it, so idle-day cleanup never applies and it grows until the disk is full. "
            let fix: String
            if let reverted {
                let sccacheStep = wrapper != nil ? ""
                    : sccache != nil ? " and sets sccache as `rustc-wrapper`"
                    : " (after `brew install sccache` it also sets sccache as `rustc-wrapper`)"
                fix = stale + "`diskcare doctor --fix \(id)` removes the \(reverted.removedKeys.joined(separator: "/")) line an older diskcare doctor added "
                    + "to \(path.abbreviatingHome) (file backed up first)\(sccacheStep). Then delete the shared dir once no build runs; "
                    + "projects build into their own target/ again."
            } else {
                fix = stale + "Remove the setting (\(shared.map(\.source).joined(separator: ", "))) and use sccache instead"
                    + (usesSccache ? "" : " (`diskcare doctor --fix \(id)` adds it as `rustc-wrapper`\(sccache == nil ? " after `brew install sccache`" : ""))")
                    + ". Until then, clean what it accumulates: stale build artifacts (`diskcare caches clean '\(entryID)/<profile>/stale' --apply`, "
                    + "profile e.g. debug) and incremental/ dirs (`diskcare caches clean '\(entryID)/debug/incremental' --apply`)."
            }
            let reveal: [CheckAction] = primary.map { [.open(id: "reveal-shared-target", title: "Show shared build dir", target: $0.path)] } ?? []
            let finding: String
            if let fastest, fastest.growth.delta > Self.fastGrowthBytes {
                finding = "Shared build dir \(fastest.location.path.abbreviatingHome) grew \(ByteFormat.string(fastest.growth.delta)) "
                    + "in \(Self.duration(fastest.growth)) (now \(ByteFormat.string(fastest.growth.bytesNow)))."
            } else if let largest, largest.bytes > Self.largeSharedDirBytes {
                finding = "Shared build dir \(largest.location.path.abbreviatingHome) holds \(ByteFormat.string(largest.bytes))."
            } else if reverted != nil {
                finding = "An older diskcare doctor configured a shared Cargo build dir in \(path.abbreviatingHome); it is no longer recommended."
            } else {
                return CheckResult(id: id, title: title, status: .info, finding: "A shared Cargo build dir is configured.",
                                   details: details, fix: fix, isAutoFixable: false, fixTargetPath: path, actions: reveal)
            }
            return CheckResult(
                id: id, title: title, status: .warning, finding: finding,
                details: details, fix: fix, isAutoFixable: reverted != nil, fixTargetPath: path,
                actions: reveal + [.open(id: "open-cargo-config", title: "Open Cargo config", target: path)] + (reverted != nil ? install : [])
            )
        }
        if usesSccache {
            return CheckResult(id: id, title: title, status: .ok, finding: "sccache shares compiled crates with a size cap.", details: details)
        }
        return CheckResult(
            id: id, title: title, status: .info,
            finding: "Each Rust project and worktree compiles its dependencies into its own target/ (cleaned by `diskcare clean --kind cargo-target`).",
            details: details, estimatedSavingsBytes: nil, fix: fix, isAutoFixable: canFix, fixTargetPath: path,
            actions: install + cleanTargets
        )
    }

    /// Removes a shared build dir an older doctor added and/or sets sccache as `rustc-wrapper`, in one edit.
    public func proposedChange(_ context: DoctorContext) throws -> ConfigChange? {
        let path = configPath(context)
        let original = context.read(path)
        var text = original ?? ""
        var followUp: [String] = []
        // The wrapper goes in first so that it keeps an existing `[build]` table in place.
        if rustcWrapper(context) == nil, let sccache = sccache(context),
           let merged = CargoConfig.merged(original, key: "rustc-wrapper", value: sccache,
                                           comment: "shared compiler cache with a size cap \(CargoConfig.doctorMarker)") {
            text = merged
        }
        if let reverted = CargoConfig.removingDoctorBuildDirs(text) {
            let dirs = reverted.removedKeys.compactMap { key in CargoConfig.value(of: key, in: text).flatMap { resolvedBuildDir(key: key, value: $0, context) } }
            text = reverted.text
            // Only the well-known dir stays measured under Caches once no config points to it.
            let leftover = ScanOptions.normalize(cargoHome(context) + "/" + CargoBuildLocator.leftoverSharedTarget)
            followUp += dirs.map { dir in
                "Delete the old shared build dir once no cargo build runs: `rm -rf '\(dir)'`"
                    + (dir == leftover ? " (or clean its profiles under Caches)." : ".")
            }
        }
        guard text != (original ?? "") else { return nil }
        followUp.append("Per-project target dirs of idle projects can go: `diskcare clean --kind cargo-target --idle-days 14` (review the plan first).")
        return ConfigChange(path: path, originalContents: original, newContents: text, followUp: followUp)
    }

    /// The absolute dir a `$CARGO_HOME` config value points to, as Cargo resolves it: relative to the
    /// directory containing `CARGO_HOME` (`~` is not expanded, so `~/x` is relative too). nil for a
    /// `build-dir` template that names no single dir.
    func resolvedBuildDir(key: String, value: String, _ context: DoctorContext) -> String? {
        let home = cargoHome(context)
        let base = (home as NSString).deletingLastPathComponent
        if key == "build.build-dir" {
            return CargoBuildLocator.buildDir(value.hasPrefix("~") ? "./" + value : value, source: "", base: base, cargoHome: home)?.path
        }
        return CargoBuildLocator.resolve(value.hasPrefix("~") ? "./" + value : value, base: base)
    }

    /// "19 h", "2 d": the span a growth measurement covers.
    static func duration(_ growth: GrowthSource) -> String {
        let hours = max(1, Int((growth.until.timeIntervalSince(growth.since) / 3_600).rounded()))
        return hours < 48 ? "\(hours) h" : "\(hours / 24) d"
    }
}
