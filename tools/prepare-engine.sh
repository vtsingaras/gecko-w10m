#!/bin/bash
# The Gecko submodule stays pinned to the upstream port. Apply the local
# build changes without requiring a second public fork of the Gecko tree.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
engine="$root/engine/firefox"
patch="$root/patches/dual-arch-uwp.patch"
if git -C "$engine" apply --reverse --check "$patch" 2>/dev/null; then
  exit 0
fi
git -C "$engine" apply --check "$patch"
git -C "$engine" apply "$patch"\n