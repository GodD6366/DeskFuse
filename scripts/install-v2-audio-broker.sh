#!/usr/bin/env bash
# Compatibility entry point. The lifecycle tool now owns broker, LaunchDaemon
# plist, and HAL driver as one receipt-backed transaction. --confirm-install
# maps to --confirm; it never implies --apply, so launchctl and coreaudiod stay
# untouched unless the caller also passes --apply. With no arguments this
# wrapper runs the read-only plan.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARGS=()

for argument in "$@"; do
  case "$argument" in
    --confirm-install)
      ARGS+=("--confirm")
      ;;
    *)
      ARGS+=("$argument")
      ;;
  esac
done

if [[ ${#ARGS[@]} -eq 0 ]]; then
  exec /usr/bin/python3 "$ROOT/scripts/v2-audio.py" plan
fi
exec /usr/bin/python3 "$ROOT/scripts/v2-audio.py" install "${ARGS[@]}"
