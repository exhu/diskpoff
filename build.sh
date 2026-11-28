#!/bin/sh
# Builds diskpoff-tui with the current commit hash as its version.
# --release makes a size-optimized build without symbols.
set -eu
cd "$(dirname "$0")"
case "$#:${1-}" in
    0:) set -- ;;
    1:--release) set -- -o:size -extra-linker-flags:-s ;;
    *) echo "Usage: $0 [--release]" >&2; exit 2 ;;
esac
# --exclude='*' ignores tags, so the result is always a hash
version=$(git describe --always --dirty --exclude='*' 2>/dev/null || echo unknown)
mkdir -p build
odin build src -out:build/diskpoff-tui -define:VERSION="$version" "$@"
echo "Built build/diskpoff-tui ($version)"
