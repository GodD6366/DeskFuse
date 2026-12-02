#!/bin/bash
# DeskFuse v2 虚拟麦克风组件管理脚本（broker + LaunchDaemon + HAL driver）。
# 仅使用 macOS 系统自带工具，不依赖 Python 或 Xcode Command Line Tools。
# 安装时只迁移身份已校验的旧版 DeskFuse HAL 驱动。
set -euo pipefail

BROKER_DIR="/Library/PrivilegedHelperTools"
PLIST_DIR="/Library/LaunchDaemons"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"
STATE_DIR="/Library/Application Support/DeskFuseV2Audio"

BROKER_DEST="$BROKER_DIR/com.deskfuse.v2.audio.broker"
PLIST_DEST="$PLIST_DIR/com.deskfuse.v2.audio.broker.plist"
DRIVER_DEST="$HAL_DIR/DeskFuseV2AudioDriver.driver"
LEGACY_DRIVER_DEST="$HAL_DIR/DeskFuseMicrophone.driver"
META_DEST="$STATE_DIR/installed.build.json"

SERVICE_LABEL="com.deskfuse.v2.audio.broker"
SERVICE_TARGET="system/$SERVICE_LABEL"
DRIVER_ID="com.deskfuse.v2.audio.driver"
LEGACY_DRIVER_ID="com.deskfuse.microphone.driver"
READER_SERVICE="com.deskfuse.v2.audio.broker.coreaudio"

[[ "$EUID" == 0 ]] || { echo "需要管理员权限才能管理虚拟麦克风组件。" >&2; exit 1; }

reject_symlink() {
  local target="$1"
  if [[ -L "$target" ]]; then
    echo "安全校验失败：路径为符号链接，已取消操作：$target" >&2
    exit 1
  fi
}

verify_driver_bundle() {
  local bundle="$1"
  [[ -d "$bundle" && ! -L "$bundle" ]] || { echo "虚拟麦克风驱动目录无效：$bundle" >&2; exit 1; }
  local bid
  bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist" 2>/dev/null || true)"
  [[ "$bid" == "$DRIVER_ID" ]] || { echo "虚拟麦克风驱动身份不符（$bid），未作修改。" >&2; exit 1; }
}

verify_driver_reader_service() {
  local info="$1/Contents/Info.plist"
  local service
  service="$(/usr/libexec/PlistBuddy -c 'Print :AudioServerPlugIn_MachServices:0' "$info" 2>/dev/null || true)"
  if [[ "$service" != "$READER_SERVICE" ]] ||
    /usr/libexec/PlistBuddy -c 'Print :AudioServerPlugIn_MachServices:1' "$info" >/dev/null 2>&1; then
    echo "随包虚拟麦克风驱动未正确声明读取音频所需的服务，未作修改。请更新 DeskFuse 后重试。" >&2
    exit 1
  fi
}

is_legacy_driver() {
  local bundle="$LEGACY_DRIVER_DEST"
  local info="$bundle/Contents/Info.plist"
  local team="$1"
  [[ "$team" =~ ^[A-Z0-9]{10}$ ]] || return 1
  [[ -d "$bundle" && ! -L "$bundle" && ! -L "$bundle/Contents" && -f "$info" && ! -L "$info" ]] &&
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info" 2>/dev/null)" == "$LEGACY_DRIVER_ID" ]] &&
    /usr/bin/codesign --verify --deep --strict \
      -R="anchor apple generic and identifier \"$LEGACY_DRIVER_ID\" and certificate leaf[subject.OU] = \"$team\"" \
      "$bundle" >/dev/null 2>&1
}

verify_plist() {
  local plist="$1"
  [[ -f "$plist" && ! -L "$plist" ]] || { echo "服务配置文件无效：$plist" >&2; exit 1; }
  local label prog
  label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$plist" 2>/dev/null || true)"
  prog="$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$plist" 2>/dev/null || true)"
  [[ "$label" == "$SERVICE_LABEL" && "$prog" == "$BROKER_DEST" ]] || {
    echo "服务配置身份不符，未作修改。" >&2
    exit 1
  }
}

