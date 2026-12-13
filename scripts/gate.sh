#!/bin/bash
# The full gate of the package.
#
# Steps:
#   build      release build of each product
#   warnings   zero `warning:` lines for project files in the build log
#   selftest   ./scripts/selftest.sh (the scripts, with stub programs)
#   test       ./scripts/test.sh (fails when zero tests ran)
#   bundle     ./scripts/bundle.sh (build/Orchard.app, ad hoc signature, verify)
#   snapshot   OrchSnapshot build/snapshots
#   smoke      ./scripts/smoke.sh: orchard with a temporary home, orchctl status, stop by PID (skipped for a placeholder)
#   processes  no orchard or OrchardApp process of this repo still runs
#
# Usage: ./scripts/gate.sh
# The last line is `gate.sh: OK` or `gate.sh: FAIL (<step>)`.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd -P)"

fail() {
    echo "gate.sh: FAIL ($1)"
    exit 1
}

step() {
    echo
    echo "== gate step: $1"
}

step build
BUILD_LOG="$(mktemp -t orch-gate-build)"
# Package.swift turns each compiler warning of a project target into an error.
# So a warning cannot hide in a file that an earlier build compiled.
swift build -c release 2>&1 | tee "$BUILD_LOG"
[ "${PIPESTATUS[0]}" -eq 0 ] || fail build
for product in orchard orchctl orch-hook OrchardApp OrchSnapshot; do
    [ -x "$(swift build -c release --show-bin-path)/$product" ] || fail build
done

step warnings
# A warning of a dependency names a file below .build/. Each other warning counts.
WARNINGS="$(grep "warning:" "$BUILD_LOG" | grep -v "/\.build/" || true)"
if [ -n "$WARNINGS" ]; then
    echo "$WARNINGS"
    fail warnings
fi
echo "warnings in project files: 0"

step selftest
./scripts/selftest.sh || fail selftest

step test
./scripts/test.sh || fail test

step bundle
./scripts/bundle.sh --no-build || fail bundle

step snapshot
"$(swift build -c release --show-bin-path)/OrchSnapshot" build/snapshots || fail snapshot

step smoke
./scripts/smoke.sh "$(swift build -c release --show-bin-path)" || fail smoke

step processes
# The smoke step stops its daemon by PID. This step proves that no test and no script left a daemon or an app.
# It looks only at processes that run a binary of this repo.
LEFT="$(ps -axo comm= | awk -v root="$ROOT/" 'index($0, root) == 1 && /\/(orchard|OrchardApp)$/' || true)"
if [ -n "$LEFT" ]; then
    echo "$LEFT"
    fail processes
fi
echo "processes of this repo: 0"

echo
echo "gate.sh: OK"
