#!/usr/bin/env bash
# Cross-build the Windows native core. The Windows UI is built separately by
# native/windows/scripts/package-windows.ps1 from the WinUI 3 project.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="$HERE/third_party/openssl-win64"
BUILD="$HERE/build/windows-x64"

if [[ ! -f "$PREFIX/lib64/libssl.a" || ! -f "$PREFIX/lib64/libcrypto.a" ]]; then
  echo "error: run native/windows/scripts/build-openssl-win.sh first" >&2
  exit 1
fi

cmake -S "$HERE" -B "$BUILD" \
  -DCMAKE_TOOLCHAIN_FILE="$HERE/cmake/toolchain-mingw64.cmake" \
  -DCMAKE_BUILD_TYPE=Release \
  -DOPENSSL_ROOT_DIR="$PREFIX"
cmake --build "$BUILD" -j"$(sysctl -n hw.logicalcpu 2>/dev/null || echo 4)" \
  --target dfw_native DeskFuseSelfTest

echo "native core: $BUILD/libdfw_native.dll"
echo "self-test: $BUILD/DeskFuseSelfTest.exe"
shasum -a 256 "$BUILD/libdfw_native.dll" "$BUILD/DeskFuseSelfTest.exe"
