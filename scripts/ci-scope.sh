#!/usr/bin/env bash
# PRs only scan source. Manual runs select a tier. A missing or rewritten
# push base must never downgrade release validation.
set -euo pipefail
base="${1:-}"
event="${2:-push}"
if [[ "$event" == workflow_dispatch ]]; then
  case "${3:-full}" in
    build|interop|full) echo "mode=${3:-full}" ;;
    *) echo "Unknown CI mode" >&2; exit 1 ;;
  esac
  exit 0
fi
mode=full
if [[ "$event" == pull_request ]]; then
  mode=static
elif [[ "$base" =~ ^[0-9a-f]{40}$ ]] && git merge-base --is-ancestor "$base" HEAD 2>/dev/null; then
  if git diff --quiet "$base" HEAD -- VERSION release.json Package.swift 'Tests/DeskFuse*Tests/**'; then
    mode=build
    if ! git diff --quiet "$base" HEAD -- DeskFuseCore DeskFuseAppSupport Tests/WindowsInteropHarness native/windows; then
      mode=interop
    fi
  fi
fi
echo "mode=$mode"
if [[ "$mode" != full && "$base" =~ ^[0-9a-f]{40}$ ]]; then
  echo "scan_base=$base"
fi
