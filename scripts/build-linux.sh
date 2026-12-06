#!/usr/bin/env bash
# Linux release build (x64), packed twice:
#   dist/LocalDrop-<version>-linux-x64.tar.gz    the bundle, run as ./localdrop
#   dist/LocalDrop-<version>-linux-x64.AppImage  one file, run as it is
#   scripts/build-linux.sh [--no-appimage]
# Run on Linux; from Windows use build-linux-wsl.bat. Packages it needs:
# scripts/linux-setup.sh. appimagetool is fetched on first use into
# ~/.cache/localdrop (APPIMAGETOOL to use another one).
source "$(dirname "$0")/_common.sh"
need flutter "Run scripts/linux-setup.sh"
need cargo "Run scripts/linux-setup.sh"
APPIMAGE=1; [ "${1:-}" = "--no-appimage" ] && APPIMAGE=""
ID=dev.localdrop.localdrop
cd "$APP"
flutter build linux --release
bundle="$APP/build/linux/x64/release/bundle"
out="$DIST/LocalDrop-$VERSION-linux-x64.tar.gz"
# The bundle runs from where it is unpacked: ./localdrop. data/icons and
# data/$ID.desktop are for the desktop entry (the app copies them into
# ~/.local/share when it starts) and for packages that install into /usr/share.
tar -C "$bundle" --transform "s,^\.,LocalDrop-$VERSION," -czf "$out" .
ls -l "$out"

if [ -n "$APPIMAGE" ]; then
  tool="${APPIMAGETOOL:-$HOME/.cache/localdrop/appimagetool-x86_64.AppImage}"
  if [ ! -x "$tool" ]; then
    mkdir -p "$(dirname "$tool")"
    curl -fL -o "$tool.part" \
      https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage
    chmod +x "$tool.part" && mv "$tool.part" "$tool"
  fi
  # AppDir: the bundle as it is in usr/lib/localdrop, started by AppRun; the desktop
  # entry and icon at the top, where appimagetool and desktop integration look.
  appdir="$APP/build/linux/x64/release/AppDir"
  rm -rf "$appdir"
  mkdir -p "$appdir/usr/lib/localdrop" "$appdir/usr/share"
  cp -a "$bundle/." "$appdir/usr/lib/localdrop/"
  cp -a "$bundle/data/icons" "$appdir/usr/share/"
  cp "$bundle/data/$ID.desktop" "$appdir/"
  cp "$bundle/data/icons/hicolor/256x256/apps/$ID.png" "$appdir/$ID.png"
  ln -s "$ID.png" "$appdir/.DirIcon"
  cat > "$appdir/AppRun" <<'EOF'
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
exec "$HERE/usr/lib/localdrop/localdrop" "$@"
EOF
  chmod +x "$appdir/AppRun"
  img="$DIST/LocalDrop-$VERSION-linux-x64.AppImage"
  rm -f "$img"
  # Extracts itself instead of mounting: WSL and containers often have no FUSE.
  APPIMAGE_EXTRACT_AND_RUN=1 ARCH=x86_64 "$tool" --no-appstream "$appdir" "$img"
  ls -l "$img"
fi
open_dist
