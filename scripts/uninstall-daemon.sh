#!/bin/bash
# Removes what install-daemon.sh made, in the reverse order. It prints each path before it removes it.
#
# Usage: uninstall-daemon.sh [--purge]
#   default  unload the LaunchAgent, remove the plist, config.json and the binaries
#   --purge  also remove the whole home folder: machine-id, the logs, the lock
#
# Environment (tests set them):
#   ORCHARD_HOME          default ~/.orchard
#   LAUNCH_AGENTS_DIR   default ~/Library/LaunchAgents
set -euo pipefail

LABEL="dev.orchard.service"
ORCHARD_HOME="${ORCHARD_HOME:-$HOME/.orchard}"
LAUNCH_AGENTS_DIR="${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
PLIST="$LAUNCH_AGENTS_DIR/$LABEL.plist"
BIN="$ORCHARD_HOME/bin"

PURGE=0
case "${1:-}" in
    "") ;;
    --purge) PURGE=1 ;;
    *) echo "usage: uninstall-daemon.sh [--purge]" >&2; exit 64 ;;
esac

# A purge must never remove a folder that is not a daemon home.
if [ "$PURGE" -eq 1 ]; then
    case "$ORCHARD_HOME" in
        ""|"/"|"$HOME"|"$HOME/") echo "uninstall-daemon.sh: refuse to purge $ORCHARD_HOME" >&2; exit 1 ;;
    esac
fi

# 4. Unload.
DOMAIN="gui/$(id -u)"
if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
    echo "unload $DOMAIN/$LABEL"
    launchctl bootout "$DOMAIN/$LABEL" || true
fi

# 3, 2, 1. The plist, the config, the binaries.
remove() {
    if [ -e "$1" ] || [ -L "$1" ]; then
        echo "remove $1"
        rm -f "$1"
    fi
}
remove "$PLIST"
remove "$ORCHARD_HOME/config.json"
remove "$BIN/orchard"
remove "$BIN/orchctl"
remove "$BIN/orch-hook"
if [ -d "$BIN" ]; then
    echo "remove $BIN"
    rmdir "$BIN" || echo "uninstall-daemon.sh: $BIN is not empty; it stays" >&2
fi

if [ "$PURGE" -eq 1 ] && [ -d "$ORCHARD_HOME" ]; then
    echo "remove $ORCHARD_HOME"
    rm -rf "${ORCHARD_HOME:?}"
fi
echo "orchard is uninstalled"
