#!/usr/bin/env bash
# Signing helpers shared by packaging. Source after scripts/codesign-identity.sh.
# Developer ID builds use a secure timestamp and hardened runtime so notarytool
# can accept the product. Ad-hoc and Apple Development keep the existing flags.

deskfuse_resolve_signing_kind() {
  if [[ "${CODESIGN_IDENTITY}" == "-" ]]; then
    SIGNING_KIND=ad-hoc
    return 0
  fi
  local listing name_line
  listing="$(security find-identity -v -p codesigning)" || return 1
  name_line="$(printf '%s\n' "$listing" | awk -v requested="$CODESIGN_IDENTITY" '
    /^[[:space:]]*[0-9]+\)/ {
      hash=$2; name=$0; sub(/^[^"]*"/, "", name); sub(/".*$/, "", name)
      if (hash == toupper(requested) || name == requested) { print name; exit }
    }')"
  case "$name_line" in
    "Developer ID Application:"*) SIGNING_KIND=developer-id ;;
    "Apple Development:"*) SIGNING_KIND=apple-development ;;
    *)
      echo "error: unrecognized codesign identity: ${name_line:-$CODESIGN_IDENTITY}" >&2
      return 1
      ;;
  esac
}

deskfuse_codesign() {
  if [[ "$#" -lt 1 ]]; then
    echo "error: deskfuse_codesign requires a target" >&2
    return 2
  fi
  # bash 3.2 + set -u treats an empty "${array[@]}" as unbound. Build one
  # argv that always has the codesign prefix so helpers with no extra flags
  # (update helper) do not abort after input-service signs.
  local target i
  local -a cmd
  target="${!#}"
  if [[ "${SIGNING_KIND:-}" == "developer-id" ]]; then
    cmd=(codesign --force --strict --timestamp --options runtime)
  else
    cmd=(codesign --force --strict --timestamp=none)
  fi
  i=1
  while [[ "$i" -lt "$#" ]]; do
    cmd+=("${!i}")
    i=$((i + 1))
  done
  cmd+=(--sign "$CODESIGN_IDENTITY" "$target")
  "${cmd[@]}"
}

# A locked Mac session or a locked login keychain makes every codesign call
# fail with errSecInternalComponent, because the private key needs an interactive
# keychain approval. That used to surface only after the native build, as a bare
# "packaging failed in stage bundle" line. Probe once and name the real cause.
deskfuse_verify_signing_access() {
  if [[ "${CODESIGN_IDENTITY}" == "-" || "${DESKFUSE_SKIP_SIGNING_PREFLIGHT:-0}" == "1" ]]; then
    return 0
  fi
  local probe_dir probe reason hint ioreg_dump keychain_state
  probe_dir="$(mktemp -d "${TMPDIR:-/tmp}/deskfuse-signing-probe.XXXXXX")" || return 1
  probe="$probe_dir/probe"
  # Any unsigned Mach-O proves key access; a copy keeps build outputs untouched.
  if ! cp /usr/bin/true "$probe" 2>/dev/null; then
    rm -rf "$probe_dir"
    return 1
  fi
  if codesign --force --strict --timestamp=none --sign "$CODESIGN_IDENTITY" "$probe" 2>"$probe_dir/stderr"; then
    rm -rf "$probe_dir"
    return 0
  fi
  reason="$(grep -E 'errSec|error|not allowed' "$probe_dir/stderr" | tail -n 1 | sed 's/^[^:]*: //')"
  if [[ -z "$reason" ]]; then
    reason="$(tail -n 1 "$probe_dir/stderr")"
  fi
  rm -rf "$probe_dir"
  # Capture full output instead of piping into grep -q: pipefail would otherwise
  # turn a matching pipeline into a failure via the writer's SIGPIPE.
  ioreg_dump="$(ioreg -n Root -d1 -a 2>/dev/null | tr -d ' \n\t' || true)"
  keychain_state="$(security show-keychain-info 2>&1 || true)"
  if [[ "$ioreg_dump" == *"<key>CGSSessionScreenIsLocked</key><true/>"* ]]; then
    hint="the macOS session is screen-locked, so the keychain cannot ask for approval; unlock the Mac and re-run"
  elif [[ "$keychain_state" == *"User interaction is not allowed"* ]]; then
    hint="the login keychain is locked; run 'security unlock-keychain ~/Library/Keychains/login.keychain-db' in a terminal and enter your login password"
  else
    hint="the private key needs a keychain approval that cannot be shown; sign once by hand and choose Always Allow, or import a keychain prepared with 'security set-key-partition-list' (scripts/import-developer-id.sh)"
  fi
  {
    echo "error: cannot sign with ${CODESIGN_IDENTITY} (${SIGNING_KIND:-unknown signing kind})"
    echo "  codesign: $reason"
    echo "  cause: $hint"
    echo "  Skip this preflight with DESKFUSE_SKIP_SIGNING_PREFLIGHT=1."
  } >&2
  return 1
}

deskfuse_write_signing_status() {
  local directory="$1"
  local notarized="${2:-false}"
  mkdir -p "$directory"
  printf '%s\n%s\n' "$SIGNING_KIND" "$notarized" > "$directory/.signing"
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    {
      printf 'DESKFUSE_SIGNING=%s\n' "$SIGNING_KIND"
      printf 'DESKFUSE_NOTARIZED=%s\n' "$notarized"
    } >> "$GITHUB_ENV"
  fi
}

deskfuse_notarize_credentials_ready() {
  if [[ -n "${APPLE_API_KEY:-}" && -n "${APPLE_API_KEY_ID:-}" && -n "${APPLE_API_ISSUER:-}" ]]; then
    return 0
  fi
  if [[ -n "${APPLE_ID:-}" && -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" && -n "${APPLE_TEAM_ID:-}" ]]; then
    return 0
  fi
  return 1
}
