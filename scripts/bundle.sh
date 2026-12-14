#!/bin/bash
# Wraps the SwiftPM binary into build/Orchard.app and verifies its signature.
# Set ORCHARD_SIGN_IDENTITY for Developer ID signing. The default is ad hoc.
# It needs Command Line Tools only. It does not need Xcode.app.
#
# Usage: ./scripts/bundle.sh [--config release|debug] [--no-build] [--out <dir>]
#
#   --no-build   Use the binary that is in .build already.
# The last line is `bundle.sh: OK (<path>)`.
set -euo pipefail
cd "$(dirname "$0")/.."

PRODUCT="OrchardApp"
# The bundle identifier of the app.
IDENTIFIER="dev.orchard.app"
CONFIG="release"
OUT_DIR="build"
DO_BUILD="true"
# The minimum system of the package.
MIN_MACOS="26.0"
VERSION=""
if [ -f VERSION ]; then
    VERSION="$(tr -d '[:space:]' < VERSION)"
fi
VERSION="${VERSION:-0.2.0}"

while [ $# -gt 0 ]; do
    case "$1" in
        --config) CONFIG="$2"; shift 2 ;;
        --no-build) DO_BUILD="false"; shift ;;
        --out) OUT_DIR="$2"; shift 2 ;;
        *) echo "bundle.sh: unknown option: $1" >&2; exit 2 ;;
    esac
done

if [ "$DO_BUILD" = "true" ]; then
    swift build -c "$CONFIG" --product "$PRODUCT"
fi

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BINARY="$BIN_DIR/$PRODUCT"
if [ ! -x "$BINARY" ]; then
    echo "bundle.sh: binary not found: $BINARY" >&2
    exit 1
fi

APP="$OUT_DIR/Orchard.app"
STAGE="$OUT_DIR/.$PRODUCT.app.stage"

# Build the bundle in a stage folder. Move it into place when it is complete.
mkdir -p "$OUT_DIR"
if [ -e "$STAGE" ]; then
    mv "$STAGE" "$STAGE.old.$$"
fi
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"

cp "$BINARY" "$STAGE/Contents/MacOS/$PRODUCT"

# SwiftPM puts the resources of each target in <Package>_<Target>.bundle beside the binary.
# Contents/Resources is the only place that codesign accepts for them.
# The `Bundle.module` accessor of SwiftPM does NOT look there, so project code must not call it.
# Project code must look in `Bundle.main.resourceURL`.
for resource_bundle in "$BIN_DIR"/*.bundle; do
    [ -e "$resource_bundle" ] || continue
    cp -R "$resource_bundle" "$STAGE/Contents/Resources/"
done

# An app icon is optional. `iconutil` makes the .icns file. `actool` is not in Command Line Tools.
ICON_KEY=""
if [ -f "Resources/AppIcon.icns" ]; then
    cp "Resources/AppIcon.icns" "$STAGE/Contents/Resources/AppIcon.icns"
    ICON_KEY="    <key>CFBundleIconFile</key>
    <string>AppIcon</string>"
fi

for template_icon in Resources/MenuBarIconTemplate*.png; do
    [ -f "$template_icon" ] || continue
    cp "$template_icon" "$STAGE/Contents/Resources/"
done

cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$PRODUCT</string>
    <key>CFBundleIdentifier</key>
    <string>$IDENTIFIER</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Orchard</string>
    <key>CFBundleDisplayName</key>
    <string>Orchard</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>$MIN_MACOS</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHighResolutionCapable</key>
    <true/>
$ICON_KEY
</dict>
</plist>
PLIST

printf 'APPL????' > "$STAGE/Contents/PkgInfo"
plutil -lint "$STAGE/Contents/Info.plist"

if [ -n "${ORCHARD_SIGN_IDENTITY:-}" ]; then
    codesign --force --deep --options runtime --timestamp --sign "$ORCHARD_SIGN_IDENTITY" --identifier "$IDENTIFIER" "$STAGE"
else
    codesign --force --deep --sign - --identifier "$IDENTIFIER" "$STAGE"
fi
codesign --verify --deep --strict --verbose=2 "$STAGE"

# The signature must carry the bundle identifier.
SIGNED_ID="$(codesign --display --verbose=2 "$STAGE" 2>&1 | sed -n 's/^Identifier=//p')"
if [ "$SIGNED_ID" != "$IDENTIFIER" ]; then
    echo "bundle.sh: the signature has identifier '$SIGNED_ID', not '$IDENTIFIER'" >&2
    exit 1
fi

# Put the new bundle in place. Keep the previous bundle as a backup. Delete nothing.
if [ -e "$APP" ]; then
    mkdir -p "$OUT_DIR/previous"
    mv "$APP" "$OUT_DIR/previous/$PRODUCT.$(date +%Y%m%d-%H%M%S).$$.app"
fi
mv "$STAGE" "$APP"

echo "bundle.sh: OK ($APP)"
