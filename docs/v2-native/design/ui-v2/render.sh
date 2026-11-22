#!/usr/bin/env bash
# 把 design/ui-v2 的稿子渲染成 PNG：iPhone 2x，Mac 桌面 1x。
# 只在本地开发用：依赖本机 Google Chrome，不参与构建、发布或 CI。
set -euo pipefail
cd "$(dirname "$0")"

CHROME="${CHROME_BIN:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
[ -x "$CHROME" ] || { echo "找不到 Chrome，可用 CHROME_BIN 指定路径" >&2; exit 1; }

mkdir -p screens
PROFILE="$(mktemp -d)"
trap 'rm -rf "$PROFILE"' EXIT

shot() { # source  output  width  height  scale
  "$CHROME" --headless=new --disable-gpu --hide-scrollbars \
    --force-device-scale-factor="$5" --user-data-dir="$PROFILE" \
    --window-size="$3,$4" --screenshot="$PWD/screens/$2.png" \
    "file://$PWD/$1" >/dev/null 2>&1
  echo "screens/$2.png"
}

shot ios/m1-devices.html   m1-devices   393  852 2
shot ios/m2-clipboard.html m2-clipboard 393  852 2
shot ios/m3-pairing.html   m3-pairing   393  852 2
shot ios/m4-settings.html  m4-settings  393  852 2
shot mac/d1-devices.html   d1-devices   1440 900 1
shot mac/d2-clipboard.html d2-clipboard 1440 900 1
shot mac/d3-pairing.html   d3-pairing   1440 900 1
shot mac/d4-menubar.html   d4-menubar   1440 900 1
