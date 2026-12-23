#!/usr/bin/env python3
"""Unit tests for resolve_bridge.py using a faithful mock DaVinciResolveScript module."""

from __future__ import annotations

import io
import json
import sys
import tempfile
import types
import unittest
from contextlib import redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import resolve_bridge  # noqa: E402


class MockTimeline:
    def __init__(self, name: str, video_tracks: int = 2, audio_tracks: int = 3) -> None:
        self._name = name
        self._v = video_tracks
        self._a = audio_tracks

    def GetName(self) -> str:
        return self._name

    def GetTrackCount(self, track_type: str) -> int:
        return self._v if track_type == "video" else self._a

    def Export(self, out_path: str, export_type: int, _subtype: int) -> bool:
        if export_type == 10:
            Path(out_path).write_text("<fcpxml version='1.10'/>", encoding="utf-8")
            return True
        return False


class MockMediaPool:
    def __init__(self, project: "MockProject") -> None:
        self._project = project

    def ImportTimelineFromFile(self, fcpxml_path: str, opts: dict) -> MockTimeline | None:
        if not Path(fcpxml_path).is_file():
            return None
        name = opts.get("timelineName") or Path(fcpxml_path).stem
        tl = MockTimeline(name, video_tracks=3, audio_tracks=4)
        self._project.timelines.append(tl)
        return tl


class MockProject:
    def __init__(self, name: str) -> None:
        self._name = name
        self.timelines: list[MockTimeline] = [MockTimeline("Rough Bin Stack")]
        self.current_tl: MockTimeline = self.timelines[0]
        self._pool = MockMediaPool(self)

    def GetName(self) -> str:
        return self._name

    def GetTimelineCount(self) -> int:
        return len(self.timelines)

    def GetTimelineByIndex(self, idx: int) -> MockTimeline | None:
        if 1 <= idx <= len(self.timelines):
            return self.timelines[idx - 1]
        return None

    def GetCurrentTimeline(self) -> MockTimeline:
        return self.current_tl

    def SetCurrentTimeline(self, tl: MockTimeline) -> bool:
        self.current_tl = tl
        return True

    def GetMediaPool(self) -> MockMediaPool:
        return self._pool


class MockProjectManager:
    def __init__(self, project: MockProject) -> None:
        self._project = project

    def GetCurrentProject(self) -> MockProject:
        return self._project


class MockResolve:
    EXPORT_FCPXML_1_10 = 10
    EXPORT_FCPXML_1_9 = 9
    EXPORT_FCPXML_1_8 = 8
    EXPORT_NONE = 0

    def __init__(self) -> None:
        self.project = MockProject("Smith Wedding 2026")
        self._pm = MockProjectManager(self.project)

    def GetVersionString(self) -> str:
        return "21.1.0"

    def IsStudio(self) -> bool:
        return True

    def GetProjectManager(self) -> MockProjectManager:
        return self._pm


class ResolveBridgeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.mock_resolve = MockResolve()
        fake_mod = types.ModuleType("DaVinciResolveScript")
        fake_mod.scriptapp = lambda app: self.mock_resolve if app == "Resolve" else None  # type: ignore
        sys.modules["DaVinciResolveScript"] = fake_mod

    def tearDown(self) -> None:
        sys.modules.pop("DaVinciResolveScript", None)

    def _run_cli(self, argv: list[str]) -> tuple[int, dict]:
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = resolve_bridge.main(argv)
        return code, json.loads(buf.getvalue())

    def test_detect_returns_studio_and_project_info(self) -> None:
        code, data = self._run_cli(["detect"])
        self.assertEqual(code, 0)
        self.assertTrue(data["ok"])
        self.assertTrue(data["is_studio"])
        self.assertEqual(data["version"], "21.1.0")
        self.assertEqual(data["project_name"], "Smith Wedding 2026")
        self.assertEqual(data["current_timeline"], "Rough Bin Stack")

    def test_pull_and_push_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pulled = Path(td) / "pulled.fcpxml"
            code, res = self._run_cli(["pull", "--out", str(pulled)])
            self.assertEqual(code, 0)
            self.assertTrue(res["ok"])
            self.assertEqual(res["export_format"], "EXPORT_FCPXML_1_10")
            self.assertTrue(pulled.is_file())

            code2, res2 = self._run_cli(
                ["push", "--fcpxml", str(pulled), "--name", "Synced Multicam"]
            )
            self.assertEqual(code2, 0)
            self.assertTrue(res2["ok"])
            self.assertEqual(res2["timeline_name"], "Synced Multicam")
            self.assertTrue(res2["is_new_timeline"])
            self.assertEqual(res2["video_tracks"], 3)
            self.assertEqual(res2["audio_tracks"], 4)
            self.assertEqual(self.mock_resolve.project.GetCurrentTimeline().GetName(), "Synced Multicam")

    def test_detect_fails_gracefully_when_resolve_not_running(self) -> None:
        sys.modules["DaVinciResolveScript"].scriptapp = lambda _app: None  # type: ignore
        code, data = self._run_cli(["detect"])
        self.assertEqual(code, 1)
        self.assertFalse(data["ok"])
        self.assertIn("DaVinci Resolve Studio", data["error"])


if __name__ == "__main__":
    unittest.main()