broker_loaded() {
  /bin/launchctl print "$SERVICE_TARGET" >/dev/null 2>&1
}

bootout_broker() {
  if ! broker_loaded; then return 0; fi
  /bin/launchctl bootout "$SERVICE_TARGET" || return 1
  local deadline=$((SECONDS + 10))
  while broker_loaded; do
    if (( SECONDS >= deadline )); then
      echo "音频服务尚未退出，未继续修改驱动。" >&2
      return 1
    fi
    /bin/sleep 0.2
  done
}

load_broker() {
  /bin/launchctl enable "$SERVICE_TARGET" && /bin/launchctl bootstrap system "$PLIST_DEST"
}

restart_coreaudiod() {
  /usr/bin/killall coreaudiod >/dev/null 2>&1 || {
    echo "无法重启系统音频服务。" >&2
    return 1
  }
}

wait_for_v2_input() {
  local previous_pid="$1"
  local deadline=$((SECONDS + 12))
  local current_pid
  while (( SECONDS < deadline )); do
    current_pid="$(/usr/bin/pgrep -x coreaudiod || true)"
    if [[ -z "$current_pid" ]]; then
      "$BROKER_DEST" --check-registered-input >/dev/null 2>&1 || true
    elif [[ "$current_pid" != "$previous_pid" ]] && broker_loaded &&
      "$BROKER_DEST" --check-registered-input >/dev/null 2>&1 &&
      [[ "$(/usr/bin/pgrep -x coreaudiod || true)" == "$current_pid" ]]; then
      return 0
    fi
    /bin/sleep 0.25
  done
  echo "系统重载后未注册 DeskFuse Mic，安装没有生效。" >&2
  return 1
}

