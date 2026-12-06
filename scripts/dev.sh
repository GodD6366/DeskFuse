#!/usr/bin/env bash
# 开发循环：监听源码变更 → 增量构建 → 重启开发版 App。
#
#   scripts/dev.sh             构建并启动开发版，然后监听改动，保存即重建重启（Ctrl-C 退出并关闭 App）
#   scripts/dev.sh --once      只构建并启动一次，不监听
#   scripts/dev.sh --no-launch 只监听并构建，不自动启动/重启 App
#
# 使用正式 Bundle com.deskfuse.app 与 .codesign-identity 团队签名（debug 配置、update-channel=development），
# 因此直接读写正式数据、Keychain 和已授予的系统权限（TCC）。产物在 artifacts/v2-native/DeskFuse.app，
# 不会改动 /Applications/DeskFuse.app 本身；启动前会先退出正在运行的已安装版（同一数据目录不能双开），
# Ctrl-C 退出时若它原本在运行则自动重新打开。
# 构建失败时保留上一版正在运行的 App，修好后保存即可自动重试。
# 说明：每次变更都会重启进程，窗口状态不保留；音频驱动 / helper 的改动同样会被重新打包。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: dev.sh must run on macOS" >&2
  exit 1
fi

once=0
launch=1
for arg in "$@"; do
  case "$arg" in
    --once) once=1 ;;
    --no-launch) launch=0 ;;
    -h|--help) sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

WATCH_PATHS=(
  Package.swift
  COpus CSQLite CAudioRing
  DeskFuseCore DeskFuseAppSupport DeskFuseOCR DeskFuseOCRWorker DeskFuseClipboardWorker
  DeskFuseApp DeskFuseHIDRecoveryHelper DeskFuseUpdateHelper DeskFuseMigrationTool DeskFuseRemoteAppDock
  AudioBroker AudioDriver resources config
)
POLL_INTERVAL="${DESKFUSE_DEV_POLL_INTERVAL:-1}"
DEV_BUNDLE="$ROOT_DIR/artifacts/v2-native/DeskFuse.app"
INSTALLED_APP="/Applications/DeskFuse.app"

source "$ROOT_DIR/scripts/macos-app-lifecycle.sh"
installed_was_running=0
if pgrep -f "$INSTALLED_APP/Contents/MacOS/" >/dev/null 2>&1; then
  installed_was_running=1
fi

STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/deskfuse-dev.XXXXXX")"
STAMP="$STATE_DIR/stamp"

cleanup() {
  rm -rf "$STATE_DIR"
  if [[ "$once" == 0 && "$launch" == 1 ]]; then
    deskfuse_stop_for_install "deskfuse-app" || true
    if [[ "$installed_was_running" == 1 && -d "$INSTALLED_APP" ]]; then
      echo "dev: restoring $INSTALLED_APP"
      deskfuse_open_installed_app "$INSTALLED_APP" || true
    fi
  fi
}
trap cleanup EXIT
trap 'echo; echo "dev: stopped"; exit 0' INT TERM

changed_files() {
  local existing=() path
  for path in "${WATCH_PATHS[@]}"; do
    [[ -e "$path" ]] && existing+=("$path")
  done
  find "${existing[@]}" -type f -newer "$STAMP" \
    ! -name '.DS_Store' ! -name '*.swp' ! -name '*~' ! -path '*/.build/*' 2>/dev/null
}

build_once() {
  # 正式 Bundle ID + 团队签名 + debug 配置：共用正式数据与权限，且保持增量构建速度；
  # 显式加 --no-install，确保不覆写 /Applications/DeskFuse.app（避免把 lan 通道覆盖成 development）。
  local build_args=(--production --configuration debug --channel development --no-zip --no-install)
  if [[ "$launch" == 1 ]]; then
    build_args+=(--auto) # 停掉旧进程、替换 bundle、重新启动
  fi
  # 先落时间戳：构建期间再次保存的文件会触发下一轮，而不是被吞掉。
  touch "$STAMP"
  local started=$SECONDS
  if python3 "$ROOT_DIR/interop/build-native-dev-app.py" ${build_args[@]+"${build_args[@]}"}; then
    echo "dev: ✓ build ok ($((SECONDS - started))s) — $(date +%H:%M:%S)"
    return 0
  fi
  echo "dev: ✗ build failed ($((SECONDS - started))s) — 修复后保存即可自动重试" >&2
  return 1
}

touch -t 197001010000 "$STAMP"
if [[ "$launch" == 1 ]]; then
  # 与已安装版共用数据目录和端口，必须先退出它再启动开发构建。
  deskfuse_stop_for_install "deskfuse-app"
fi
build_once || { [[ "$once" == 1 ]] && exit 1; }
[[ "$once" == 1 ]] && exit 0

echo "dev: watching ${#WATCH_PATHS[@]} paths (Ctrl-C to quit)"
while true; do
  sleep "$POLL_INTERVAL"
  changes="$(changed_files | head -n 5 || true)"
  [[ -z "$changes" ]] && continue
  sleep 0.3 # 合并编辑器保存时的连续写入
  echo "dev: change detected:"
  echo "$changes" | sed 's/^/  /'
  build_once || true
done
