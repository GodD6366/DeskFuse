#!/usr/bin/env bash
# Cross-build the OpenSSL runtime used by the Windows client. The result is
# git-ignored and statically linked into dfw_native.dll and DeskFuseSelfTest.exe.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-3.5.4}"
PREFIX="$HERE/third_party/openssl-win64"
WORK="$HERE/third_party/build"
ARCHIVE="$WORK/openssl-$VERSION.tar.gz"
SOURCE="$WORK/openssl-$VERSION"

if [[ -f "$PREFIX/lib64/libssl.a" && -f "$PREFIX/lib64/libcrypto.a" ]]; then
  echo "OpenSSL for Windows already present at $PREFIX"
  exit 0
fi
command -v x86_64-w64-mingw32-g++ >/dev/null || {
  echo "error: x86_64-w64-mingw32-g++ is required (brew install mingw-w64)" >&2
  exit 1
}
mkdir -p "$WORK"
if [[ ! -f "$ARCHIVE" ]]; then
  curl -L --fail --silent --show-error \
    -o "$ARCHIVE" \
    "https://github.com/openssl/openssl/releases/download/openssl-$VERSION/openssl-$VERSION.tar.gz"
fi
rm -rf "$SOURCE"
tar -xzf "$ARCHIVE" -C "$WORK"
cd "$SOURCE"
./Configure mingw64 --cross-compile-prefix=x86_64-w64-mingw32- \
  no-shared no-tests no-apps no-docs --prefix="$PREFIX"
make -j"$(sysctl -n hw.logicalcpu 2>/dev/null || echo 4)"
make install_sw
echo "installed OpenSSL $VERSION to $PREFIX"
