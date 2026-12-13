#!/usr/bin/env python3
"""Check the public Git index/checkout boundary and local Markdown links (offline)."""
from pathlib import Path
import argparse
import hashlib
import re
import json
import sys
import tomllib
import urllib.parse

from repository_files import source_files

ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worktree", action="store_true", help="include untracked source and pending deletions without staging")
    args = parser.parse_args()
    files = source_files(worktree=args.worktree)
    errors = []
    forbidden = ("artifacts/", "target/", "dist/", ".agents/", ".codex/", "docs/archive/", "docs/history/", "design/iterations/", "design/current/archive/", ".antigravitycli/", "design/atelier/", "design/proposals/", "resources/generated/")
    allowed_symlinks = {"COpus/vendor"}
    # Vendored SQLite amalgamation and the website 60s launch film (capped at
    # 25 MiB in scripts/film/build.sh) are fixed large assets; keep the 5 MiB
    # limit for all other tracked files.
    allowed_large_sources = {
        "native/windows/third_party/sqlite/sqlite3.c",
        "web/public/assets/deskfuse-intro-v3.mp4",
    }
    secret_patterns = [r"-----BEGIN (?:RSA |EC |OPENSSH |ENCRYPTED )?PRIVATE KEY-----", r"\bAKIA[0-9A-Z]{16}\b", r"\bgh[pousr]_[A-Za-z0-9]{30,}\b", r"\bgithub_pat_[A-Za-z0-9_]{40,}\b"]
    for name in sorted(files):
        path = ROOT / name
        if (name.startswith(forbidden) or "/target/" in name or name.endswith((".p12", ".p8", ".pfx", ".keychain-db", ".DS_Store"))
                or name in {"CLAUDE.md", "docs/INPUT_DATAGRAM_PLAN.md", "docs/NATIVE_MIGRATION.md", "skills-lock.json", "node", ".codesign-identity", "identity.key", "signing-key.hex", "scripts/probe-finder-applescript.sh", "scripts/probe-finder-directory.py"}
                or any(part in {".build", ".swiftpm", "__pycache__"} for part in path.parts)
                or path.name in {".env", "identity.key", "signing-key.hex"}
                or (path.name.startswith(".env.") and path.name != ".env.example")):
            errors.append(f"excluded local file is tracked: {name}")
        if path.is_symlink():
            if name not in allowed_symlinks or not path.resolve().is_relative_to(ROOT) or not path.resolve().exists():
                errors.append(f"symlink or external path cannot be published: {name}")
            continue
        if not path.resolve().is_relative_to(ROOT):
            errors.append(f"symlink or external path cannot be published: {name}")
            continue
        if not path.is_file():
            errors.append(f"tracked file missing: {name}")
            continue
        raw = path.read_bytes()
        if len(raw) > 5 * 1024 * 1024 and name not in allowed_large_sources:
            errors.append(f"file exceeds 5 MiB public-source limit: {name}")
        if "\0" in raw[:8192].decode("utf-8", errors="ignore"):
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        if any(re.search(pattern, text) for pattern in secret_patterns):
            errors.append(f"possible credential found (content not printed): {name}")
        if path.suffix == ".md":
            if re.search(r"/Users/[\w.-]+/|(?:chang|godd)@10\.", text):
                errors.append(f"personal machine reference in public document: {name}")
            for link in re.findall(r"!?\[[^\]]*\]\(([^\s)]+)(?:\s+[^)]*)?\)", text):
                parsed = urllib.parse.urlsplit(link)
                if parsed.scheme or link.startswith(("#", "//")):
                    continue
                target = (path.parent / urllib.parse.unquote(parsed.path)).resolve()
                if not target.is_relative_to(ROOT) or not target.exists():
                    errors.append(f"broken local link: {name} -> {link}")
                elif target.is_file() and target.relative_to(ROOT).as_posix() not in files:
                    errors.append(f"local link target excluded from Git: {name} -> {link}")
    version_file = ROOT / "VERSION"
    if not version_file.is_file() or not re.fullmatch(r"\d+\.\d+\.\d+", version_file.read_text().strip()):
        errors.append("VERSION file missing or not X.Y.Z")
    if not (ROOT / "Package.swift").is_file():
        errors.append("Package.swift missing at repository root")
    if errors:
        print("\n".join(f"error: {e}" for e in errors), file=sys.stderr)
        return 1
    print(f"Public repository checks passed ({len(files)} files); heuristic scan is not a full credential audit.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
