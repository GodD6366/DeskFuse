"""Generate a fixed NSIS removal list from the published build, never from user input."""
from pathlib import Path
import sys


def render(stage: Path) -> str:
    paths = sorted(stage.rglob("*"))
    files, directories = [], []
    for path in paths:
        relative = path.relative_to(stage)
        name = str(relative).replace("/", "\\")
        if (path.is_symlink() or getattr(path, "is_junction", lambda: False)()
                or any(c in name for c in '"$*?:|<>\r\n\x60')
                or any(part.endswith((" ", ".")) for part in relative.parts)
                or (sys.platform != "win32" and "\\" in str(relative))):
            raise ValueError(f"unsafe installer path: {relative}")
        (directories if path.is_dir() else files).append(name)
    if not {"DeskFuseWin.exe", "dfw_native.dll"}.issubset(files):
        raise ValueError("missing DeskFuse application payload")
    # Reject links before writing or deleting any file under the selected root.
    lines = ["!macro CheckPayload"]
    for name in [*directories, *files, "uninstall.exe"]:
        lines.append(f'  !insertmacro CheckPlainPath "$INSTDIR\\{name}"')
    lines.extend(["!macroend", "!macro RemovePayload"])
    lines.extend(f'  Delete "$INSTDIR\\{name}"' for name in files)
    lines.extend(f'  RMDir "$INSTDIR\\{name}"' for name in reversed(directories))
    return "\n".join([*lines, "!macroend", ""])


if __name__ == "__main__":
    Path(sys.argv[2]).write_text(render(Path(sys.argv[1])), encoding="utf-8-sig")
