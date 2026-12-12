#!/usr/bin/env bash
# Cross-build the native Windows client and publish a portable ZIP. No signing,
# installer or Windows-side runtime download is performed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
PREFIX="$HERE/third_party/openssl-win64"
BUILD="$HERE/build/windows-x64"
ARTIFACTS="$HERE/artifacts"
VERSION="$(tr -d '[:space:]' < "$REPO/VERSION" 2>/dev/null || echo dev)"

if [[ ! -f "$PREFIX/lib64/libssl.a" || ! -f "$PREFIX/lib64/libcrypto.a" ]]; then
  echo "error: run native/windows/scripts/build-openssl-win.sh first" >&2
  exit 1
fi
cmake -S "$HERE" -B "$BUILD" \
  -DCMAKE_TOOLCHAIN_FILE="$HERE/cmake/toolchain-mingw64.cmake" \
  -DCMAKE_BUILD_TYPE=Release \
  -DOPENSSL_ROOT_DIR="$PREFIX"
cmake --build "$BUILD" -j"$(sysctl -n hw.logicalcpu 2>/dev/null || echo 4)"

rm -rf "$ARTIFACTS/DeskFuse-Windows-x64"
mkdir -p "$ARTIFACTS/DeskFuse-Windows-x64"
if command -v x86_64-w64-mingw32-strip >/dev/null; then
  x86_64-w64-mingw32-strip -s "$BUILD/DeskFuseWin.exe" -o "$ARTIFACTS/DeskFuse-Windows-x64/DeskFuseWin.exe"
  x86_64-w64-mingw32-strip -s "$BUILD/DeskFuseSelfTest.exe" -o "$ARTIFACTS/DeskFuse-Windows-x64/DeskFuseSelfTest.exe"
else
  cp "$BUILD/DeskFuseWin.exe" "$ARTIFACTS/DeskFuse-Windows-x64/"
  cp "$BUILD/DeskFuseSelfTest.exe" "$ARTIFACTS/DeskFuse-Windows-x64/"
fi
cp "$HERE/README.md" "$ARTIFACTS/DeskFuse-Windows-x64/README.md"
cat > "$ARTIFACTS/DeskFuse-Windows-x64/THIRD_PARTY_NOTICES.txt" <<'NOTICE'
DeskFuse Windows preview
OpenSSL 3.5.4 is statically linked for TLS 1.3, P-256 and SHA-256.
OpenSSL is licensed under the Apache License 2.0:
https://www.openssl.org/source/license.html
SQLite 3.54.1 is statically linked for the Windows clipboard history database.
SQLite is dedicated to the public domain:
https://www.sqlite.org/copyright.html
NOTICE
(cd "$ARTIFACTS" && rm -f DeskFuse-Windows-x64.zip && zip -q -r DeskFuse-Windows-x64.zip DeskFuse-Windows-x64)
echo "artifact: $ARTIFACTS/DeskFuse-Windows-x64.zip"
shasum -a 256 "$ARTIFACTS/DeskFuse-Windows-x64.zip"
