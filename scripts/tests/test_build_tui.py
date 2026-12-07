from pathlib import Path
import runpy
import unittest

MODULE = runpy.run_path(str(Path(__file__).parents[1] / "build-tui.py"))
BuildState = MODULE["BuildState"]


class BuildStateTests(unittest.TestCase):
    def feed(self, state, *lines):
        return [state.feed(line, float(i)) for i, line in enumerate(lines)]

    def test_stages_follow_plan_and_finish_in_order(self):
        state = BuildState()
        finished = self.feed(state, "==> 计划: 准备 · 编译 · 打包", "==> 准备", "ui tokens: ok", "==> 编译")
        self.assertEqual([s.name for s in state.stages], ["准备", "编译", "打包"])
        self.assertEqual(finished[-1].name, "准备")
        self.assertEqual(state.current, 1)
        self.assertAlmostEqual(state.overall(), 1 / 3)

    def test_swift_steps_never_move_the_bar_backwards(self):
        state = BuildState()
        self.feed(state, "==> 计划: 编译", "==> 编译", "[13\u2009/\u200919] DeskFuseCore", "[15 / 40] DeskFuseAppSupport")
        stage = state.stages[0]
        self.assertEqual((stage.done, stage.total), (13, 19))
        self.assertEqual(stage.detail, "DeskFuseAppSupport")
        self.feed(state, "[39 / 40] DeskFuseNativeApp-product")
        self.assertEqual((stage.done, stage.total), (39, 40))

    def test_ctest_lines_drive_progress(self):
        state = BuildState()
        self.feed(state, "==> 运行 C++ 测试", "  7/20 Test  #7: protocol_frames ....   Passed    0.01 sec")
        self.assertEqual((state.stages[0].done, state.stages[0].total), (7, 20))

    def test_unplanned_stage_is_inserted_after_current(self):
        state = BuildState()
        self.feed(state, "==> 计划: A · B", "==> A", "==> 额外", "==> B")
        self.assertEqual([s.name for s in state.stages], ["A", "额外", "B"])
        self.assertTrue(all(s.started is not None for s in state.stages))

    def test_errors_warnings_and_results_are_collected(self):
        state = BuildState()
        self.feed(
            state,
            "/x/A.swift:3:1: warning: unused",
            "/x/B.swift:9:2: error: cannot find 'foo' in scope",
            "Foo.cs(3,1): error CS1002: ; expected",
            "Built app (lan, debug): /Applications/DeskFuse.app",
            "Release: 0.13.0 (build 570, id b60b72ed-52f6-4684-bf3c-a79e6d9b3866, "
            "commit 4a3ada0764c8ff9335e6b1e36b89bb398c274c53)",
        )
        self.assertEqual(state.warnings, 1)
        self.assertEqual(len(state.errors), 2)
        self.assertEqual(state.results, [
            ("应用", "/Applications/DeskFuse.app"),
            ("版本", "0.13.0 (build 570, commit 4a3ada07)"),
        ])


class FitTests(unittest.TestCase):
    def test_wide_characters_never_exceed_the_column_limit(self):
        line = MODULE["fit"]("编译辅助进程" * 10, 21)
        self.assertLessEqual(MODULE["width"](line), 21)


if __name__ == "__main__":
    unittest.main()
