#!/usr/bin/env bash
# Linux release build (x64), packed as dist/LocalDrop-<version>-linux-x64.tar.gz.
#   scripts/build-linux.sh
# Run on Linux; from Windows use build-linux-wsl.bat. Packages it needs:
# scripts/linux-setup.sh.
source "$(dirname "$0")/_common.sh"
need flutter "Run scripts/linux-setup.sh"
need cargo "Run scripts/linux-setup.sh"
cd "$APP"
flutter build linux --release
bundle=build/linux/x64/release/bundle
out="$DIST/LocalDrop-$VERSION-linux-x64.tar.gz"
# The bundle runs from where it is unpacked: ./localdrop. data/icons and
# data/dev.localdrop.localdrop.desktop are for installing into /usr/share.
tar -C "$bundle" --transform "s,^\.,LocalDrop-$VERSION," -czf "$out" .
ls -l "$out"
open_dist
