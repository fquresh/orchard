#!/bin/bash
# Runs the Swift Testing tests on a machine that has Command Line Tools only.
#
# Why this script exists:
#   1. SwiftPM passes `-I` and `-L` for the Command Line Tools framework folder, but not `-F`.
#      `import Testing` then fails with "no such module 'Testing'".
#   2. The test bundle gets no runtime path to Testing.framework and lib_TestingInterop.dylib.
#   3. With the flags in Package.swift only, `swift test` builds, runs ZERO tests and exits 0.
# The script fails when the output shows no test run. A silent pass is not possible.
# With no arguments it runs two passes: see REALTIME below.
#
# Usage: ./scripts/test.sh [extra `swift test` options, for example --filter CodecTests]
# The last line is `test.sh: OK (<N> tests)` or a line that starts with `test.sh: FAIL`.
set -euo pipefail
cd "$(dirname "$0")/.."

DEVELOPER_DIR_PATH="$(xcode-select -p)"
ARGS=()
if [ "$DEVELOPER_DIR_PATH" = "/Library/Developer/CommandLineTools" ]; then
    FW="$DEVELOPER_DIR_PATH/Library/Developer/Frameworks"
    LIB="$DEVELOPER_DIR_PATH/Library/Developer/usr/lib"
    ARGS+=(-Xswiftc -F -Xswiftc "$FW")
    ARGS+=(-Xlinker -rpath -Xlinker "$FW")
    ARGS+=(-Xlinker -rpath -Xlinker "$LIB")
fi

# Real-time tests wait on the real clock with a bound (loopback links, the flood test).
# The pure tests run about 1,500 CPU-bound seed cases in parallel. They fill the cooperative thread pool,
# so a real-time test that runs at the same time can wait for its turn longer than its bound.
# So a run with no arguments has two passes: first each other test, then the real-time tests alone.
#
# REALTIME_SUITES lists the real-time tests. Each entry is a `swift test --filter` regular expression
# on the test name `<Target>.<Suite>/<test>`. Name a whole target, or one suite of a target:
#   '^OrchTransportTests\.'           each test of the target
#   '^OrchUITests\.DaemonLinkTests\b'  only the loopback link suite of the app target
# Add an entry when a suite waits on the real clock. Its tests then leave the parallel pass.
# An entry that matches no test changes nothing.
REALTIME_SUITES=(
    '^OrchTransportTests\.'
    '^OrchUITests\.DaemonLinkTests\b'
    '^OrchUITests\.FleetActionsLinkTests\b'
    '^OrchardDaemonCoreTests\.TerminalFloodTests\b'
    '^OrchUITests\.TerminalFloodTests\b'
    '^OrchardDaemonCoreTests\.AttentionWiringTests\b'
    '^OrchardDaemonCoreTests\.LiveHerdrTermTests\b'
    '^OrchardDaemonCoreTests\.DaemonEndToEndTests\b'
    '^OrchUITests\.PopoverRenderTests\b'
)
# One alternation of each entry, for --skip in the parallel pass and --filter in the real-time pass.
REALTIME="$(IFS='|'; echo "${REALTIME_SUITES[*]}")"

# A pass that prints nothing for this many seconds has stalled. Reason: once a real-time pass stalled for 22 minutes
# at 0% CPU. The slowest quiet step seen is a release link of about 3 minutes
# under load, so 600 s never stops a pass that works. The watchdog samples each process of the pass, then stops it.
STALL_SECONDS="${ORCH_TEST_STALL_SECONDS:-600}"
# The folder for the samples of a stalled pass.
STALL_DIR="${ORCH_TEST_STALL_DIR:-build}"

TOTAL=0

# Prints the pid of each descendant of a process, children first.
descendants() {
    local child
    for child in $(pgrep -P "$1" 2>/dev/null); do
        descendants "$child"
        echo "$child"
    done
}

# Samples each process of a stalled pass into STALL_DIR, then stops them.
stop_stalled() {
    local name="$1" root="$2"
    local pids
    pids="$(descendants "$root") $root"
    mkdir -p "$STALL_DIR"
    local pid
    for pid in $pids; do
        if command -v sample >/dev/null 2>&1; then
            sample "$pid" 3 -file "$STALL_DIR/test-stall-$name-$pid.txt" >/dev/null 2>&1 || true
        fi
    done
    echo "test.sh: pass '$name' printed nothing for $STALL_SECONDS s; samples in $STALL_DIR/test-stall-$name-*.txt"
    kill -TERM $pids 2>/dev/null || true
    sleep 2
    kill -KILL $pids 2>/dev/null || true
}

# Runs one `swift test` pass and adds its test count to TOTAL. A pass with zero tests is a failure.
run_pass() {
    local name="$1"
    shift
    local log work
    log="$(mktemp -t orch-test)"
    work="$(mktemp -d -t orch-test-pass)"
    set +e
    # bash 3.2 of macOS with `set -u` stops at "${ARGS[@]}" when ARGS is empty, for example with Xcode.app.
    # The form below expands to nothing in that case.
    # The inner shell writes its pid and the exit code of `swift test`, so the watchdog can find and stop the pass.
    # shellcheck disable=SC2016
    sh -c 'echo $$ >"$0/pid"; swift test "$@"; echo $? >"$0/status"' "$work" ${ARGS[@]+"${ARGS[@]}"} "$@" 2>&1 | tee "$log" &
    local pipeline=$!
    local last_size=-1 quiet=0 size stalled=0
    while kill -0 "$pipeline" 2>/dev/null; do
        sleep 1
        size="$(wc -c <"$log" | tr -d ' ')"
        if [ "$size" = "$last_size" ]; then quiet=$((quiet + 1)); else quiet=0; last_size="$size"; fi
        if [ "$quiet" -ge "$STALL_SECONDS" ] && [ -s "$work/pid" ]; then
            stop_stalled "$name" "$(cat "$work/pid")"
            stalled=1
            break
        fi
    done
    wait "$pipeline"
    local status
    status="$(cat "$work/status" 2>/dev/null || echo 1)"
    rm -rf "${work:?}"
    set -e
    if [ "$stalled" -eq 1 ]; then
        echo "test.sh: FAIL (pass '$name' stalled)"
        exit 1
    fi
    if [ "$status" -ne 0 ]; then
        echo "test.sh: FAIL (swift test of pass '$name' ended with exit code $status)"
        exit "$status"
    fi
    # Swift Testing prints one summary line: "Test run with 12 tests in 3 suites passed after 0.5 seconds."
    local count
    count="$(sed -n -E 's/.*Test run with ([0-9]+) tests? in [0-9]+ suites? passed.*/\1/p' "$log" | tail -n 1)"
    if [ -z "$count" ] || [ "$count" -eq 0 ]; then
        echo "test.sh: FAIL (swift test of pass '$name' ended with exit code 0, but zero tests ran)"
        exit 1
    fi
    echo "test.sh: pass '$name': $count tests"
    TOTAL=$((TOTAL + count))
}

if [ "$#" -eq 0 ]; then
    run_pass parallel --skip "$REALTIME"
    run_pass realtime --filter "$REALTIME"
else
    # The caller selects the tests, for example with --filter. One pass runs them.
    run_pass selected "$@"
fi
echo "test.sh: OK ($TOTAL tests)"
