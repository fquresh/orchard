#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
    echo 'Usage: ./scripts/package-dmg.sh [--no-build] [--out <dir>]' >&2
    exit 2
}

OUT_DIR=dist
DO_BUILD=true
while [ "$#" -gt 0 ]; do
    case "$1" in
        --out) [ -n "${2:-}" ] || usage; OUT_DIR="$2"; shift 2 ;;
        --no-build) DO_BUILD=false; shift ;;
        *) usage ;;
    esac
done

VERSION=""
if [ -f VERSION ]; then
    VERSION="$(tr -d '[:space:]' < VERSION)"
fi
VERSION="${VERSION:-0.2.0}"

if [ "$DO_BUILD" = true ]; then
    swift build -c release
fi
./scripts/bundle.sh --no-build --config release --out build
BIN="$(swift build -c release --show-bin-path)"

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/orchard-dmg.XXXXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
ditto build/Orchard.app "$STAGE/Orchard.app"
ln -s /Applications "$STAGE/Applications"
mkdir "$STAGE/CLI"
for tool in orchard orchctl orch-hook; do
    if [ -f "$BIN/$tool" ]; then
        ditto "$BIN/$tool" "$STAGE/CLI/$tool"
        # The standalone tools are outside the app's signature.
        if [ -n "${ORCHARD_SIGN_IDENTITY:-}" ]; then
            codesign --force --options runtime --timestamp --sign "$ORCHARD_SIGN_IDENTITY" "$STAGE/CLI/$tool"
        fi
    fi
done

cat > "$STAGE/Install.txt" <<'INSTALL'
Drag Orchard.app to Applications and open it.

If you already have the Orchard monitor running, the app connects automatically.
Otherwise, copy the CLI folder to ~/OrchardCLI and run this in Terminal:
  ~/OrchardCLI/orchard --foreground
Leave that terminal open. Press Control-C to stop the monitor.

Optional: add ~/OrchardCLI to PATH to use orchctl and orch-hook.
For a login service, stop the foreground monitor and run this from the
matching checkout of https://github.com/fquresh/orchard:
  ./scripts/install-daemon.sh --from ~/OrchardCLI
INSTALL

mkdir -p "$OUT_DIR"
DMG="$OUT_DIR/Orchard-$VERSION.dmg"
hdiutil create -volname "Orchard" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
if [ -n "${ORCHARD_SIGN_IDENTITY:-}" ]; then
    codesign --force --timestamp --sign "$ORCHARD_SIGN_IDENTITY" "$DMG"
fi
if [ -n "${ORCHARD_NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$ORCHARD_NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
fi
shasum -a 256 "$DMG"
echo "package-dmg.sh: OK ($DMG)"
