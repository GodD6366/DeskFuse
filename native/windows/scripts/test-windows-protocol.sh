#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
cd "$REPO"
swift build --product deskfuse-windows-interop
BIN="$(swift build --show-bin-path)"
cmake -S "$HERE" -B "$HERE/build/protocol" -DCMAKE_BUILD_TYPE=Debug >/dev/null
cmake --build "$HERE/build/protocol" -j"$(sysctl -n hw.logicalcpu 2>/dev/null || echo 4)" --target deskfuse-devhost >/dev/null
python3 "$HERE/scripts/test-protocol.py" "$BIN/deskfuse-windows-interop" "$HERE/build/protocol/deskfuse-devhost"
