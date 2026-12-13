#!/bin/bash
# Smoke test of the built daemon: start `orchard` with a temporary home, run `orchctl status` against it, stop it.
#
# The step is skipped with a clear line while `orchard` or `orchctl` is still a placeholder
# (its `--version` output holds the word "placeholder").
# The script stops `orchard` by its PID in each case, and it removes the temporary home.
#
# Usage: ./scripts/smoke.sh <folder with orchard and orchctl>
# The last line is `smoke.sh: OK`, `smoke.sh: SKIP (<reason>)` or a line that starts with `smoke.sh: FAIL`.
set -uo pipefail

BIN="${1:?usage: smoke.sh <folder with orchard and orchctl>}"
# How long the script waits for the socket of orchard. Reason: a local start takes well under 1 s; 10 s covers a busy machine.
START_WAIT_TENTHS=100
# How long the script waits for orchard to end after SIGTERM. Reason: orchard sends bye and closes in under 1 s.
STOP_WAIT_TENTHS=50

for program in orchard orchctl; do
    if [ ! -x "$BIN/$program" ]; then
        echo "smoke.sh: FAIL ($BIN/$program is missing)"
        exit 1
    fi
    if "$BIN/$program" --version 2>&1 | grep -q placeholder; then
        echo "smoke.sh: SKIP ($program is still a placeholder)"
        exit 0
    fi
done

# A short path: a unix socket path has 103 bytes at most.
HOME_DIR="$(mktemp -d /tmp/orch-smoke.XXXXXX)"
LOG="$HOME_DIR.log"
PID=""

# Stops orchard by its PID: SIGTERM, then SIGKILL after the wait. Returns 1 when SIGKILL was necessary.
stop_daemon() {
    [ -n "$PID" ] || return 0
    local pid="$PID" tries=0 status=0
    PID=""
    kill -TERM "$pid" 2>/dev/null
    while kill -0 "$pid" 2>/dev/null && [ "$tries" -lt "$STOP_WAIT_TENTHS" ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        echo "smoke.sh: orchard (pid $pid) did not stop after SIGTERM; sending SIGKILL"
        kill -KILL "$pid" 2>/dev/null
        status=1
    fi
    wait "$pid" 2>/dev/null
    return "$status"
}

finish() {
    stop_daemon
    rm -rf "${HOME_DIR:?}"
    rm -f "${LOG:?}"
}
trap finish EXIT

fail() {
    stop_daemon
    echo "orchard log:"
    sed 's/^/  | /' "$LOG" | tail -n 20
    echo "smoke.sh: FAIL ($1)"
    exit 1
}

"$BIN/orchard" --home "$HOME_DIR" >"$LOG" 2>&1 &
PID=$!
echo "smoke.sh: orchard started with pid $PID and a temporary home"

tries=0
# `orchard` puts its socket at <home>/orchard.sock (DaemonHome.socketPath).
while [ ! -e "$HOME_DIR/orchard.sock" ]; do
    kill -0 "$PID" 2>/dev/null || fail "orchard ended before its socket existed"
    [ "$tries" -lt "$START_WAIT_TENTHS" ] || fail "no socket after $((START_WAIT_TENTHS / 10)) s"
    sleep 0.1
    tries=$((tries + 1))
done

STATUS_OUT="$("$BIN/orchctl" status --home "$HOME_DIR" 2>&1)"
STATUS_CODE=$?
if [ "$STATUS_CODE" -ne 0 ]; then
    echo "$STATUS_OUT" | sed 's/^/  orchctl | /' | tail -n 20
    fail "orchctl status ended with exit code $STATUS_CODE"
fi
# Only the last line: the table holds the titles of real sessions of this machine.
echo "$STATUS_OUT" | tail -n 1 | sed 's/^/  orchctl | /'
kill -0 "$PID" 2>/dev/null || fail "orchard ended during orchctl status"

stop_daemon || fail "orchard did not stop after SIGTERM"
echo "smoke.sh: orchard stopped"
echo "smoke.sh: OK"
