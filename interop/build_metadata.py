"""Release metadata shared by the native development build entry points."""

import json
from pathlib import Path
import subprocess
import uuid


def resolve_source_commit(repo_root: Path) -> str | None:
    """Return `<sha>` (or `<sha>-dirty` if uncommitted changes exist), or None if unavailable."""
    try:
        sha = subprocess.check_output(
            ["git", "rev-parse", "HEAD"],
            cwd=repo_root,
            text=True,
            encoding="utf-8",
            errors="replace",
            stderr=subprocess.DEVNULL,
        ).strip().lower()
    except Exception:
        return None
    if not sha:
        return None
    try:
        status = subprocess.check_output(
            ["git", "status", "--porcelain"],
            cwd=repo_root,
            text=True,
            encoding="utf-8",
            errors="replace",
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        return sha
    return f"{sha}-dirty" if status.strip() else sha


def with_source_commit(descriptor: dict[str, object], repo_root: Path) -> dict[str, object]:
    result = dict(descriptor)
    commit = resolve_source_commit(repo_root)
    if commit:
        result["commit"] = commit
    return result


def read_workspace_release_base(repo_root: Path, version_fallback: str) -> dict[str, object]:
    release_json = repo_root / "release.json"
    if release_json.is_file():
        try:
            payload = json.loads(release_json.read_text(encoding="utf-8"))
            version = str(payload.get("version", "")).strip()
            build_number = int(payload.get("build_number", 0))
            release_id = str(payload.get("release_id", "")).strip().lower()
            if version and build_number > 0 and release_id:
                return {
                    "version": version,
                    "build_number": build_number,
                    "release_id": release_id,
                }
        except Exception:
            pass
    return {
        "version": version_fallback or "0.0.0",
        "build_number": 1,
        "release_id": str(uuid.uuid4()),
    }


def read_installed_build_number(release_json: Path) -> int:
    if not release_json.is_file():
        return 0
    try:
        payload = json.loads(release_json.read_text(encoding="utf-8-sig"))
        if not isinstance(payload, dict):
            return 0
        raw_build = payload.get("build_number", 0)
        if isinstance(raw_build, bool):
            return 0
        build_number = int(raw_build)
        return build_number if build_number > 0 else 0
    except Exception:
        return 0


def write_release_metadata(
    resources_dir: Path,
    release_descriptor: dict[str, object],
    channel: str,
    *,
    repo_root: Path,
) -> dict[str, object]:
    descriptor = dict(release_descriptor)
    if not descriptor.get("commit"):
        descriptor = with_source_commit(descriptor, repo_root=repo_root)
    (resources_dir / "release.json").write_text(
        json.dumps(descriptor, indent=2) + "\n",
        encoding="utf-8",
        newline="\n",
    )
    (resources_dir / "update-channel").write_text(f"{channel}\n", encoding="utf-8", newline="\n")
    return descriptor
