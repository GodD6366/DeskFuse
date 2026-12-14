#!/usr/bin/env bash
# Compare the entire push or PR against its base. A missing base (manual run,
# new branch or rewritten history) must never downgrade release validation.
set -euo pipefail
base="${1:-}"
mode=full
if [[ "$base" =~ ^[0-9a-f]{40}$ ]] && git merge-base --is-ancestor "$base" HEAD 2>/dev/null; then
  if git diff --quiet "$base" HEAD -- VERSION release.json Package.swift 'Tests/DeskFuse*Tests/**'; then
    mode=build
    if ! git diff --quiet "$base" HEAD -- DeskFuseCore DeskFuseAppSupport Tests/WindowsInteropHarness native/windows; then
      mode=interop
    fi
  fi
fi
echo "mode=$mode"
if [[ "$mode" != full ]]; then
  echo "scan_base=$base"
fi
