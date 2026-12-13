#!/bin/bash
# Measures the baseline with Command Line Tools only: ps, footprint, sample, and the probe.
# It starts each process itself and stops each one by its PID.
#
# Usage: Sources/OrchUIPrototype/Tool/measure.sh [<output folder>] [--launch]   (default build/perf)
#   --launch   Only the launch: 3 probe runs on the idle fleet of 200 agents (budget B1). About 1.5 minutes.
# Before: ./scripts/bundle.sh and swift build -c release --product OrchProto
set -euo pipefail
cd "$(dirname "$0")/../../.."

OUT="${1:-build/perf}"
LAUNCH_ONLY="false"
[ "${2:-}" = "--launch" ] && LAUNCH_ONLY="true"
RUN="$OUT/run"
mkdir -p "$RUN"
SOCK="$RUN/d.sock"
# The app runs from a copy of the bundle with its own identifier. Reason: the measure must not read or write the
# defaults and the saved window state of the real app, and a saved state can stop the window from opening.
MEASURE_APP="$OUT/OrchMeasure.app"
rm -rf "${MEASURE_APP:?}"
cp -R build/Orchard.app "$MEASURE_APP"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier dev.orchard.perf" "$MEASURE_APP/Contents/Info.plist"
codesign -f -s - "$MEASURE_APP" > /dev/null 2>&1
APP="$MEASURE_APP/Contents/MacOS/OrchardApp"
PROTO="$(swift build -c release --show-bin-path)/OrchProto"
# The probe runs from an app bundle. Reason: it then has a bundle identifier and defaults, like the real app.
PROBE_APP="$OUT/OrchProbe.app"
# The longest time of one probe run, in seconds. Reason: a hung probe must not block the script.
PROBE_LIMIT=120
# The length of each steady window, in seconds. Reason: long enough for 30 CPU samples, short enough to repeat.
WINDOW=30
# The time between the start of the app and the first sample. Reason: the first sync and layout settle.
SETTLE=8

server_pid=""
app_pid=""
caffeinate_pid=""
# Waits only for the app and the server. Reason: a bare `wait` also waits for caffeinate, which waits for this script.
stop_all() {
    local pid
    for pid in $app_pid $server_pid; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    app_pid=""; server_pid=""
}
stop_everything() {
    stop_all
    [ -n "$caffeinate_pid" ] && kill "$caffeinate_pid" 2>/dev/null || true
}
trap stop_everything EXIT

start_server() {
    "$PROTO" serve-stress "$SOCK" "$@" > "$RUN/server.log" 2>&1 &
    server_pid=$!
    for _ in $(seq 1 50); do [ -S "$SOCK" ] && return 0; sleep 0.1; done
    echo "measure.sh: the server did not start" >&2; exit 1
}

# CPU seconds of a process from `ps -o time=` (M:SS.cc or H:MM:SS).
cpu_seconds() {
    ps -o time= -p "$1" | awk -F: '{ if (NF==3) print $1*3600+$2*60+$3; else print $1*60+$2 }'
}

# Runs the bundled app against the server for WINDOW seconds and writes CPU, RSS and footprint.
measure_app() {
    local name="$1"
    ORCHARD_SOCKET="$SOCK" "$APP" > "$RUN/app-$name.log" 2>&1 &
    app_pid=$!
    sleep "$SETTLE"
    local c0; c0="$(cpu_seconds "$app_pid")"
    : > "$OUT/rss-$name.txt"
    for _ in $(seq 1 "$WINDOW"); do
        ps -o rss= -p "$app_pid" >> "$OUT/rss-$name.txt"
        sleep 1
    done
    local c1; c1="$(cpu_seconds "$app_pid")"
    echo "$name cpu_percent $(echo "($c1 - $c0) * 100 / $WINDOW" | bc -l)" >> "$OUT/summary.txt"
    # The load of the Mac. Reason: a number taken at a high load is not a valid absolute value.
    echo "$name loadavg $(sysctl -n vm.loadavg)" >> "$OUT/summary.txt"
    echo "$name rss_kb_max $(sort -n "$OUT/rss-$name.txt" | tail -1)" >> "$OUT/summary.txt"
    footprint "$app_pid" > "$OUT/footprint-$name.txt" 2>&1 || true
    grep -m1 -i 'phys_footprint\|Footprint' "$OUT/footprint-$name.txt" | sed "s/^/$name /" >> "$OUT/summary.txt" || true
    if [ "$name" != "idle" ] && [ "$name" != "idle20" ]; then sample "$app_pid" 5 -file "$OUT/sample-$name.txt" > /dev/null 2>&1 || true; fi
    kill "$app_pid"; wait "$app_pid" 2>/dev/null || true; app_pid=""
}

