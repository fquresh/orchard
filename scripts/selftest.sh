#!/bin/bash
# Tests the scripts of this folder with stub programs. It runs no Swift build and no real daemon.
#
# Each case puts stub programs (`swift`, `xcode-select`, `orchard`, `orchctl`) into a temporary folder.
# It then runs a script under /bin/bash, the bash 3.2 of macOS, and checks the last line.
#
# Usage: ./scripts/selftest.sh
# The last line is `selftest.sh: OK (<N> cases)` or a line that starts with `selftest.sh: FAIL`.
set -euo pipefail
cd "$(dirname "$0")/.."

WORK="$(mktemp -d -t orch-selftest)"
trap 'rm -rf "${WORK:?}"' EXIT
CASES=0
FAILED=0

# Runs one case: a name, the expected last line, then the command. Output goes to a log file.
check() {
    local name="$1" expected="$2"
    shift 2
    local log="$WORK/$name.log"
    set +e
    "$@" >"$log" 2>&1
    set -e
    local last
    last="$(tail -n 1 "$log")"
    CASES=$((CASES + 1))
    if [ "$last" = "$expected" ]; then
        echo "selftest.sh: case '$name': ok"
    else
        FAILED=$((FAILED + 1))
        echo "selftest.sh: case '$name': FAIL"
        echo "  expected: $expected"
        echo "  got:      $last"
        sed 's/^/  | /' "$log" | tail -n 20
    fi
}

# Writes an executable stub. The body is a bash script.
stub() {
    local path="$1" body="$2"
    mkdir -p "$(dirname "$path")"
    printf '#!/bin/bash\n%s\n' "$body" >"$path"
    chmod +x "$path"
}

# FUN-04: Xcode.app is the developer folder, so test.sh adds no flags, and ARGS stays empty.
XCODE="$WORK/xcode"
stub "$XCODE/xcode-select" 'echo /Applications/Xcode.app/Contents/Developer'
stub "$XCODE/swift" 'echo "Test run with 3 tests in 1 suite passed after 0.1 seconds."'
check test-xcode-empty-args "test.sh: OK (6 tests)" env PATH="$XCODE:$PATH" /bin/bash scripts/test.sh
check test-xcode-filter "test.sh: OK (3 tests)" env PATH="$XCODE:$PATH" /bin/bash scripts/test.sh --filter CodecTests

# The real-time pass: each entry of REALTIME_SUITES leaves the parallel pass and runs in the real-time pass.
ARGLOG="$WORK/swift-args.log"
stub "$XCODE/swift-logging/xcode-select" 'echo /Applications/Xcode.app/Contents/Developer'
stub "$XCODE/swift-logging/swift" "echo \"\$*\" >>\"$ARGLOG\"
echo \"Test run with 3 tests in 1 suite passed after 0.1 seconds.\""
realtime_passes() {
    env PATH="$XCODE/swift-logging:$PATH" /bin/bash scripts/test.sh >/dev/null || return 1
    cat "$ARGLOG"
    local pattern='^OrchTransportTests\.|^OrchUITests\.DaemonLinkTests\b|^OrchUITests\.FleetActionsLinkTests\b|^OrchardDaemonCoreTests\.TerminalFloodTests\b|^OrchUITests\.TerminalFloodTests\b|^OrchardDaemonCoreTests\.AttentionWiringTests\b|^OrchardDaemonCoreTests\.LiveHerdrTermTests\b|^OrchardDaemonCoreTests\.DaemonEndToEndTests\b|^OrchUITests\.PopoverRenderTests\b'
    if [ "$(sed -n 1p "$ARGLOG")" = "test --skip $pattern" ] && [ "$(sed -n 2p "$ARGLOG")" = "test --filter $pattern" ]; then
        echo "realtime passes: OK"
    fi
}
check test-realtime-suites "realtime passes: OK" realtime_passes

