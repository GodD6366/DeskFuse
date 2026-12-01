#!/bin/bash
# Phase 0A model evidence only: never captures/injects input or touches v1 runtime.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

if [[ $# -gt 1 || "${1:-}" == "--help" ]]; then
    echo "Usage: $0 [new-evidence-directory]"
    echo "Default: artifacts/v2-native/input-<UTC timestamp>; refuses nonempty output directories."
    exit 0
fi

evidence_dir="${1:-$repo_root/artifacts/v2-native/input-$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "$evidence_dir"
evidence_dir="$(cd "$evidence_dir" && pwd)"
if [[ -n "$(ls -A "$evidence_dir")" ]]; then
    echo "Evidence directory must be empty: $evidence_dir" >&2
    exit 2
fi

{
    date -u +%Y-%m-%dT%H:%M:%SZ
    sw_vers
    uname -m
    xcode-select -p
    xcodebuild -version
    xcrun --sdk macosx --show-sdk-version
    swift --version
    git rev-parse HEAD
    git status --short -- Package.swift DeskFuseCore DeskFuseApp interop docs/v2-native
} > "$evidence_dir/environment.txt" 2>&1

python3 - "$repo_root" "$evidence_dir/source-sha256.txt" <<'PY'
import hashlib
import pathlib
import subprocess
import sys

root = pathlib.Path(sys.argv[1])
sources = subprocess.check_output(
    ["rg", "--files", "DeskFuseCore", "DeskFuseApp", "DeskFuseAppSupport", "Tests", "-g", "*.swift"], cwd=root, text=True
).splitlines()
sources.append("interop/run-native-input-poc.sh")
with open(sys.argv[2], "w") as out:
    for source in sorted(sources):
        out.write(f"{hashlib.sha256((root / source).read_bytes()).hexdigest()}  {source}\n")
PY

echo "Running Swift 6 input tests..."
if ! swift test --package-path . > "$evidence_dir/swift-test.log" 2>&1; then
    tail -80 "$evidence_dir/swift-test.log" >&2
    exit 1
fi

echo "Running release-mode fault model..."
if ! swift run --package-path . --configuration release deskfuse-input-poc \
    > "$evidence_dir/input-report.json" 2> "$evidence_dir/swift-build.log"; then
    cat "$evidence_dir/swift-build.log" >&2
    cat "$evidence_dir/input-report.json" >&2
    exit 1
fi

python3 - "$evidence_dir/input-report.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    report = json.load(source)
assert report["scope"] == "deterministic-input-model-only"
assert report["protocolFrozen"] is False
assert report["osInjectionPerformed"] is False
scenarios = report["scenarios"]
assert len(scenarios) == 6 and all(s["passed"] is True for s in scenarios), report
print(f"{len(scenarios)}/{len(scenarios)} model scenarios passed; no OS injection or interoperability acceptance.")
PY

shasum -a 256 -c "$evidence_dir/source-sha256.txt" > "$evidence_dir/source-verification.log"
echo "Evidence: $evidence_dir"
