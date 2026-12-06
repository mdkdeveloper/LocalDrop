#!/usr/bin/env bash
# macOS release build, packed as dist/LocalDrop-<version>-macos.dmg (the app and a link
# to Applications).
#   scripts/build-macos.sh
# Needs a Mac with Xcode, Flutter and Rust. Signs the app and the DMG with the
# self-signed certificate from scripts/macos-make-cert.sh ("LocalDrop Self-Signed", or
# LOCALDROP_SIGN_IDENTITY), if it's in the keychain; otherwise the app keeps Xcode's
# ad-hoc signature. Neither is a Developer ID and the app isn't notarized, so Gatekeeper
# asks on first start (right click > Open).
source "$(dirname "$0")/_common.sh"
[ "$(uname)" = Darwin ] || { echo "Run on macOS." >&2; exit 1; }
need flutter "https://docs.flutter.dev/get-started/install/macos"
need cargo "https://rustup.rs"
cd "$APP"
flutter build macos --release
app="build/macos/Build/Products/Release/localdrop.app"

identity="${LOCALDROP_SIGN_IDENTITY:-LocalDrop Self-Signed}"
if security find-identity -v -p codesigning | grep -qF "\"$identity\""; then
  echo "Signing with \"$identity\"..."
  # Inside out: the frameworks first, then the app with its entitlements. No hardened
  # runtime: it's only needed for notarization, and its library validation wants a Team
  # ID, which a self-signed certificate doesn't have.
  find "$app/Contents/Frameworks" -maxdepth 1 \( -name '*.framework' -o -name '*.dylib' \) \
    -exec codesign --force --timestamp=none --sign "$identity" {} \;
  codesign --force --timestamp=none --sign "$identity" \
    --entitlements macos/Runner/Release.entitlements "$app"
  codesign --verify --deep --strict "$app"
  signed=1
else
  echo "warning: no \"$identity\" signing certificate, the app keeps the ad-hoc" \
    "signature (scripts/macos-make-cert.sh makes one)" >&2
  signed=
fi

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cp -R "$app" "$stage/LocalDrop.app"
ln -s /Applications "$stage/Applications"
out="$DIST/LocalDrop-$VERSION-macos.dmg"
rm -f "$out"
hdiutil create -volname "LocalDrop $VERSION" -srcfolder "$stage" -ov -format UDZO "$out"
[ -z "$signed" ] || codesign --force --timestamp=none --sign "$identity" "$out"
ls -l "$out"
open_dist
