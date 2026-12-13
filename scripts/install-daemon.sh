#!/bin/bash
# Installs orchard as a LaunchAgent of the user who runs it.
#
# Usage: install-daemon.sh [--allow <controller host name or node ID>] [--from <folder with orchard, orchctl and orch-hook>]
#
# Steps, each one idempotent:
#   1. copy orchard, orchctl and orch-hook to $ORCHARD_HOME/bin/ (a temp file, then a rename: a running binary is never overwritten)
#   2. config.json: only enable the tailnet with --allow (orchard resolves a host name through `tailscale status --json`)
#   3. write $LAUNCH_AGENTS_DIR/dev.orchard.service.plist when its content changed
#   4. load it in gui/<uid>: bootstrap when not loaded; bootout and bootstrap when the plist changed; else kickstart -k
# The script prints each path that it writes. It uses no sudo and changes no Tailscale setting.
#
# Environment (tests set them):
#   ORCHARD_HOME          default ~/.orchard
#   LAUNCH_AGENTS_DIR   default ~/Library/LaunchAgents
# The binaries come from --from, else from the folder of this script, else from <repo>/.build/release.
set -euo pipefail

LABEL="dev.orchard.service"
ORCHARD_HOME="${ORCHARD_HOME:-$HOME/.orchard}"
LAUNCH_AGENTS_DIR="${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
PLIST="$LAUNCH_AGENTS_DIR/$LABEL.plist"
BIN="$ORCHARD_HOME/bin"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# launchd gives a short PATH. orchard starts git, claude and tailscale.
DAEMON_PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# launchd can need a moment after bootout before the label is free again. 5 tries of 1 s cover it.
BOOTSTRAP_TRIES=5

usage() {
    echo "usage: install-daemon.sh [--allow <controller host name or node ID>] [--from <folder>]" >&2
    exit 64
}

ALLOW=""
FROM=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --allow) [ "$#" -ge 2 ] || usage; ALLOW="$2"; shift 2 ;;
        --from) [ "$#" -ge 2 ] || usage; FROM="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) usage ;;
    esac
done

if [ -z "$FROM" ]; then
    if [ -x "$SCRIPT_DIR/orchard" ]; then FROM="$SCRIPT_DIR"; else FROM="$SCRIPT_DIR/../.build/release"; fi
fi
for name in orchard orchctl orch-hook; do
    [ -x "$FROM/$name" ] || { echo "install-daemon.sh: no executable $FROM/$name (build with: swift build -c release)" >&2; exit 1; }
done

# 1. The binaries.
mkdir -p "$ORCHARD_HOME" "$BIN" "$ORCHARD_HOME/log"
chmod 700 "$ORCHARD_HOME"
for name in orchard orchctl orch-hook; do
    cp "$FROM/$name" "$BIN/$name.new"
    chmod 755 "$BIN/$name.new"
    mv -f "$BIN/$name.new" "$BIN/$name"
    echo "wrote $BIN/$name"
done

# 2. The config. orchard writes it through a temp file and a rename, with mode 0600, and keeps each other key.
if [ -n "$ALLOW" ]; then
    "$BIN/orchard" allow "$ALLOW" --home "$ORCHARD_HOME" >/dev/null || {
        echo "install-daemon.sh: cannot allow $ALLOW; nothing was loaded" >&2
        exit 1
    }
    "$BIN/orchard" tailnet on --home "$ORCHARD_HOME" >/dev/null
    echo "wrote $ORCHARD_HOME/config.json"
fi

# 3. The plist.
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
NEW_PLIST="$(mktemp "${TMPDIR:-/tmp}/orchard-plist.XXXXXX")"
trap 'rm -f "$NEW_PLIST"' EXIT
cat > "$NEW_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml "$BIN/orchard")</string>
    <string>run</string>
    <string>--home</string>
    <string>$(xml "$ORCHARD_HOME")</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>10</integer>
  <key>ExitTimeOut</key>
  <integer>5</integer>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>$DAEMON_PATH</string>
    <key>TAILSCALE_BE_CLI</key>
    <string>1</string>
  </dict>
  <key>StandardOutPath</key>
  <string>$(xml "$ORCHARD_HOME/log/launchd.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml "$ORCHARD_HOME/log/launchd.log")</string>
</dict>
</plist>
EOF
mkdir -p "$LAUNCH_AGENTS_DIR"
CHANGED=0
if ! cmp -s "$NEW_PLIST" "$PLIST"; then
    cp "$NEW_PLIST" "$PLIST.new"
    chmod 644 "$PLIST.new"
    mv -f "$PLIST.new" "$PLIST"
    CHANGED=1
    echo "wrote $PLIST"
else
    echo "unchanged $PLIST"
fi

# 4. Load it in the GUI session of the user.
DOMAIN="gui/$(id -u)"
if ! launchctl print "$DOMAIN" >/dev/null 2>&1; then
    echo "no GUI session for this user: orchard starts at the next GUI login"
    exit 0
fi
bootstrap() {
    local try
    for try in $(seq 1 "$BOOTSTRAP_TRIES"); do
        if launchctl bootstrap "$DOMAIN" "$PLIST"; then return 0; fi
        [ "$try" -lt "$BOOTSTRAP_TRIES" ] && sleep 1
    done
    echo "install-daemon.sh: launchctl bootstrap $DOMAIN failed" >&2
    return 1
}
if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
    if [ "$CHANGED" -eq 1 ]; then
        launchctl bootout "$DOMAIN/$LABEL" || true
        bootstrap
        echo "reloaded $DOMAIN/$LABEL"
    else
        launchctl kickstart -k "$DOMAIN/$LABEL"
        echo "restarted $DOMAIN/$LABEL"
    fi
else
    bootstrap
    echo "loaded $DOMAIN/$LABEL"
fi
echo "check it: $BIN/orchctl doctor --home $ORCHARD_HOME"
