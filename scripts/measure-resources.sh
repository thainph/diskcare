#!/usr/bin/env bash
# Measures the resource use of a DiskCare.app build, state by state, without touching the user's
# running DiskCare or its data.
#
# Usage:
#   scripts/measure-resources.sh [options] [path/to/DiskCare.app]      (default: .build/DiskCare.app)
#
# Options:
#   --idle-minutes N    length of the two idle states (default 5)
#   --ui-seconds N      how long the popover and the main window stay open (default 60)
#   --skip-scan         skip the background-scan state
#   --analyze           also save vmmap --summary, heap and leaks output after the idle and
#                       window states (slow: it pauses the process for a few seconds)
#   --out DIR           where results go (default: .workspace/measure/<timestamp>)
#
# States, in order:
#   a-idle          no window, last results restored from the seeded last-scan.json
#   b-scan          a full scan at background priority, as the automatic scans run it
#   c-popover       the popover content open (MenuContent in a panel: the real MenuBarExtra popover
#                   cannot be opened from code)
#   d-window        the main window open on Overview
#   e-idle-after    the window closed again (does memory come back down?)
#
# Per state: physical footprint at the end and its peak (sampled every 5 s), RSS, CPU time spent,
# package idle wakeups and interrupt wakeups per second, energy (ri_energy_nj from proc_pid_rusage,
# no sudo needed), thread count and bytes read from disk. Output: results.json and results.md.
#
# Isolation: the app is copied to DIR/DiskCareMeasure.app with bundle id dev.diskcare.app.measure
# (own UserDefaults, seeded once from dev.diskcare.app with `defaults export | import`), re-signed
# ad-hoc, and launched with DISKCARE_SUPPORT_DIR=DIR/support, seeded with COPIES of the files in
# ~/Library/Application Support/DiskCare (SQLite through `.backup`). Only the process this script
# started is ever terminated. `--measure` makes the app take commands as distributed notifications
# (MeasureDebug.swift) and skip the launch catch-up scan and the notification permission prompt.
# Without Full Disk Access (a fresh ad-hoc identity has none) TCC-protected folders are not scanned.
set -euo pipefail

cd "$(dirname "$0")/.."
REPO="$PWD"
IDLE_MINUTES=5
UI_SECONDS=60
SKIP_SCAN=0
ANALYZE=0
OUT=""
APP=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --idle-minutes) IDLE_MINUTES="$2"; shift 2 ;;
        --ui-seconds) UI_SECONDS="$2"; shift 2 ;;
        --skip-scan) SKIP_SCAN=1; shift ;;
        --analyze) ANALYZE=1; shift ;;
        --out) OUT="$2"; shift 2 ;;
        -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        *) APP="$1"; shift ;;
    esac
done
APP="${APP:-$REPO/.build/DiskCare.app}"
OUT="${OUT:-$REPO/.workspace/measure/$(date +%Y%m%d-%H%M%S)}"
[[ -x "$APP/Contents/MacOS/DiskCare" ]] || { echo "No app at $APP (run scripts/bundle-app.sh)" >&2; exit 1; }
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
REAL_SUPPORT="$HOME/Library/Application Support/DiskCare"
SUPPORT="$OUT/support"
COPY="$OUT/DiskCareMeasure.app"
BUNDLE_ID="dev.diskcare.app.measure"
SAMPLES="$OUT/samples.jsonl"
: > "$SAMPLES"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

# --- Prepare an isolated copy ---------------------------------------------------------------
log "Copying $APP → $COPY"
rm -rf "$COPY"
ditto "$APP" "$COPY"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" -c "Set :CFBundleName DiskCare Measure" "$COPY/Contents/Info.plist"
codesign --force --deep --sign - "$COPY" >/dev/null 2>&1

log "Seeding $SUPPORT from copies of $REAL_SUPPORT"
rm -rf "$SUPPORT"
mkdir -p "$SUPPORT"
if [[ -f "$REAL_SUPPORT/history.sqlite" ]]; then
    # A consistent copy even while the real app writes to it (WAL included); never a move.
    sqlite3 "file:$REAL_SUPPORT/history.sqlite?mode=ro" ".backup '$SUPPORT/history.sqlite'"
fi
for file in last-scan.json squash-merge-cache.json deletions.jsonl; do
    [[ -f "$REAL_SUPPORT/$file" ]] && cp "$REAL_SUPPORT/$file" "$SUPPORT/$file"
done
defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
if defaults export dev.diskcare.app - >/dev/null 2>&1; then
    defaults export dev.diskcare.app - | defaults import "$BUNDLE_ID" -
fi

RUSAGE="$OUT/rusage"
swiftc -O "$REPO/scripts/rusage.swift" -o "$RUSAGE"

# --- Launch -----------------------------------------------------------------------------------
PID=""
cleanup() {
    if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
        log "Stopping measured instance $PID"
        kill "$PID" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$PID" 2>/dev/null || break; sleep 0.5; done
        kill -9 "$PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

send() {
    osascript -l JavaScript -e "ObjC.import('Foundation');
        \$.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately('dev.diskcare.measure', '$1', \$(), true)" >/dev/null
}

state_field() {
    python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))" "$SUPPORT/measure-state.json" "$1" 2>/dev/null || echo "?"
}

LAUNCH_TIME=$(date +%s)
log "Launching measured instance"
DISKCARE_SUPPORT_DIR="$SUPPORT" "$COPY/Contents/MacOS/DiskCare" --measure >"$OUT/app.log" 2>&1 &
PID=$!
for _ in $(seq 1 60); do [[ -f "$SUPPORT/measure-state.json" ]] && break; sleep 0.5; done
[[ -f "$SUPPORT/measure-state.json" ]] || { echo "The app did not start its --measure hook" >&2; exit 1; }
log "Measured pid $PID (real instance(s): $(pgrep -f '/DiskCare.app/Contents/MacOS/DiskCare' | tr '\n' ' '))"

