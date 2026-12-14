#!/bin/zsh
# Builds Kinema.app from the Swift package. Usage: scripts/bundle.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
[[ "$CONFIG" == release || "$CONFIG" == debug ]] || { echo "Use debug or release." >&2; exit 2; }
swift build --disable-automatic-resolution -j 3 -c "$CONFIG" --product Kinema
BIN="$(swift build -j 3 -c "$CONFIG" --show-bin-path)/Kinema"

mkdir -p build
STAGING="$(mktemp -d "$PWD/build/.bundle.XXXXXX")"
trap 'rm -rf -- "$STAGING"' EXIT
APP="$STAGING/Kinema.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Kinema"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp LICENSE NOTICE "$APP/Contents/Resources/"
# A private identifier for test launches, so they never collide with an installed Kinema:
#   KINEMA_BUNDLE_ID=com.bsuite.kinema.dev scripts/bundle.sh debug
if [[ -n "${KINEMA_BUNDLE_ID:-}" ]]; then
    plutil -replace CFBundleIdentifier -string "$KINEMA_BUNDLE_ID" "$APP/Contents/Info.plist"
fi

ICON="$PWD/Design/AppIcon/final/Kinema.icon"
xcrun actool --compile "$STAGING" --app-icon Kinema --platform macosx \
    --minimum-deployment-target 26.0 --output-partial-info-plist "$STAGING/partial.plist" "$ICON"
cp "$STAGING/Assets.car" "$STAGING/Kinema.icns" "$APP/Contents/Resources/"
plutil -replace CFBundleIconName -string Kinema "$APP/Contents/Info.plist"
plutil -replace CFBundleIconFile -string Kinema "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"
xattr -cr "$APP"
codesign --force --sign - "$APP"
codesign --verify --strict --deep "$APP"

# Leave the previous build in place until the new app has passed verification.
if [[ -e build/Kinema.app ]]; then mv build/Kinema.app "$STAGING/previous.app"; fi
mv "$APP" build/Kinema.app
echo "Built build/Kinema.app"
