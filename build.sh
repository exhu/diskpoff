#!/bin/sh
# Builds diskpoff-tui with the current commit hash as its version.
# --release makes a size-optimized build without symbols.
# --small also packs relocations (DT_RELR, needs glibc >= 2.36), drops
# source code locations from panic messages, RUNPATH, build-id and the
# page-alignment gap. Runtime checks stay enabled.
set -eu
cd "$(dirname "$0")"
case "$#:${1-}" in
    0:) set -- ;;
    1:--release) set -- -o:size -extra-linker-flags:-s ;;
    1:--small) set -- -o:size -no-rpath -source-code-locations:none \
        "-extra-linker-flags:-s -Wl,-z,pack-relative-relocs -Wl,--build-id=none -Wl,-z,noseparate-code" ;;
    *) echo "Usage: $0 [--release | --small]" >&2; exit 2 ;;
esac
# --exclude='*' ignores tags, so the result is always a hash
version=$(git describe --always --dirty --exclude='*' 2>/dev/null || echo unknown)
mkdir -p build
odin build src -out:build/diskpoff-tui -define:VERSION="$version" "$@"
echo "Built build/diskpoff-tui ($version)"
