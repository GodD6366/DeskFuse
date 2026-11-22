#!/usr/bin/env bash
# 把 design/ui-v2 的 Mac 稿子渲染成 PNG（1440×900 桌面，1.5x）。
# 只在本地开发用：依赖本机 Google Chrome，不参与构建、发布或 CI。
set -euo pipefail
cd "$(dirname "$0")"

CHROME="${CHROME_BIN:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
[ -x "$CHROME" ] || { echo "找不到 Chrome，可用 CHROME_BIN 指定路径" >&2; exit 1; }

mkdir -p screens
PROFILE="$(mktemp -d)"
trap 'rm -rf "$PROFILE"' EXIT

shot() { # source output
  "$CHROME" --headless=new --disable-gpu --hide-scrollbars \
    --force-device-scale-factor=1.5 --user-data-dir="$PROFILE" \
    --window-size=1440,900 --screenshot="$PWD/screens/$2.png" \
    "file://$PWD/mac/$1.html" >/dev/null 2>&1
  echo "screens/$2.png"
}

shot d1-clipboard d1-clipboard
shot d2-input     d2-input
shot d3-devices   d3-devices
shot d4-transfers d4-transfers
shot d5-settings  d5-settings
shot d6-menubar   d6-menubar
