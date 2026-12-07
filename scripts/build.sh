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

edition="开发版"
[[ "$lan" == 1 ]] && edition="局域网版"

# 终端里经 build-tui.py 渲染成阶段进度条，完整日志写入 artifacts/build.log；管道/CI 下原样输出。
os_name="$(uname -s)"
case "$os_name" in
  Darwin)
    py=(python3)
    script="$ROOT_DIR/interop/build-native-dev-app.py"
    platform="macOS"
    ;;
  MINGW*|MSYS*|CYGWIN*)
    # Windows 上 WindowsApps 的 python3 可能是商店空壳，优先选择能正常执行的真实 Python 3。
    if command -v python >/dev/null 2>&1 && python -c "import sys; assert sys.version_info >= (3, 10)" >/dev/null 2>&1; then
      py=(python)
    elif command -v python3 >/dev/null 2>&1 && python3 -c "import sys; assert sys.version_info >= (3, 10)" >/dev/null 2>&1; then
      py=(python3)
    elif command -v py >/dev/null 2>&1 && py -3 -c "import sys; assert sys.version_info >= (3, 10)" >/dev/null 2>&1; then
      py=(py -3)
    else
      echo "error: Python 3.10+ not found on Windows PATH" >&2
      exit 1
    fi
    script="$ROOT_DIR/interop/build-windows-native-app.py"
    platform="Windows"
    ;;
  *)
    echo "error: build.sh supports macOS and Windows (got: $os_name)" >&2
    exit 1
    ;;
esac

exec "${py[@]}" "$ROOT_DIR/scripts/build-tui.py" --title "DeskFuse · $platform $edition" -- \
  "${py[@]}" "$script" ${args[@]+"${args[@]}"} ${passthrough[@]+"${passthrough[@]}"}