ACTION="${1:-}"
case "$ACTION" in
  restart-audio)
    restart_coreaudiod
    echo "已重启系统音频服务。"
    exit 0
    ;;

  install)
    BROKER_SRC="${2:?missing broker source}"
    PLIST_SRC="${3:?missing plist source}"
    DRIVER_SRC="${4:?missing driver source}"
    RESTART="${5:-restart-audio}"
    [[ "$RESTART" == "restart-audio" || "$RESTART" == "no-restart" ]] || {
      echo "无效的音频服务重启选项：$RESTART" >&2
      exit 2
    }

    [[ -f "$BROKER_SRC" && ! -L "$BROKER_SRC" ]] || { echo "音频服务程序无效：$BROKER_SRC" >&2; exit 1; }
    verify_plist "$PLIST_SRC"
    verify_driver_bundle "$DRIVER_SRC"
    verify_driver_reader_service "$DRIVER_SRC"

    /usr/bin/codesign --verify --strict "$BROKER_SRC" >/dev/null 2>&1 || {
      echo "音频服务程序签名校验失败，已中止安装。" >&2
      exit 1
    }
    /usr/bin/codesign --verify --deep --strict "$DRIVER_SRC" >/dev/null 2>&1 || {
      echo "虚拟麦克风驱动签名校验失败，已中止安装。" >&2
      exit 1
    }

    /bin/mkdir -p "$BROKER_DIR" "$PLIST_DIR" "$HAL_DIR" "$STATE_DIR"
    /bin/chmod 0755 "$STATE_DIR"
    reject_symlink "$BROKER_DIR"
    reject_symlink "$PLIST_DIR"
    reject_symlink "$HAL_DIR"
    reject_symlink "$STATE_DIR"
    reject_symlink "$BROKER_DEST"
    reject_symlink "$PLIST_DEST"
    reject_symlink "$DRIVER_DEST"
    reject_symlink "$META_DEST"

    if [[ -e "$DRIVER_DEST" ]]; then verify_driver_bundle "$DRIVER_DEST"; fi
    if [[ -e "$PLIST_DEST" ]]; then verify_plist "$PLIST_DEST"; fi

    STAGE="$(/usr/bin/mktemp -d "$STATE_DIR/.install.XXXXXX")"
    BACKUP="$STAGE/backup"
    /bin/mkdir -p "$BACKUP"

    TRANSACTION=0
    BROKER_WAS_LOADED=0
    NEW_BROKER=0 NEW_PLIST=0 NEW_DRIVER=0 NEW_META=0
    HAS_META_SRC=0
    LEGACY_BACKED_UP=0
    AUDIO_RESTART_REQUESTED=0
    restore_item() {
      local backup="$1" destination="$2" replaced="$3"
      if [[ "$replaced" == 1 ]]; then /bin/rm -rf "$destination" || return 1; fi
      if [[ -e "$backup" ]]; then
        [[ ! -e "$destination" && ! -L "$destination" ]] || return 1
        /bin/mv "$backup" "$destination" || return 1
      fi
    }
    cleanup() {
      local status=$?
      if [[ "$TRANSACTION" == 1 ]]; then
        local restored=1
        restore_item "$BACKUP/legacy.driver" "$LEGACY_DRIVER_DEST" 0 || restored=0
        if bootout_broker; then
          restore_item "$BACKUP/broker" "$BROKER_DEST" "$NEW_BROKER" || restored=0
          restore_item "$BACKUP/plist" "$PLIST_DEST" "$NEW_PLIST" || restored=0
          restore_item "$BACKUP/driver" "$DRIVER_DEST" "$NEW_DRIVER" || restored=0
          restore_item "$BACKUP/installed.build.json" "$META_DEST" "$NEW_META" || restored=0
          if [[ "$restored" == 1 && "$BROKER_WAS_LOADED" == 1 ]]; then
            load_broker || restored=0
          fi
        else
          restored=0
        fi
        if [[ "$restored" == 0 ]]; then
          echo "无法恢复先前的音频组件，备份保留在：$BACKUP" >&2
          exit 1
        fi
        echo "已恢复安装前的组件。" >&2
        if [[ "$AUDIO_RESTART_REQUESTED" == 1 ]]; then
          restart_coreaudiod || echo "文件已恢复，请重启 Mac 以重新加载原驱动。" >&2
        fi
      fi
      /bin/rm -rf "$STAGE"
      exit "$status"
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    /bin/cp "$BROKER_SRC" "$STAGE/broker"
    /usr/sbin/chown root:wheel "$STAGE/broker"
    /bin/chmod 0755 "$STAGE/broker"
    /usr/bin/codesign --verify --strict "$STAGE/broker" >/dev/null 2>&1 || {
      echo "暂存音频服务程序签名校验失败。" >&2
      exit 1
    }

    /bin/cp "$PLIST_SRC" "$STAGE/plist"
    /usr/sbin/chown root:wheel "$STAGE/plist"
    /bin/chmod 0644 "$STAGE/plist"

    /usr/bin/ditto "$DRIVER_SRC" "$STAGE/DeskFuseV2AudioDriver.driver"
    verify_driver_reader_service "$STAGE/DeskFuseV2AudioDriver.driver"
    /usr/sbin/chown -R root:wheel "$STAGE/DeskFuseV2AudioDriver.driver"
    # HAL 插件由 _coreaudiod 加载，权限必须对所有用户可读可执行。
    /bin/chmod -R u=rwX,go=rX "$STAGE/DeskFuseV2AudioDriver.driver"
    /usr/bin/codesign --verify --deep --strict "$STAGE/DeskFuseV2AudioDriver.driver" >/dev/null 2>&1 || {
      echo "暂存虚拟麦克风驱动签名校验失败。" >&2
      exit 1
    }

    META_SRC="$(/usr/bin/dirname "$BROKER_SRC")/DeskFuseAudioBroker.build.json"
    if [[ -f "$META_SRC" && ! -L "$META_SRC" ]]; then
      /bin/cp "$META_SRC" "$STAGE/installed.build.json"
      /usr/sbin/chown root:wheel "$STAGE/installed.build.json"
      /bin/chmod 0644 "$STAGE/installed.build.json"
      HAS_META_SRC=1
    fi

    if broker_loaded; then BROKER_WAS_LOADED=1; fi
    bootout_broker
    TRANSACTION=1

    if [[ -e "$BROKER_DEST" ]]; then /bin/mv "$BROKER_DEST" "$BACKUP/broker"; fi
    if [[ -e "$PLIST_DEST" ]]; then /bin/mv "$PLIST_DEST" "$BACKUP/plist"; fi
    if [[ -e "$DRIVER_DEST" ]]; then /bin/mv "$DRIVER_DEST" "$BACKUP/driver"; fi
    if [[ -e "$META_DEST" ]]; then /bin/mv "$META_DEST" "$BACKUP/installed.build.json"; fi
    if [[ "$RESTART" == "restart-audio" && ( -e "$LEGACY_DRIVER_DEST" || -L "$LEGACY_DRIVER_DEST" ) ]]; then
      DRIVER_TEAM="$(/usr/bin/codesign -dv "$STAGE/DeskFuseV2AudioDriver.driver" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p' || true)"
      if is_legacy_driver "$DRIVER_TEAM"; then
        /bin/mv "$LEGACY_DRIVER_DEST" "$BACKUP/legacy.driver"
        LEGACY_BACKED_UP=1
      else
        echo "旧版驱动位置的身份或签名不符，已保留：$LEGACY_DRIVER_DEST" >&2
      fi
    fi

    /bin/mv "$STAGE/broker" "$BROKER_DEST"
    NEW_BROKER=1
    /bin/mv "$STAGE/plist" "$PLIST_DEST"
    NEW_PLIST=1
    /bin/mv "$STAGE/DeskFuseV2AudioDriver.driver" "$DRIVER_DEST"
    NEW_DRIVER=1
    if [[ "$HAS_META_SRC" == 1 ]]; then
      /bin/mv "$STAGE/installed.build.json" "$META_DEST"
      NEW_META=1
    fi

    if ! load_broker; then
      echo "安装后无法加载 DeskFuse 音频服务。" >&2
      exit 1
    fi
    if [[ "$RESTART" == "restart-audio" ]]; then
      PREVIOUS_AUDIO_PID="$(/usr/bin/pgrep -x coreaudiod || true)"
      restart_coreaudiod
      AUDIO_RESTART_REQUESTED=1
      wait_for_v2_input "$PREVIOUS_AUDIO_PID"
    fi
    TRANSACTION=0

    # 清理旧 CLI 事务留下的 journal（如有），避免干扰状态判断。
    /bin/rm -f "$STATE_DIR/journal.json"

    if [[ "$LEGACY_BACKED_UP" == 1 ]]; then echo "已移除旧版 DeskFuse 麦克风驱动。"; fi
    if [[ "$RESTART" == "restart-audio" ]]; then
      echo "虚拟麦克风组件已安装并重启系统音频服务。"
    else
      echo "虚拟麦克风组件已安装，重启 Mac 后生效。"
    fi
    ;;

  uninstall)
    RESTART="${2:-restart-audio}"
    [[ "$RESTART" == "restart-audio" || "$RESTART" == "no-restart" ]] || {
      echo "无效的音频服务重启选项：$RESTART" >&2
      exit 2
    }

    reject_symlink "$BROKER_DEST"
    reject_symlink "$PLIST_DEST"
    reject_symlink "$DRIVER_DEST"
    reject_symlink "$META_DEST"

    bootout_broker

    if [[ -e "$DRIVER_DEST" ]]; then
      verify_driver_bundle "$DRIVER_DEST"
      /bin/rm -rf "$DRIVER_DEST"
    fi
    if [[ -e "$PLIST_DEST" ]]; then
      verify_plist "$PLIST_DEST"
      /bin/rm -f "$PLIST_DEST"
    fi
    if [[ -e "$BROKER_DEST" ]]; then
      /bin/rm -f "$BROKER_DEST"
    fi
    /bin/rm -f "$STATE_DIR/journal.json" "$STATE_DIR/state.json" "$META_DEST"

    if [[ "$RESTART" == "restart-audio" ]]; then
      restart_coreaudiod
      echo "虚拟麦克风组件已卸载并重启系统音频服务。"
    else
      echo "虚拟麦克风组件已卸载，重启 Mac 后生效。"
    fi
    ;;

  *)
    echo "usage: manage-v2-audio.sh install BROKER PLIST DRIVER [restart-audio|no-restart] | uninstall [restart-audio|no-restart] | restart-audio" >&2
    exit 2
    ;;
esac
