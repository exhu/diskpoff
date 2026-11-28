#!/bin/sh
# Builds diskpoff-tui with the current commit hash as its version.
set -eu
cd "$(dirname "$0")"
# --exclude='*' ignores tags, so the result is always a hash
version=$(git describe --always --dirty --exclude='*' 2>/dev/null || echo unknown)
mkdir -p build
odin build src -out:build/diskpoff-tui -define:VERSION="$version"
echo "Built build/diskpoff-tui ($version)"
