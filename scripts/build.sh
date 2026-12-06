#!/usr/bin/env bash
# Build the native DeskFuse app (macOS & Windows).
#
#   scripts/build.sh          开发版：只构建到 artifacts/v2-native/，不安装、不启动。
#   scripts/build.sh --lan    局域网内部版：build_number 自动递增 → 停掉正在运行的本地安装版
#                             （macOS: /Applications/DeskFuse.app；Windows: %LOCALAPPDATA%\Programs\DeskFuse）
#                             → 原子替换 → 重新启动，并在 dist/<版本>-build<号>/ 产出
#                             DeskFuse-<版本>-build<号>-<架构>.zip（加 --no-zip 跳过）。
#
# 其余参数原样传给对应平台构建脚本（interop/build-native-dev-app.py 或 interop/build-windows-native-app.py），例如：
#   scripts/build.sh --lan --no-zip
#   scripts/build.sh --lan --allow-adhoc-production   # macOS 没有 .codesign-identity 时临时 ad-hoc 签名
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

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
  # --lan 已隐含生产标识与 lan 更新通道；--auto 负责停止旧进程、原子替换本地安装并重新启动。
  args+=(--lan --auto)
fi

os_name="$(uname -s)"
case "$os_name" in
  Darwin)
    exec python3 "$ROOT_DIR/interop/build-native-dev-app.py" \
      ${args[@]+"${args[@]}"} ${passthrough[@]+"${passthrough[@]}"}
    ;;
  MINGW*|MSYS*|CYGWIN*)
    # Windows 上 WindowsApps 的 python3 可能是商店空壳，优先选择能正常执行的真实 Python 3。
    py_cmd=""
    if command -v python >/dev/null 2>&1 && python -c "import sys; assert sys.version_info >= (3, 10)" >/dev/null 2>&1; then
      py_cmd="python"
    elif command -v python3 >/dev/null 2>&1 && python3 -c "import sys; assert sys.version_info >= (3, 10)" >/dev/null 2>&1; then
      py_cmd="python3"
    elif command -v py >/dev/null 2>&1 && py -3 -c "import sys; assert sys.version_info >= (3, 10)" >/dev/null 2>&1; then
      exec py -3 "$ROOT_DIR/interop/build-windows-native-app.py" \
        ${args[@]+"${args[@]}"} ${passthrough[@]+"${passthrough[@]}"}
    else
      echo "error: Python 3.10+ not found on Windows PATH" >&2
      exit 1
    fi
    exec "$py_cmd" "$ROOT_DIR/interop/build-windows-native-app.py" \
      ${args[@]+"${args[@]}"} ${passthrough[@]+"${passthrough[@]}"}
    ;;
  *)
    echo "error: build.sh supports macOS and Windows (got: $os_name)" >&2
    exit 1
    ;;
esac
