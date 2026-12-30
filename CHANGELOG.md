# Changelog

All notable changes to DiskCare are documented here. Versions follow [Semantic Versioning](https://semver.org).

## [Unreleased]

### Added
- **Smart Clean** replaces Quick clean on the Overview and in the menu: one review of everything safe enough
  by the existing rules, grouped by source with subtotals: Safe caches, the Docker build cache and unused
  images (never containers or volumes, not even anonymous ones), build folders of projects idle for the
  stale setting without uncommitted changes, and, with the new Settings toggle, clean, merged, unlocked
  worktrees (`git worktree remove`, never `--force`). "Safe caches only" stays as a link next to it.
  A worktree is never removed when an excluded folder or ignored project lies inside it. A Smart Clean
  review open while a scan finishes is rebuilt from the new results; other reviews ask to be reopened.
  CLI: `diskcare clean --smart` (dry run unless `--apply`), which also honours the app's excluded folders
  and ignored projects (`--no-app-settings` to skip) and takes `--ignore <path>`.
- **Auto-clean Safe items** (Settings › Cleanup, off by default): after a scheduled scan, Safe caches and the
  Docker build cache are cleaned without a review when they add up to 500 MB or more, at most once a day,
  following Move to Trash, with a notification of the result (a failure when nothing could be cleaned;
  the Docker build cache only counts when Docker can be reached).
- Low and critical space alerts say how much Smart Clean would free; clicking one opens its review.
- **One activity bar for every long action.** Cleanups, auto-clean, doctor commands (Install sccache,
  Upgrade pnpm, Docker build-cache trim…) and config fixes report at the bottom of the window: running
  actions with progress (cleanup counter and Stop; commands with their latest output line), then up to three
  notices, newest on top, two when a selection bar is shown. Successes hide after 6 seconds; errors, warnings
  and notices with a next step stay until dismissed. **Details** opens the full failure list or command
  output. The Overview and the menu show the same activity in one line; auto-clean results appear there as
  "Auto-clean" besides their notification.
- After **Install sccache** succeeds, its notice offers **Turn on for Cargo**, which opens the config fix.

### Changed
- Review sheets fit the window: the title and buttons always show, warnings and the list scroll between
  them, named Docker volumes are summed up in one red warning with a foldable list, and long names are cut
  instead of widening the sheet. Lists of thousands of items scroll smoothly.
- Doctor fixes and commands are confirmed in a sheet with the scrollable diff or command line instead of a
  system dialog; their outcome goes to the activity bar instead of a banner at the top of the window.
- A refused cleanup (DiskCare running from a folder where deleting is turned off) shows an error notice.
- Builds without Xcode: with only the Command Line Tools selected, `scripts/bundle-app.sh` uses the newest
  installed SDK whose SwiftUI needs no macro plugin (`scripts/swiftui-sdk.sh`); README, Build from source,
  has the `swift build` / `swift test` commands for such Macs.

## [0.4.0] - 2026-12-12

Stops a shared Cargo target dir from filling the disk again (225 GB, mostly `debug/deps`, left by a
`target-dir` an old `doctor --fix` had added).

### Added
- **Unused Cargo artifacts** per profile of a shared build dir (`cargo-target-shared/<profile>/stale`, also
  `<triple>/<profile>` and build-dir hash levels): like `cargo sweep --time 7`, crate units (`.fingerprint`,
  `deps`, `build`, `examples` grouped by crate hash) not read or rebuilt for 7 days are removed whole,
  fingerprint first, under Cargo's lock (refused without one). APFS stops updating access times after the
  first read, so each scan "arms" units (access time set just below the modification time, contents and
  mtime untouched) and only a unit armed 7+ days ago and not read since counts as unused: nothing is
  offered during a profile's first 7 days. Recommended and preselected like `incremental`; whole-profile
  parts stay manual. Arm times are saved (merged under a file lock) before any access time is touched and
  also encoded in the access time, so any mismatch counts as used; only the profile's own `.cargo-lock` counts.
- `~/.cargo/target-shared` left behind with no config pointing to it is still listed under Caches, marked
  unused; a profile is recommended only when nothing was written to it for 14 days (something outside the
  configs DiskCare reads, e.g. an IDE or direnv, may still build into it).
- Doctor warns when a shared Cargo build dir grew more than 20 GB within about a day, matched by path in
  the history (schema v6), besides the 15 GB size warning; a refill after a recent clean is not flagged.

### Changed
- `diskcare doctor --fix cargo-build-cache` removes a `build.target-dir` / `build-dir` line marked
  `(added by diskcare doctor)` (backup and diff first), together with sccache as `rustc-wrapper` when it is
  installed. A target dir you set yourself and `CARGO_TARGET_DIR` are never edited.
- Cargo config edits handle CRLF files (no second `[build]` table when adding `rustc-wrapper`).

### Fixed
- Two clean targets sharing one `.cargo-lock` (e.g. `incremental` and `stale`) no longer refuse each other
  when cleaned together.

## [0.3.1] - 2026-12-07

Cargo targets shared with other build tools can be cleaned, the space breakdown adds up, and a tidier interface.

### Added
- A shared Cargo target dir whose profile holds folders Cargo does not create (e.g. Tauri sidecars) is no
  longer blocked as a whole: its `deps/`, `build/`, `.fingerprint/` and `examples/` are offered as separate
  items, each checked to hold only Cargo output and cleaned under the profile's lock. They cost a full
  rebuild, so they are picked one by one and never ticked by any "Select all" or quick clean.

### Changed
- One consistent set of components, wording and colors across the app; scan progress appears only in the
  header and cleanup status only in the bottom bar.
- Projects page: "Remove worktrees + builds" appears only when worktrees are picked, the selection count
  lives in the bottom bar, and the map and cards label sizes the same way.
- Anonymous Docker volumes are shown as "Anonymous volume <short id>" instead of their 64-character id.

### Fixed
- Space breakdown: what was explored outside projects survives a relaunch, and cleaning worktrees checked
  out outside the scan scope no longer inflates "Everything else".
- The popover could open taller than its content, leaving see-through gaps above and below it.
- Duplicate scan step numbers and the last-scan time shown in the sidebar.

## [0.3.0] - 2026-11-30

Lighter on an always-on Mac, sturdier when the disk is nearly full, and faster to pick many things at once.

### Added
- **Pick many at once**: a repository's worktrees are grouped with filter chips (merged, stale, removable),
  "Select quickly" picks every merged/stale/removable worktree, every card has a select-all checkbox (build
  cards and "Outside repositories" too), "Select by kind" picks every `node_modules`, `.next`, `target`… on
  the page, and every page with checkboxes has Select all (⌘A) and Esc to clear.
- Removing picked worktrees and cleaning their builds is planned as one action from a two-button selection bar.
- Rows are selected by clicking anywhere on them.
- Dock icon while a DiskCare window is open; menu bar only otherwise.
- `scripts/measure-resources.sh`: footprint, CPU, wakeups and energy per app state, plus a scan benchmark
  (`DISKCARE_BENCH=1`). Runs with `DISKCARE_SUPPORT_DIR` are measurement-only and never delete anything.
- Structured logging under the `dev.diskcare` subsystem (scans, cleanups, alerts, errors).

### Changed
- **Redesigned window ("Aurora Glass")** with one navigation level that mirrors the space bar (Overview,
  Projects, Caches, Docker, Everything else); the Overview shows a map of what can be cleaned. Animations run
  only while the window is visible and the app is active; the popover never animates. The sidebar shows the
  app icon.
- **Much less background work**: file watching covers project folders instead of the whole home folder
  (new projects anywhere are still found), dropped file events no longer re-measure every artifact, timers
  are coalesced, scheduled scans wait while on battery or in Low Power Mode (free-space checks and alerts
  never do), and "Everything else" is explored when its page is opened instead of in the background.
- **Less memory when hidden**: closing a window, or hiding the popover, drops its content; window effects
  keep a small bitmap cache that is emptied with the last window.
- Docker named volumes are deleted directly (after review) instead of being backed up first.

### Fixed
- Atomic writes and recovery for the scan cache, history database, squash-merge cache and deletion log:
  a corrupt or unreadable file is set aside (never deleted) instead of crashing, and a full disk no longer
  loses the last results. The deletion log is locked across the app and the CLI.
- History keeps its WAL small (checkpoint after scans) and compacts at most once a week, on power only.
- Read-only git and helper commands time out; `git worktree remove` is never killed half-way.
- Several crash risks in the Docker HTTP parser and elsewhere; picked worktrees that disappeared are
  forgotten instead of counted as blocked.
- Running the app binary as the CLI (`Contents/MacOS/diskcare` on a case-insensitive disk) exits with a hint
  instead of starting a second menu bar app.

## [0.2.0] - 2026-11-28

Fixes the root causes of a disk that filled up unnoticed (a 141 GB shared Cargo target dir that
`doctor --fix` had set up and nothing measured), and a redesigned, bilingual app.

### Added
- **Shared Cargo build dirs** (`build.target-dir`, `build.build-dir`, `CARGO_TARGET_DIR`, also from shell rc
  files and `.cargo/config.toml` above scan roots) are measured under Caches. Only their `incremental/`
  dirs are preselected; whole profiles are manual, a running build (Cargo's lock) or binary blocks them.
- Configured Terraform plugin cache, pnpm `store-dir` and sccache locations are measured; a configured
  location is only cleaned when it looks like the tool's own cache.
- Terraform plugin cache: old provider versions are suggested only when no scanned project uses them.
- Deletion audit log (`~/Library/Application Support/DiskCare/deletions.jsonl`); leftovers of an
  interrupted delete are listed and finished.
- **Where is the rest?** (Insights) and `diskcare explain`: large folders outside projects and caches,
  `/Applications` and Homebrew sizes, local snapshots and what stays unaccounted for. Runs by itself
  when free space drops by 10 GB / 2% that the scans do not explain. Report only.
- **App data**: big folders in `~/Library/Application Support` (chat apps, AI apps…), report only.
  Privacy-protected folders are never read.
- Low-space alerts at `max(50 GB, 15%)` and critical at 8%, checked every 15 minutes without scanning,
  with a "full in N days" forecast and the fastest-growing sources. Free space now matches `df`
  (purgeable space shown separately).
- First-run welcome with "Launch at login" on by default, catch-up scans after wake, and the age of the
  last full scan (yellow after 2 days, red after 7); `diskcare doctor` reports a stale last scan.
- **Redesigned app (Liquid Glass on macOS 26)**: four sections — Overview, Clean up, Insights,
  Prevention. The Overview answers "how much is free and is it fine" with one "Clean X safely" action;
  Clean up lists projects, caches and Docker in one place grouped by safety (Safe, Needs re-download
  or rebuild, Report only) with one review sheet; Insights shows the 30-day free-space chart, what grew
  fastest and where the rest of the disk is.
- **English and Vietnamese** interface (Settings › Language; follows macOS by default).
- `scripts/make-local-signing-identity.sh`: local builds signed with one identity keep macOS
  permissions such as Full Disk Access across rebuilds.

### Changed
- Doctor: `cargo-build-cache` replaces `cargo-shared-target`. It no longer recommends a shared
  target dir (it never goes stale and filled a 460 GB disk); it suggests sccache and warns when a
  shared dir exceeds 15 GB.
- Deletion safety: paths are compared by inode (firmlinks, `/tmp` vs `/private/tmp`, letter case),
  unnormalized paths are refused, the checked directory must still be the one deleted, and personal
  folders are protected. Old versions/stale projects are suggested but no longer preselected.
- Cleaning more than 20 GB, or anything that must be rebuilt, needs an explicit acknowledgement in the
  review sheet. Project suggestions are no longer preselected.
- CI and releases build on macOS 26 runners (SDK 26).

## [0.1.1] - 2026-10-27

### Added
- App icon (disk gauge with a sparkle), rendered from code by `scripts/make-icon.swift`.

## [0.1.0] - 2026-10-27

First public preview for macOS 15+ on Apple silicon.

### Added
- **Menu bar app** with a glanceable popover (free space, how much can be freed and where) and a
  main window: Overview, Projects, Caches, Docker, Growth and Prevention pages.
- **Project build files**: finds `node_modules`, `.terraform`, Rust `target`, Python venvs,
  `.next`/`.nuxt`, `dist`/`build`, Gradle, Pods, DerivedData… in idle projects and git worktrees,
  using git state (last commit/checkout, uncommitted changes, merged branches) to decide what is safe.
- **Developer caches**: ~45 known cache locations (pnpm/npm/uv/pip/Homebrew/Go/Cargo, Playwright and
  Puppeteer browsers, Xcode DerivedData and device support…), using each tool's own cleanup command
  when installed. User data such as local AI models is reported but never cleaned.
- **Docker**: usage report through the Engine API (OrbStack, Docker Desktop), removal of unused images,
  build cache and stopped containers; unused named volumes are archived to `~/DiskCareBackups`
  before deletion and can be restored.
- **Growth**: scan history in SQLite, 7-day growth report and a live FSEvents watcher that notifies
  when a build folder grows fast (e.g. a Rust `target/` ballooning).
- **Prevention ("doctor")**: checks and one-click fixes for Terraform plugin cache and a shared Cargo
  target dir, plus advice for pnpm, Docker build-cache GC and Time Machine snapshots.
- **`diskcare` CLI** with `scan`, `clean`, `caches`, `docker`, `history`, `watch` and `doctor`;
  every destructive command is a dry run unless `--apply` is given.
- Low-impact scanning: automatic scans run step by step on one background thread with throttled
  disk I/O and show progress; previous results are shown instantly at launch.
