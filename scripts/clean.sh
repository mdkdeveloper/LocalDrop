#!/usr/bin/env bash
# Clears build caches. Use it when a build fails inside Flutter's own sources or after
# switching Flutter versions.
#   scripts/clean.sh          app/build, app/.dart_tool, generated plugin files
#                             (flutter clean), then flutter pub get
#   scripts/clean.sh --all    also Rust's target/ (slow to rebuild) and dist/
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
case "${1:-}" in
  ""|--all) ;;
  *) echo "Unknown option $1. Use --all." >&2; exit 1 ;;
esac
(cd "$ROOT/app" && flutter clean && flutter pub get)
if [ "${1:-}" = "--all" ]; then
  (cd "$ROOT" && cargo clean)
  rm -rf "$ROOT/dist"
  echo "Removed target/ and dist/"
fi
echo "Clean."
