#!/usr/bin/env bash
# Android release builds: one APK per CPU and the Play bundle, into dist/.
#   scripts/build-android.sh [--apk-only]
# Signed with the release key from app/android/key.properties or LOCALDROP_KEYSTORE*
# (docs/release.md#android), otherwise with the debug key.
source "$(dirname "$0")/_common.sh"
need flutter "https://docs.flutter.dev/get-started/install"
cd "$APP"
if [ ! -f android/key.properties ] && [ -z "${LOCALDROP_KEYSTORE:-}" ]; then
  echo "warning: no release key, signing with the debug key (not for Play)" >&2
fi
flutter build apk --release --split-per-abi
for f in build/app/outputs/flutter-apk/app-*-release.apk; do
  abi="$(basename "$f" | sed 's/^app-\(.*\)-release\.apk$/\1/')"
  cp "$f" "$DIST/LocalDrop-$VERSION-android-$abi.apk"
done
if [ "${1:-}" != "--apk-only" ]; then
  flutter build appbundle --release
  cp build/app/outputs/bundle/release/app-release.aab "$DIST/LocalDrop-$VERSION-android.aab"
fi
ls -l "$DIST"/LocalDrop-"$VERSION"-android*
open_dist
