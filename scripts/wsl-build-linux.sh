#!/usr/bin/env bash
# Run by build-linux-wsl.bat inside WSL: copies the working tree into the Linux file
# system (building on /mnt is slow and would mix Windows and Linux build files), builds
# there with build-linux.sh and copies the packages back into dist/.
#   scripts/wsl-build-linux.sh [--setup [flutter-version]]
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${LOCALDROP_WSL_WORK:-$HOME/LocalDrop-build}"
export PATH="${FLUTTER_HOME:-$HOME/flutter}/bin:$HOME/.cargo/bin:$PATH"
if [ "${1:-}" = "--setup" ]; then
  bash "$SRC/scripts/linux-setup.sh" "${2:-stable}"
fi
command -v flutter >/dev/null || {
  echo "No Flutter in WSL. Run: scripts\build-linux-wsl.bat --setup" >&2; exit 1; }
mkdir -p "$WORK"
rsync -a --delete --exclude '.git/' --exclude 'target/' --exclude 'dist/' \
  --exclude 'app/build/' --exclude '.dart_tool/' --exclude 'app/android/key.properties' \
  --exclude '*.jks' "$SRC/" "$WORK/"
LOCALDROP_NO_OPEN=1 bash "$WORK/scripts/build-linux.sh"
mkdir -p "$SRC/dist"
cp "$WORK"/dist/LocalDrop-*-linux-x64.{tar.gz,AppImage} "$SRC/dist/"
echo "Copied to dist/"
