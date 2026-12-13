#!/bin/bash
# Builds orchard, orchctl, orch-hook and Orchard.app in release mode and copies them to one folder.
# It starts nothing and installs no LaunchAgent. A second run gives the same result.
#
# Usage: ./scripts/install-local.sh [<target folder>]
#   <target folder>  default: ~/Applications/Orchard
#
# The script writes only these paths in the target folder:
#   orchard, orchctl, orch-hook, Orchard.app, and the marker file .orchard-install.
# The marker lists the items. ./scripts/uninstall-local.sh reads it and removes exactly these paths.
# The last line is `install-local.sh: OK (<target>)` or a line that starts with `install-local.sh: FAIL`.
set -euo pipefail

MARKER=".orchard-install"

fail() {
    echo "install-local.sh: FAIL ($1)" >&2
    exit 1
}

case "${1:-}" in
    -h|--help)
        sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    -*) fail "unknown option: $1" ;;
esac
[ "$#" -le 1 ] || fail "give at most one target folder"
TARGET="${1:-$HOME/Applications/Orchard}"
# A relative target is relative to the folder of the caller, not to the repo.
case "$TARGET" in
    /*) ;;
    *) TARGET="$PWD/$TARGET" ;;
esac
cd "$(dirname "$0")/.."

APP_NAME=Orchard.app
ITEMS=(orchard orchctl orch-hook "$APP_NAME")

# A folder that holds one of the items but no marker belongs to something else. Do not overwrite it.
if [ -d "$TARGET" ] && [ ! -f "$TARGET/$MARKER" ]; then
    for item in "${ITEMS[@]}"; do
        if [ -e "$TARGET/$item" ] || [ -L "$TARGET/$item" ]; then
            fail "$TARGET/$item exists, and $TARGET has no $MARKER file"
        fi
    done
fi

echo "install-local.sh: release build"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
./scripts/bundle.sh --no-build --config release --out build
APP="build/Orchard.app"

mkdir -p "$TARGET"
TARGET="$(cd "$TARGET" && pwd -P)"

# Copy each item to a stage folder in the target, so each move into place stays on one volume.
STAGE="$TARGET/.install-stage.$$"
cleanup() {
    if [ -d "$STAGE" ]; then
        rm -rf "${STAGE:?}"
    fi
}
trap cleanup EXIT
mkdir "$STAGE" "$STAGE/old"

# ditto keeps the signature, the modes and the extended attributes of the bundle.
ditto "$BIN_DIR/orchard" "$STAGE/orchard"
ditto "$BIN_DIR/orchctl" "$STAGE/orchctl"
ditto "$BIN_DIR/orch-hook" "$STAGE/orch-hook"
ditto "$APP" "$STAGE/$APP_NAME"

for item in "${ITEMS[@]}"; do
    codesign --verify --deep --strict "$STAGE/$item" || fail "the signature of $item does not verify"
done

# Write the marker before the items, so an interrupted install can still be removed.
{
    echo "# Written by scripts/install-local.sh. scripts/uninstall-local.sh removes these items of this folder."
    printf '%s\n' "${ITEMS[@]}"
} > "$TARGET/$MARKER"

# Replace each item. The old copy moves into the stage folder, and the cleanup removes it.
# A running orchard keeps its old binary until it restarts.
for item in "${ITEMS[@]}"; do
    if [ -e "$TARGET/$item" ] || [ -L "$TARGET/$item" ]; then
        mv "$TARGET/$item" "$STAGE/old/$item"
    fi
    mv "$STAGE/$item" "$TARGET/$item"
    echo "install-local.sh: wrote $TARGET/$item"
done

if pgrep -f "^$TARGET/" >/dev/null 2>&1; then
    echo "install-local.sh: note: a program of $TARGET runs. It keeps the old copy until you restart it."
fi

echo "install-local.sh: nothing started. Run $TARGET/orchard to start the daemon."
echo "install-local.sh: OK ($TARGET)"
