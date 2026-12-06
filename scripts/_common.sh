# Shared by the build-*.sh scripts: paths, the version from app/pubspec.yaml, helpers.
# Sourced, not run.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/app"
DIST="$ROOT/dist"
# "version: 0.1.0+1" -> 0.1.0
VERSION="$(sed -n 's/^version: *\([0-9.]*\).*/\1/p' "$APP/pubspec.yaml")"
[ -n "$VERSION" ] || { echo "No version in app/pubspec.yaml" >&2; exit 1; }
mkdir -p "$DIST"

# rustup's default bin dir, for shells opened before Rust was installed.
[ -d "$HOME/.cargo/bin" ] && case ":$PATH:" in *":$HOME/.cargo/bin:"*) ;; *) PATH="$HOME/.cargo/bin:$PATH" ;; esac

need() {
  command -v "$1" >/dev/null 2>&1 || { echo "Needs $1 on PATH. $2" >&2; exit 1; }
}

# Opens dist/ in the file manager at the end of a build. LOCALDROP_NO_OPEN=1 skips it
# (CI, or build-linux.sh inside WSL, where build-linux-wsl.bat opens it on Windows).
open_dist() {
  [ -z "${LOCALDROP_NO_OPEN:-}" ] || return 0
  if [ "$(uname)" = Darwin ]; then
    open "$DIST"
  elif grep -qi microsoft /proc/version 2>/dev/null && command -v explorer.exe >/dev/null; then
    (cd "$DIST" && explorer.exe . || true)
  elif [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] && command -v xdg-open >/dev/null; then
    xdg-open "$DIST" >/dev/null 2>&1 &
  fi
}
