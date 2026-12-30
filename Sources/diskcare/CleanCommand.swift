import ArgumentParser
import DiskCareCore
import Foundation

struct Clean: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Delete regenerable artifacts of idle projects (dry run unless --apply).",
        discussion: """
        Examples:
          diskcare clean ~/Workspace                         # preview what would be cleaned
          diskcare clean ~/Workspace --kind .terraform --idle-days 7 --apply
          diskcare clean ~/Workspace --remove-merged-worktrees --apply
          diskcare clean ~/Workspace --stale-worktree-artifacts --apply   # build folders of stale worktrees only
          diskcare clean --smart                             # everything safe enough, in one plan (like the app's Smart Clean)
          diskcare clean --smart --ignore ~/Workspace/keep-me  # never touch this project
        """
    )

    @OptionGroup var scan: ScanArguments

    @Option(name: .long, help: "Only these artifact kinds (repeatable): \(ArtifactKind.allCases.filter(\.isRegenerable).map(\.rawValue).joined(separator: ", ")).")
    var kind: [String] = []

    @Option(name: .long, help: "Minimum days since last activity of the owning workspace/project.")
    var idleDays: Int = 30

    @Option(name: .long, help: "Skip artifacts smaller than this.")
    var minSize: String = "10MB"

    @Flag(name: .long, help: "Also clean workspaces with uncommitted changes.")
    var includeDirty = false

    @Flag(name: .long, help: "Only clean workspaces already merged into main/master/develop.")
    var mergedOnly = false

    @Flag(name: .long, help: "Remove whole linked worktrees that are clean, merged and idle (branch is kept).")
    var removeMergedWorktrees = false

    @Flag(name: .long, help: ArgumentHelp(
        "Only build folders inside stale linked worktrees (anywhere, also outside the scanned folders): code, branch and uncommitted changes stay.",
        discussion: "Stale: directory missing, idle for --idle-days, or merged / squash-merged / upstream gone. See `diskcare worktrees`."
    ))
    var staleWorktreeArtifacts = false

    @Flag(name: .long, help: ArgumentHelp(
        "Smart Clean: Safe caches, Docker build cache and unused images (never containers or volumes), idle build folders, and with --remove-merged-worktrees clean merged worktrees.",
        discussion: """
        Uses --idle-days, --min-size, --exclude and --ignore; --kind, --include-dirty and --merged-only do not apply. \
        Also leaves out the folders excluded and the projects ignored in the DiskCare app (its settings), unless --no-app-settings.
        """
    ))
    var smart = false

    @Option(name: .long, help: ArgumentHelp(
        "With --smart: a project never to clean (repeatable), like ignoring it in the app.",
        discussion: "A worktree is not removed when an ignored project or excluded folder lies inside it."
    ))
    var ignore: [String] = []

    @Flag(name: .long, help: "With --smart: do not read the DiskCare app's excluded folders and ignored projects.")
    var noAppSettings = false

    @Flag(name: .long, help: "Move to Trash instead of deleting (space is freed only when Trash is emptied).")
    var trash = false

    @Flag(name: .long, help: "Actually clean. Without it, only the plan is printed.")
    var apply = false

    @Flag(name: [.short, .long], help: "Do not ask for confirmation.")
    var yes = false

    @Flag(name: .long, help: "Print the plan (and outcomes) as JSON.")
    var json = false

    func validate() throws {
        if apply { try refuseInMeasurementRun() }
        if smart && (staleWorktreeArtifacts || includeDirty || mergedOnly || !kind.isEmpty) {
            throw ValidationError("--smart cannot be combined with --stale-worktree-artifacts, --include-dirty, --merged-only or --kind.")
        }
    }

    func run() throws {
        if smart { return try runSmart() }
        let kinds = try kind.isEmpty ? nil : Set(kind.map { name in
            guard let kind = ArtifactKind(rawValue: name), kind.isRegenerable else {
                throw ValidationError("Unknown or non-regenerable kind: \(name)")
            }
            return kind
        })
        let criteria = CleanupCriteria(
            kinds: kinds, minimumIdleDays: idleDays, minimumBytes: try parseSize(minSize),
            includeDirty: includeDirty, mergedOnly: mergedOnly, removeMergedWorktrees: removeMergedWorktrees
        )

        let options = scan.options
        var report = DiskAnalyzer.analyze(options)
        let plan: [CleanupCandidate]
        if staleWorktreeArtifacts {
            report = scan.discoverWorktrees(report)
            plan = WorktreeCleanup.staleArtifactCandidates(report, idleDays: idleDays)
                .filter { kinds?.contains($0.kind ?? .gitMetadata) ?? true }
        } else {
            plan = CleanupPlanner.plan(report, criteria: criteria)
        }

        if json && !apply {
            try printJSON(plan)
            return
        }
        printPlan(plan)
        guard apply, !plan.isEmpty else {
            if !plan.isEmpty { print("\nDry run. Re-run with --apply to clean.") }
            return
        }
        guard yes || confirm(plan) else {
            print("Aborted.")
            return
        }

        let volume = options.roots.first ?? NSHomeDirectory()
        let freeBefore = Cleaner.availableCapacity(at: volume)
        let outcomes = Cleaner.execute(plan, roots: report.cleanupRoots, mode: trash ? .trash : .delete)
        let freeAfter = Cleaner.availableCapacity(at: volume)

        if json {
            try printJSON(outcomes)
            return
        }
        let failed = outcomes.filter { !$0.succeeded }
        let cleaned = outcomes.filter(\.succeeded).reduce(Int64(0)) { $0 + $1.candidate.bytes }
        print("\nCleaned \(outcomes.count - failed.count)/\(outcomes.count) items, ~\(ByteFormat.string(cleaned)).")
        if let freeBefore, let freeAfter {
            print("Free space: \(ByteFormat.string(freeBefore)) → \(ByteFormat.string(freeAfter))\(trash ? " (empty the Trash to reclaim)" : "")")
        }
        for outcome in failed {
            print("  failed: \(outcome.candidate.path.abbreviatingHome): \(outcome.error ?? "unknown error")")
        }
        if !failed.isEmpty { throw ExitCode(1) }
    }

    private func printPlan(_ plan: [CleanupCandidate]) {
        guard !plan.isEmpty else {
            print("Nothing to clean with the current criteria (idle ≥ \(idleDays)d).")
            return
        }
        let total = plan.reduce(Int64(0)) { $0 + $1.bytes }
        let linked = plan.reduce(Int64(0)) { $0 + $1.hardlinkedBytes }
        print("Cleanup plan: \(plan.count) items, \(ByteFormat.string(total))"
            + (linked > 0 ? " (incl. \(ByteFormat.string(linked)) hard-linked, may not be freed)" : ""))
        table(
            headers: ["SIZE", "ACTION", "KIND", "WHY", "PATH"],
            rows: plan.map {
                [
                    ByteFormat.string($0.bytes),
                    actionLabel($0.action),
                    $0.kind?.rawValue ?? "-",
                    $0.reason,
                    $0.path.abbreviatingHome,
                ]
            },
            rightAligned: [0]
        )
    }

    private func actionLabel(_ action: CleanupAction) -> String {
        switch action {
        case .removeWorktree: "rm worktree"
        case .pruneWorktrees: "prune"
        case .deleteArtifact: trash ? "trash" : "delete"
        }
    }

    private func confirm(_ plan: [CleanupCandidate]) -> Bool {
        let total = plan.reduce(Int64(0)) { $0 + $1.bytes }
        print("\n\(trash ? "Move to Trash" : "Permanently delete") \(plan.count) items (\(ByteFormat.string(total)))? [y/N] ", terminator: "")
        guard let answer = readLine()?.lowercased() else { return false }
        return answer == "y" || answer == "yes"
    }

    // MARK: Smart Clean

    private func runSmart() throws {
        let options = scan.options
        let report = scan.discoverWorktrees(DiskAnalyzer.analyze(options))
        let roots = report.roots + report.workspaces.map(\.path)
        var cacheOptions = CacheScanner.Options(definitions: CacheCatalog.definitions(scanRoots: roots))
        cacheOptions.scanRoots = roots
        let caches = CacheScanner.scan(cacheOptions)
        let docker = DockerScanner.scan()
        // The app's exclusions too, so the CLI never cleans what the app leaves alone.
        let app = noAppSettings ? AppExclusions() : AppExclusions.read()
        let criteria = SmartCleanCriteria(
            idleDays: idleDays, minimumBytes: try parseSize(minSize), removeMergedWorktrees: removeMergedWorktrees,
            ignoredProjects: app.ignoredProjects.union(ignore.map(ScanOptions.normalize)),
            excludedFolders: (scan.exclude + app.excludedFolders).map(ScanOptions.normalize)
        )
        if !app.excludedFolders.isEmpty || !app.ignoredProjects.isEmpty {
            print("Using the app's exclusions: \(app.excludedFolders.count) excluded folders, \(app.ignoredProjects.count) ignored projects.")
        }
        let plan = SmartCleanPlanner.plan(report: report, caches: caches, docker: docker, criteria: criteria)

        printSmartPlan(plan)
        guard apply, !plan.isEmpty else {
            if !plan.isEmpty { print("\nDry run. Re-run with --apply to clean.") }
            return
        }
        guard yes || confirmSmart(plan) else {
            print("Aborted.")
            return
        }
        let mode: CleanupMode = trash ? .trash : .delete
        let volume = options.roots.first ?? NSHomeDirectory()
        let freeBefore = Cleaner.availableCapacity(at: volume)
        var failures: [String] = []
        if let dockerPlan = plan.docker, let socket = docker.socketPath {
            failures += DockerCleaner(socketPath: socket).execute(dockerPlan).filter { !$0.succeeded }
                .map { "\($0.item.label): \($0.error ?? "unknown error")" }
        }
        failures += Cleaner.execute(plan.projectCandidates, roots: report.cleanupRoots, mode: mode).filter { !$0.succeeded }
            .map { "\($0.candidate.path.abbreviatingHome): \($0.error ?? "unknown error")" }
        failures += CacheCleaner.clean(plan.cacheTargets, mode: mode).outcomes.filter { !$0.succeeded }
            .map { "\($0.target.title): \($0.error ?? "unknown error")" }
        let freeAfter = Cleaner.availableCapacity(at: volume)
        print("\nSmart Clean done\(failures.isEmpty ? "" : " with \(failures.count) failures").")
        if let freeBefore, let freeAfter {
            print("Free space: \(ByteFormat.string(freeBefore)) → \(ByteFormat.string(freeAfter))\(trash ? " (empty the Trash to reclaim)" : "")")
        }
        for failure in failures { print("  failed: \(failure)") }
        if !failures.isEmpty { throw ExitCode(1) }
    }

    private func printSmartPlan(_ plan: SmartCleanPlan) {
        guard !plan.isEmpty else {
            print("Nothing safe to clean (idle ≥ \(idleDays)d).")
            return
        }
        print("Smart Clean: \(ByteFormat.string(plan.bytes))")
        var rows: [[String]] = []
        func section(_ title: String, _ bytes: Int64, _ items: [[String]]) {
            guard !items.isEmpty else { return }
            rows.append(["", "\(title) (\(items.count))", ByteFormat.string(bytes)])
            rows += items
        }
        section("Worktrees", plan.worktreeBytes, (plan.worktrees?.candidates ?? []).map {
            ["rm worktree", $0.path.abbreviatingHome, ByteFormat.string($0.bytes)]
        })
        section("Build folders", plan.buildBytes, plan.buildFolders.map {
            [actionLabel($0.action), $0.path.abbreviatingHome, ByteFormat.string($0.bytes)]
        })
        section("Caches", plan.cacheBytes, plan.cacheTargets.map { ["cache", $0.title, ByteFormat.string($0.bytes)] })
        section("Docker", plan.dockerBytes, (plan.docker?.items ?? []).map {
            [$0.action.rawValue, $0.label, $0.estimatedBytes.map(ByteFormat.string) ?? "-"]
        })
        table(headers: ["ACTION", "WHAT", "SIZE"], rows: rows, rightAligned: [2])
    }

    private func confirmSmart(_ plan: SmartCleanPlan) -> Bool {
        print("\nClean \(ByteFormat.string(plan.bytes)) (\(trash ? "build folders and caches to the Trash" : "permanently")"
            + "\(plan.worktrees == nil ? "" : ", worktrees with git worktree remove")? [y/N] ", terminator: "")
        guard let answer = readLine()?.lowercased() else { return false }
        return answer == "y" || answer == "yes"
    }
}
