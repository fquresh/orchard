#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
    echo 'Usage: ./scripts/benchmark.sh [--counts "10 50 100"] [--trials 5] [--out <dir>]' >&2
    exit 2
}

COUNTS="10 50 100"
TRIALS=5
OUT=build/benchmarks
while [ "$#" -gt 0 ]; do
    [ -n "${2:-}" ] || usage
    case "$1" in
        --counts) COUNTS="$2" ;;
        --trials) TRIALS="$2" ;;
        --out) OUT="$2" ;;
        *) usage ;;
    esac
    shift 2
done

[[ "$TRIALS" =~ ^[1-9][0-9]*$ ]] || usage
[[ "$COUNTS" =~ ^[1-9][0-9]*([[:blank:]]+[1-9][0-9]*)*$ ]] || usage

mkdir -p "$OUT"
{
    printf 'Hardware model: '; sysctl -n hw.model
    printf 'Chip: '; sysctl -n machdep.cpu.brand_string
    printf 'RAM (bytes): '; sysctl -n hw.memsize
    printf 'macOS: '; sw_vers -productVersion
    printf 'Swift: '; swift --version | head -n 1
    printf 'Git SHA: '; git rev-parse HEAD
    printf 'Sessions: %s\nTrials per input: %s\n' "$COUNTS" "$TRIALS"
} | tee "$OUT/report.txt"

swift build -c release --product OrchProto
BIN="$(swift build -c release --show-bin-path)"
for count in $COUNTS; do
    printf '\nSessions: %s\n' "$count" | tee -a "$OUT/report.txt"
    "$BIN/OrchProto" bench --agents "$count" --trials "$TRIALS" 2>&1 |
        tee "$OUT/bench-$count.txt" | tee -a "$OUT/report.txt"
done
echo "benchmark.sh: OK ($OUT/report.txt)"
