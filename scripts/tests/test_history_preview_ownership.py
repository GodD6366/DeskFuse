from pathlib import Path
import unittest


class HistoryPreviewOwnershipTests(unittest.TestCase):
    def test_history_preview_does_not_use_process_wide_panel(self):
        root = Path(__file__).resolve().parents[2]
        sources = (path for folder in ("DeskFuseApp", "DeskFuseAppSupport")
                   for path in (root / folder).rglob("*.swift"))
        offenders = [str(path.relative_to(root)) for path in sources
                     if "QLPreviewPanel" in path.read_text()]
        self.assertEqual(offenders, [], "Bind the history item to a window-owned QLPreviewView instead.")
