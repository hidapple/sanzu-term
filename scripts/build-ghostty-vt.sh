#!/usr/bin/env bash
# Build libghostty-vt as an XCFramework from the Ghostty repo and vendor it
# into this project. Run inside `nix develop` (needs Zig 0.16.0 + Xcode).
set -euo pipefail

GHOSTTY_DIR="${GHOSTTY_DIR:-$HOME/dev/src/github.com/ghostty-org/ghostty}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ ! -d "$GHOSTTY_DIR" ]; then
  echo "error: Ghostty repo not found at $GHOSTTY_DIR (set GHOSTTY_DIR)" >&2
  exit 1
fi

(cd "$GHOSTTY_DIR" && zig build -Demit-lib-vt -Doptimize=ReleaseFast)

mkdir -p "$ROOT/Vendor"
rm -rf "$ROOT/Vendor/ghostty-vt.xcframework"
cp -R "$GHOSTTY_DIR/zig-out/lib/ghostty-vt.xcframework" "$ROOT/Vendor/"

echo "vendored: Vendor/ghostty-vt.xcframework (from $(git -C "$GHOSTTY_DIR" rev-parse --short HEAD))"
