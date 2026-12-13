#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
BUILD="$HERE/build/protocol"
cd "$REPO"

cmake -S "$HERE" -B "$BUILD" -DCMAKE_BUILD_TYPE=Debug
cmake --build "$BUILD" -j"$(sysctl -n hw.logicalcpu 2>/dev/null || echo 4)" --target dfw-tests deskfuse-devhost
ctest --test-dir "$BUILD" --output-on-failure

swift build --product deskfuse-windows-interop
BIN="$(swift build --show-bin-path)"
python3 "$HERE/scripts/test-protocol.py" "$BIN/deskfuse-windows-interop" "$BUILD/deskfuse-devhost"
