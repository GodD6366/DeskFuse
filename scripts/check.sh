#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

printf '== swift ==\n'
swift --version

printf '== ui tokens ==\n'
"$ROOT_DIR/scripts/check-ui-tokens.sh"

printf '== repository checks ==\n'
python3 "$ROOT_DIR/scripts/check-repository.py" --worktree
retired_brand="$(python3 -c 'import json; print(json.load(open("config/previous-installation.json"))["name"])')"
python3 "$ROOT_DIR/scripts/check-branding.py" --forbidden "${RETIRED_BRAND:-$retired_brand}"

printf '== script tests ==\n'
python3 -m unittest discover -s "$ROOT_DIR/scripts/tests" -v

if command -v node >/dev/null 2>&1; then
  printf '== lan web pagination tests ==\n'
  node --test "$ROOT_DIR/Tests/LanWebPagination.test.mjs"
fi

# Loopback TCP/QUIC suites own real sockets and deadlines; running them in
# parallel oversubscribes the runner and turns timing assertions into flakes.
printf '== swift test ==\n'
swift test --no-parallel