: > "$OUT/summary.txt"

make_probe_bundle() {
    mkdir -p "$PROBE_APP/Contents/MacOS"
    cp "$PROTO" "$PROBE_APP/Contents/MacOS/OrchProto"
    cat > "$PROBE_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>OrchProto</string>
    <key>CFBundleIdentifier</key><string>dev.orchard.probe</string>
    <key>CFBundleName</key><string>OrchProbe</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
}

# Runs the probe once against the server. A run past PROBE_LIMIT seconds is stopped and leaves no JSON file.
run_probe() {
    local name="$1"
    ORCHPROTO_MODE=probe ORCHARD_SOCKET="$SOCK" PROBE_OUT="$OUT/probe-$name.json" PROBE_SECONDS=20 \
        "$PROBE_APP/Contents/MacOS/OrchProto" > "$RUN/probe-$name.log" 2>&1 &
    app_pid=$!
    for _ in $(seq 1 "$PROBE_LIMIT"); do
        kill -0 "$app_pid" 2>/dev/null || break
        sleep 1
    done
    if kill -0 "$app_pid" 2>/dev/null; then
        echo "measure.sh: probe $name did not finish in $PROBE_LIMIT s" >&2
        kill "$app_pid"
    fi
    wait "$app_pid" 2>/dev/null || true
    app_pid=""
    echo "probe-$name loadavg $(sysctl -n vm.loadavg)" >> "$OUT/summary.txt"
}

make_probe_bundle

# The probe needs display-link frames, and a sleeping display gives none.
# caffeinate -d -u wakes the display and keeps it on until this script ends.
caffeinate -d -u -w $$ &
caffeinate_pid=$!

if [ "$LAUNCH_ONLY" = "true" ]; then
    for n in 1 2 3; do
        start_server --agents 200 --rate 0 --moves 0
        run_probe "launch-$n"
        stop_all
    done
    echo "measure.sh: done ($OUT)"
    exit 0
fi

# 1. Idle fleet: 200 agents, no update.
start_server --agents 200 --rate 0 --moves 0
measure_app idle
stop_all

# 2. Stress: 200 agents, 10 updates per agent per second, 100 batches per second, 2 moves per second.
start_server --agents 200 --rate 10 --ticks 100 --moves 2
measure_app stress
stop_all

# 3. A real fleet: only the live agents (about 36% of 200) change, 10 times each second.
start_server --agents 200 --rate 10 --ticks 100 --moves 2 --live-only
measure_app live
stop_all

# 3b. A fleet of 20 agents: idle, then busy with 10 changes each second and one move each 10 s.
start_server --agents 20 --rate 0 --moves 0
measure_app idle20
stop_all
start_server --agents 20 --rate 0.5 --ticks 10 --moves 0.1 --live-only
measure_app fleet20
stop_all

# 4. The probe of the real window under the worst-case stress, 3 runs (the first one is the coldest).
for n in 1 2 3; do
    start_server --agents 200 --rate 10 --ticks 100 --moves 2
    run_probe "stress-$n"
    stop_all
done

# 5. The probe with the idle fleet, 3 runs, and with the real fleet, 1 run.
# Reason for 3 idle runs: the key budgets come from the idle fleet, and each is the median of 3 runs.
for n in 1 2 3; do
    start_server --agents 200 --rate 0 --moves 0
    run_probe "idle-$n"
    stop_all
done
start_server --agents 200 --rate 10 --ticks 100 --moves 2 --live-only
run_probe live
stop_all
echo "measure.sh: done ($OUT)"
