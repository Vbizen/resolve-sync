#!/usr/bin/env python3
"""Unit tests for ResolveSync's native SMPTE ST 377-1 binary AAF exporter."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
for _vendor in (
    SCRIPT_DIR / "aaf_vendor",
    SCRIPT_DIR.parent / "macos" / "Resources" / "aaf_vendor",
    Path("/tmp/pyaaf2_check"),
):
    if _vendor.is_dir() and str(_vendor) not in sys.path:
        sys.path.insert(0, str(_vendor))

import aaf2  # type: ignore
import aaf_exporter


MS_CFB_MAGIC = b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"


def sample_plan() -> dict:
    return {
        "timeline_name": "Wedding Ceremony Sync",
        "edit_rate": {"numerator": 24000, "denominator": 1001},
        "start_tc_frames": 86314,
        "drop_frame": False,
        "tracks": [
            {
                "slot_id": 1,
                "name": "V - Cam A",
                "is_video": True,
                "edit_rate": {"numerator": 24000, "denominator": 1001},
                "segments": [
                    {"kind": "Filler", "length_units": 48},
                    {
                        "kind": "Clip",
                        "length_units": 480,
                        "source_start_units": 0,
                        "clip_name": "C0001.MP4",
                        "media_uri": "file:///Volumes/CardA/C0001.MP4",
                        "umid_hex": "060A2B340101010501010D4313000000112233445566778899AABBCCDDEEFF01",
                        "sample_rate": 48000,
                        "channels": 2,
                        "muted": False,
                    },
                ],
            },
            {
                "slot_id": 2,
                "name": "A - Cam A",
                "is_video": False,
                "edit_rate": {"numerator": 48000, "denominator": 1},
                "segments": [
                    {"kind": "Filler", "length_units": 96096},
                    {
                        "kind": "Clip",
                        "length_units": 960960,
                        "source_start_units": 0,
                        "clip_name": "C0001.MP4",
                        "media_uri": "file:///Volumes/CardA/C0001.MP4",
                        "umid_hex": "060A2B340101010501010D4313000000112233445566778899AABBCCDDEEFF01",
                        "sample_rate": 48000,
                        "channels": 2,
                        "muted": True,
                    },
                ],
            },
            {
                "slot_id": 3,
                "name": "A - Zoom F6",
                "is_video": False,
                "edit_rate": {"numerator": 48000, "denominator": 1},
                "segments": [
                    {
                        "kind": "Clip",
                        "length_units": 1200000,
                        "source_start_units": 48000,
                        "clip_name": "ZOOM0001.WAV",
                        "media_uri": "file:///Volumes/Audio/ZOOM0001.WAV",
                        "umid_hex": "060A2B340101010501010D4313000000AABBCCDDEEFF00112233445566778899",
                        "sample_rate": 48000,
                        "channels": 2,
                        "muted": False,
                    }
                ],
            },
        ],
    }


class TestAafExporter(unittest.TestCase):
    def test_exports_valid_smpte_binary_aaf_with_roundtrip_readback(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            out_aaf = Path(tmpdir) / "ceremony.aaf"
            summary = aaf_exporter.export_aaf_from_plan(sample_plan(), out_aaf)

            self.assertTrue(out_aaf.is_file())
            self.assertEqual(summary["tracks"], 3)
            self.assertEqual(summary["clips"], 3)
            self.assertGreater(summary["bytes"], 4096)

            # Verify genuine MS-CFB structured storage header (SMPTE ST 377-1)
            header = out_aaf.read_bytes()[:8]
            self.assertEqual(header, MS_CFB_MAGIC)

            # Re-open binary AAF with pyaaf2 and verify full composition graph
            with aaf2.open(str(out_aaf), "r") as f:
                comps = list(f.content.compositionmobs())
                self.assertEqual(len(comps), 1)
                comp = comps[0]
                self.assertEqual(comp.name, "Wedding Ceremony Sync")
                slots = list(comp.slots)
                # 1 Timecode slot + 1 Video slot + 2 Audio slots
                self.assertEqual(len(slots), 4)
                self.assertEqual(slots[0].name, "TC1")
                self.assertEqual(slots[0].segment.start, 86314)

                # Video track: Filler(48) + SourceClip(480)
                v_slot = slots[1]
                self.assertEqual(v_slot.name, "V - Cam A")
                v_comps = list(v_slot.segment.components)
                self.assertEqual(len(v_comps), 2)
                self.assertEqual(v_comps[0].length, 48)
                self.assertEqual(v_comps[1].length, 480)

                # Camera scratch audio track flagged muted in slot name
                a_cam_slot = slots[2]
                self.assertIn("[Muted]", a_cam_slot.name)
                a_cam_comps = list(a_cam_slot.segment.components)
                self.assertEqual(len(a_cam_comps), 2)
                self.assertEqual(a_cam_comps[1].length, 960960)

                # External recorder audio track
                a_zoom_slot = slots[3]
                self.assertEqual(a_zoom_slot.name, "A - Zoom F6")
                a_zoom_comps = list(a_zoom_slot.segment.components)
                self.assertEqual(len(a_zoom_comps), 1)
                self.assertEqual(a_zoom_comps[0].start, 48000)
                self.assertEqual(a_zoom_comps[0].length, 1200000)

                # Verify SourceMobs carry exact file:// NetworkLocators (shared UMID deduplicated -> 2 SourceMobs)
                src_mobs = list(f.content.sourcemobs())
                self.assertEqual(len(src_mobs), 2)
                urls = sorted(
                    m.descriptor["Locator"][0]["URLString"].value for m in src_mobs
                )
                self.assertEqual(
                    urls,
                    [
                        "file:///Volumes/Audio/ZOOM0001.WAV",
                        "file:///Volumes/CardA/C0001.MP4",
                    ],
                )

    def test_cli_plan_file_and_json_summary(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            plan_path = Path(tmpdir) / "plan.aaf.json"
            out_aaf = Path(tmpdir) / "cli_out.aaf"
            plan_path.write_text(json.dumps(sample_plan()), encoding="utf-8")

            import os

            env = dict(os.environ)
            if Path("/tmp/pyaaf2_check").is_dir():
                existing_pp = env.get("PYTHONPATH", "")
                env["PYTHONPATH"] = (
                    f"/tmp/pyaaf2_check:{existing_pp}"
                    if existing_pp
                    else "/tmp/pyaaf2_check"
                )
            proc = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_DIR / "aaf_exporter.py"),
                    "--plan",
                    str(plan_path),
                    "--out",
                    str(out_aaf),
                    "--json",
                ],
                capture_output=True,
                text=True,
                env=env,
                check=True,
            )
            parsed = json.loads(proc.stdout)
            self.assertEqual(parsed["tracks"], 3)
            self.assertEqual(parsed["clips"], 3)
            self.assertEqual(out_aaf.read_bytes()[:8], MS_CFB_MAGIC)


if __name__ == "__main__":
    unittest.main()
