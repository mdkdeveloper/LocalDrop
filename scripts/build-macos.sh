#!/usr/bin/env bash
# macOS release build, packed as dist/LocalDrop-<version>-macos.dmg (the app and a link
# to Applications).
#   scripts/build-macos.sh
# Needs a Mac with Xcode, Flutter and Rust. The app isn't signed with a Developer ID or
# notarized yet, so Gatekeeper asks on first start (right click > Open).
source "$(dirname "$0")/_common.sh"
[ "$(uname)" = Darwin ] || { echo "Run on macOS." >&2; exit 1; }
need flutter "https://docs.flutter.dev/get-started/install/macos"
need cargo "https://rustup.rs"
cd "$APP"
flutter build macos --release
app="build/macos/Build/Products/Release/localdrop.app"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cp -R "$app" "$stage/LocalDrop.app"
ln -s /Applications "$stage/Applications"
out="$DIST/LocalDrop-$VERSION-macos.dmg"
rm -f "$out"
hdiutil create -volname "LocalDrop $VERSION" -srcfolder "$stage" -ov -format UDZO "$out"
ls -l "$out"
open_dist
