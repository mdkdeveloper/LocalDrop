#!/usr/bin/env bash
# Installs what build-linux.sh needs on Ubuntu/Debian: build packages, Rust, Flutter.
#   scripts/linux-setup.sh [flutter-version]
# Flutter goes to ~/flutter (FLUTTER_HOME to change); the version defaults to stable.
set -euo pipefail
FLUTTER_VERSION="${1:-stable}"
FLUTTER_HOME="${FLUTTER_HOME:-$HOME/flutter}"
SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO=sudo
export DEBIAN_FRONTEND=noninteractive
$SUDO apt-get update -q
$SUDO apt-get install -yq --no-install-recommends git curl ca-certificates unzip xz-utils \
  zip rsync clang cmake ninja-build pkg-config build-essential libgtk-3-dev liblzma-dev \
  libayatana-appindicator3-dev
if ! command -v cargo >/dev/null && [ ! -x "$HOME/.cargo/bin/cargo" ]; then
  curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
fi
if [ ! -x "$FLUTTER_HOME/bin/flutter" ]; then
  git clone -q --depth 1 -b "$FLUTTER_VERSION" https://github.com/flutter/flutter.git "$FLUTTER_HOME"
fi
"$FLUTTER_HOME/bin/flutter" config --no-analytics >/dev/null
"$FLUTTER_HOME/bin/flutter" precache --linux
echo "Done. Add to PATH: $FLUTTER_HOME/bin and \$HOME/.cargo/bin"
