#!/usr/bin/env bash
# 把 design/ui-v2 的 HTML 稿渲染成 2x PNG。
# 只在本地开发用：依赖本机 Google Chrome，不参与构建、发布或 CI。
set -euo pipefail
cd "$(dirname "$0")"

CHROME="${CHROME_BIN:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
[ -x "$CHROME" ] || { echo "找不到 Chrome，可用 CHROME_BIN 指定路径" >&2; exit 1; }

mkdir -p screens
PROFILE="$(mktemp -d)"
trap 'rm -rf "$PROFILE"' EXIT

shot() { # name width height
  "$CHROME" --headless=new --disable-gpu --hide-scrollbars \
    --force-device-scale-factor=2 --user-data-dir="$PROFILE" \
    --window-size="$2,$3" --screenshot="$PWD/screens/$1.png" \
    "file://$PWD/$1.html" >/dev/null 2>&1
  echo "screens/$1.png"
}

shot 01-devices-light 960 720
shot 02-devices-dark 960 720
shot 03-pairing 960 720
shot 04-clipboard 960 720
shot 05-menubar 460 560
shot 06-empty 960 720
