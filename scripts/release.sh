#!/bin/zsh
# Prepare local GitHub Release assets. No credentials, uploads or Git writes.
set -euo pipefail
cd "${0:A:h:h}"
[[ -z "${KINEMA_BUNDLE_ID:-}" ]] || { echo "Unset KINEMA_BUNDLE_ID for a release." >&2; exit 2; }
scripts/bundle.sh release
APP="build/Kinema.app"
BIN="$APP/Contents/MacOS/Kinema"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
NAME="Kinema-$VERSION-arm64.zip"
WORK="$(mktemp -d "$PWD/build/.release.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

# Keep symbols on the build Mac, outside the signed bundle and download.
dsymutil "$BIN" -o "$WORK/Kinema.dSYM"
codesign --remove-signature "$BIN"
strip -S -x "$BIN"
xattr -cr "$APP"
codesign --force --sign - "$APP"
scripts/verify-release.sh "$APP"
uuid="$(dwarfdump --uuid "$BIN" | awk '{print $2}')"
[[ -n "$uuid" && "$uuid" == "$(dwarfdump --uuid "$WORK/Kinema.dSYM" | awk '{print $2}')" ]] || {
    echo "The debug symbols do not match the release binary." >&2
    exit 1
}
ditto -c -k --norsrc --keepParent "$APP" "$WORK/$NAME"
ditto -x -k "$WORK/$NAME" "$WORK/unpacked"
scripts/verify-release.sh "$WORK/unpacked/Kinema.app"
(cd "$WORK" && shasum -a 256 "$NAME" > "$NAME.sha256" && shasum -a 256 -c "$NAME.sha256")
scripts/source-release.py
(cd build && shasum -a 256 -c "Kinema-$VERSION-source.zip.sha256")
if [[ -d build/Kinema.dSYM ]]; then mv build/Kinema.dSYM "$WORK/previous.dSYM"; fi
mv "$WORK/Kinema.dSYM" "$WORK/$NAME" "$WORK/$NAME.sha256" build/
echo "Built build/$NAME"