# A pass that prints nothing for ORCH_TEST_STALL_SECONDS fails fast, with a sample of its processes.
stub "$XCODE/swift-stall/xcode-select" 'echo /Applications/Xcode.app/Contents/Developer'
stub "$XCODE/swift-stall/swift" 'echo "Test run started."; sleep 60'
check test-stall-fails "test.sh: FAIL (pass 'selected' stalled)" \
    env PATH="$XCODE/swift-stall:$PATH" ORCH_TEST_STALL_SECONDS=2 ORCH_TEST_STALL_DIR="$WORK/stall" \
    /bin/bash scripts/test.sh --filter CodecTests

# FUN-05: the smoke step of the gate.
# A fake orchard makes <home>/orchard.sock, writes its pid, and runs until SIGTERM.
PLACEHOLDER="$WORK/placeholder"
stub "$PLACEHOLDER/orchard" 'echo "orchard 0.1.0: placeholder"'
stub "$PLACEHOLDER/orchctl" 'echo "orchctl: placeholder, orch protocol 1"'
check smoke-placeholder "smoke.sh: SKIP (orchard is still a placeholder)" /bin/bash scripts/smoke.sh "$PLACEHOLDER"

FAKE_DAEMON='[ "$1" = "--version" ] && { echo "orchard 9.9.9"; exit 0; }
[ "$1" = "--home" ] || exit 64
echo $$ >"$SMOKE_PID_FILE"
trap "exit 0" TERM
touch "$2/orchard.sock"
while true; do sleep 0.1; done'
LIVE="$WORK/live"
stub "$LIVE/orchard" "$FAKE_DAEMON"
stub "$LIVE/orchctl" '[ "$1" = "--version" ] && { echo "orchctl 9.9.9"; exit 0; }
[ "$1 $2" = "status --home" ] && [ -e "$3/orchard.sock" ] || exit 1
echo "AGENT  STATE"'
check smoke-ok "smoke.sh: OK" env SMOKE_PID_FILE="$WORK/live.pid" /bin/bash scripts/smoke.sh "$LIVE"

BROKEN="$WORK/broken"
stub "$BROKEN/orchard" "$FAKE_DAEMON"
stub "$BROKEN/orchctl" '[ "$1" = "--version" ] && { echo "orchctl 9.9.9"; exit 0; }
echo "orchctl: no daemon answers" >&2
exit 1'
check smoke-orchctl-fails "smoke.sh: FAIL (orchctl status ended with exit code 1)" \
    env SMOKE_PID_FILE="$WORK/broken.pid" /bin/bash scripts/smoke.sh "$BROKEN"

# smoke.sh must stop orchard by its PID in each case.
for name in live broken; do
    CASES=$((CASES + 1))
    if [ -s "$WORK/$name.pid" ] && ! kill -0 "$(cat "$WORK/$name.pid")" 2>/dev/null; then
        echo "selftest.sh: case 'smoke-$name-stopped': ok"
    else
        FAILED=$((FAILED + 1))
        echo "selftest.sh: case 'smoke-$name-stopped': FAIL (the fake orchard did not run or still runs)"
    fi
done

# SEC-09: each spike file that unlinks a socket path carries the warning and points to the safe code.
spike_warnings() {
    local file missing=0
    for file in $(grep -l 'unlink(path)' spikes/net/Sources/*/main.swift); do
        if grep -q 'UNSAFE SOCKET PATTERN' "$file" && grep -q 'NIOListener.bindSocketFile' "$file"; then
            echo "warned: $file"
        else
            echo "no warning: $file"
            missing=1
        fi
    done
    [ "$missing" -eq 0 ] && echo "spike warnings: OK"
}
check spike-socket-warning "spike warnings: OK" spike_warnings

echo
if [ "$FAILED" -ne 0 ]; then
    echo "selftest.sh: FAIL ($FAILED of $CASES cases)"
    exit 1
fi
echo "selftest.sh: OK ($CASES cases)"
