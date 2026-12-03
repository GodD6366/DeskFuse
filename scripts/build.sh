#!/usr/bin/env bash
# Build the native DeskFuse app.
#
#   scripts/build.sh          开发版：只构建 artifacts/v2-native/DeskFuse Native Dev.app，不安装、不启动。
#   scripts/build.sh --lan    局域网内部版：build_number 自动递增 → 签名 → 停掉正在运行的
#                             /Applications/DeskFuse.app → 原子替换 → 重新启动，
#                             并在 dist/<版本>-build<号>/ 产出 DeskFuse-<版本>-build<号>-<架构>.zip（加 --no-zip 跳过）。
#
# 其余参数原样传给 interop/build-native-dev-app.py，例如：
#   scripts/build.sh --lan --no-zip
#   scripts/build.sh --lan --allow-adhoc-production   # 没有 .codesign-identity 时临时 ad-hoc 签名
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: build.sh must run on macOS" >&2
  exit 1
fi

usage() {
  sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

lan=0
passthrough=()
for arg in "$@"; do
  case "$arg" in
    -h|--help) usage 0 ;;
    --lan) lan=1 ;;
    *) passthrough+=("$arg") ;;
  esac
done

args=()
if [[ "$lan" == 1 ]]; then
  # --lan 已隐含生产 Bundle ID 与 lan 更新通道；--auto 负责停止旧进程、安装并重新启动。
  args+=(--lan --auto)
fi

exec python3 "$ROOT_DIR/interop/build-native-dev-app.py" \
  ${args[@]+"${args[@]}"} ${passthrough[@]+"${passthrough[@]}"}