sample() { # state phase
    "$RUSAGE" "$PID" | python3 -c "import json,sys,time; d=json.loads(sys.stdin.read()); d.update(state=sys.argv[1], phase=sys.argv[2], t=time.time()); print(json.dumps(d))" "$1" "$2" >> "$SAMPLES"
}

# Samples every 5 s for $2 seconds, or until "scanning" turns false when $2 is "scan".
measure_state() { # state seconds|scan
    local state="$1" length="$2" start
    log "State $state"
    sample "$state" start
    start=$(date +%s)
    if [[ "$length" == scan ]]; then
        sleep 5
        while true; do
            sleep 5
            sample "$state" mid
            send state; sleep 1
            [[ "$(state_field scanning)" == "False" ]] && break
            (( $(date +%s) - start > 3600 )) && { log "Scan still running after an hour"; break; }
        done
    else
        while (( $(date +%s) - start < length )); do
            sleep 5
            sample "$state" mid
        done
    fi
    sample "$state" end
}

analyze() { # label
    [[ "$ANALYZE" == 1 ]] || return 0
    log "Analyzing memory ($1)"
    vmmap --summary "$PID" > "$OUT/vmmap-$1.txt" 2>&1 || true
    heap -s "$PID" > "$OUT/heap-$1.txt" 2>&1 || heap "$PID" > "$OUT/heap-$1.txt" 2>&1 || true
    leaks "$PID" > "$OUT/leaks-$1.txt" 2>&1 || true
    footprint -p "$PID" > "$OUT/footprint-$1.txt" 2>&1 || true
}

# a: idle from launch.
IDLE_SECONDS=$(( IDLE_MINUTES * 60 ))
measure_state a-idle $(( IDLE_SECONDS - ($(date +%s) - LAUNCH_TIME) ))
analyze a-idle

# b: background scan.
if [[ "$SKIP_SCAN" == 0 ]]; then
    send scan
    measure_state b-scan scan
    sleep 10   # let the post-scan work (history, caches, snapshot) settle
fi

# c: popover.
send open-popover; sleep 2
[[ "$(state_field popoverOpen)" == "True" ]] || log "warning: the popover did not report open"
measure_state c-popover "$UI_SECONDS"
send close-popover; sleep 2

# d: main window on Overview.
send open-window; sleep 2
[[ "$(state_field windowOpen)" == "True" ]] || log "warning: the main window did not report open"
measure_state d-window "$UI_SECONDS"
analyze d-window

# e: idle after closing the window.
send close-window; sleep 2
measure_state e-idle-after "$IDLE_SECONDS"
analyze e-idle-after

# --- Report -----------------------------------------------------------------------------------
python3 - "$SAMPLES" "$OUT" "$APP" <<'PY'
import json, sys, collections
samples_path, out, app = sys.argv[1:4]
states = collections.OrderedDict()
for line in open(samples_path):
    s = json.loads(line)
    if "error" in s: continue
    states.setdefault(s["state"], []).append(s)
rows = []
for state, ss in states.items():
    first, last = ss[0], ss[-1]
    seconds = max(1e-9, last["t"] - first["t"])
    cpu_ns = (last["user_ns"] + last["system_ns"]) - (first["user_ns"] + first["system_ns"])
    rows.append({
        "state": state,
        "seconds": round(seconds, 1),
        "footprint_mb_end": round(last["footprint"] / 2**20, 1),
        "footprint_mb_max": round(max(s["footprint"] for s in ss) / 2**20, 1),
        "rss_mb_end": round(last["rss"] / 2**20, 1),
        "cpu_seconds": round(cpu_ns / 1e9, 2),
        "cpu_percent": round(cpu_ns / 1e9 / seconds * 100, 2),
        "idle_wakeups_per_s": round((last["idle_wakeups"] - first["idle_wakeups"]) / seconds, 2),
        "interrupt_wakeups_per_s": round((last["interrupt_wakeups"] - first["interrupt_wakeups"]) / seconds, 2),
        "energy_mj": round((last["energy_nj"] - first["energy_nj"]) / 1e6, 1),
        "avg_power_mw": round((last["energy_nj"] - first["energy_nj"]) / 1e6 / seconds, 2),
        "threads_end": last["threads"],
        "threads_max": max(s["threads"] for s in ss),
        "disk_read_mb": round((last["disk_read"] - first["disk_read"]) / 2**20, 1),
        "lifetime_peak_footprint_mb": round(last["footprint_peak"] / 2**20, 1),
    })
json.dump({"app": app, "states": rows}, open(f"{out}/results.json", "w"), indent=2)
columns = [("state", "State"), ("seconds", "s"), ("footprint_mb_end", "Footprint MB"), ("footprint_mb_max", "Peak MB"),
           ("rss_mb_end", "RSS MB"), ("cpu_seconds", "CPU s"), ("cpu_percent", "CPU %"),
           ("idle_wakeups_per_s", "Idle wk/s"), ("interrupt_wakeups_per_s", "Intr wk/s"),
           ("avg_power_mw", "Avg mW"), ("threads_end", "Threads"), ("threads_max", "Max thr"), ("disk_read_mb", "Read MB")]
lines = ["| " + " | ".join(t for _, t in columns) + " |", "|" + "---|" * len(columns)]
for r in rows:
    lines.append("| " + " | ".join(str(r[k]) for k, _ in columns) + " |")
open(f"{out}/results.md", "w").write("\n".join(lines) + "\n")
print("\n".join(lines))
PY
log "Results in $OUT (results.md, results.json, samples.jsonl)"
