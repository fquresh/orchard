#!/bin/bash
# Removes what ./scripts/install-local.sh wrote, and nothing else.
# It prints each path before it removes it.
#
# Usage: ./scripts/uninstall-local.sh [--dry-run] [<target folder>]
#   --dry-run        Print the paths. Remove nothing.
#   <target folder>  default: ~/Applications/Orchard
#
# The script needs the marker file .orchard-install in the target folder.
# It removes only the items that the marker lists and that are on its own list, then the marker.
# It removes the folder only when the folder is then empty.
# It does not touch the daemon home ~/.orchard. Stop orchard before you run it.
# The last line is `uninstall-local.sh: OK (<target>)` or a line that starts with `uninstall-local.sh: FAIL`.
set -euo pipefail

# Only remove entries listed in the installation marker.
ITEMS=(orchard orchctl orch-hook Orchard.app)
MARKER=".orchard-install"

fail() {
    echo "uninstall-local.sh: FAIL ($1)" >&2
    exit 1
}

DRY_RUN="false"
TARGET=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN="true"; shift ;;
        -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) fail "unknown option: $1" ;;
        *)
            [ -z "$TARGET" ] || fail "give at most one target folder"
            TARGET="$1"
            shift
            ;;
    esac
done
TARGET="${TARGET:-$HOME/Applications/Orchard}"

[ -d "$TARGET" ] || fail "$TARGET is not a folder"
TARGET="$(cd "$TARGET" && pwd -P)"
[ -f "$TARGET/$MARKER" ] || fail "$TARGET has no $MARKER file: nothing to remove, or install-local.sh did not write this folder"

# A program that runs from the folder must stop first.
RUNNING="$(pgrep -fl "^$TARGET/" || true)"
if [ -n "$RUNNING" ]; then
    echo "$RUNNING" >&2
    fail "a program of $TARGET runs. Stop it by its PID first"
fi

# Take each name of the marker that is also on the fixed list. Ignore each other line.
REMOVE=()
while IFS= read -r line; do
    for item in "${ITEMS[@]}"; do
        if [ "$line" = "$item" ]; then
            REMOVE+=("$item")
        fi
    done
done < "$TARGET/$MARKER"

for item in ${REMOVE[@]+"${REMOVE[@]}"}; do
    path="$TARGET/$item"
    if [ -e "$path" ] || [ -L "$path" ]; then
        echo "uninstall-local.sh: remove $path"
        if [ "$DRY_RUN" = "false" ]; then
            rm -rf "${path:?}"
        fi
    fi
done

echo "uninstall-local.sh: remove $TARGET/$MARKER"
if [ "$DRY_RUN" = "false" ]; then
    rm -f "${TARGET:?}/$MARKER"
    # rmdir removes the folder only when it is empty.
    if rmdir "$TARGET" 2>/dev/null; then
        echo "uninstall-local.sh: removed the empty folder $TARGET"
    else
        echo "uninstall-local.sh: kept $TARGET (it holds other files)"
    fi
else
    echo "uninstall-local.sh: dry run, nothing removed"
fi

echo "uninstall-local.sh: OK ($TARGET)"
