#!/bin/bash
# Build, install the login service, and open the dashboard for the current user.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "$#" -ne 0 ]; then
    echo "Usage: ./scripts/setup.sh" >&2
    exit 64
fi
if pgrep -u "$(id -u)" -x OrchardApp >/dev/null; then
    echo "Quit Orchard before installing the update. Your coding agents can keep running." >&2
    exit 1
fi
if [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]; then
    echo "Orchard needs macOS 26 or later." >&2
    exit 1
fi
if ! xcrun --find swift >/dev/null 2>&1; then
    echo "Install the Command Line Tools with xcode-select --install, then run this script again." >&2
    exit 1
fi
target="$HOME/Applications/Orchard"
./scripts/install-local.sh "$target"
./scripts/install-daemon.sh --from "$target"
open "$target/Orchard.app"
