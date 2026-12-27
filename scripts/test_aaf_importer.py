#!/usr/bin/env python3
"""Roundtrip tests for scripts/aaf_importer.py (AAF export -> binary .aaf -> AAF import)."""

import tempfile
import unittest
from pathlib import Path

import aaf_exporter
import aaf_importer


class TestAafImporter(unittest.TestCase):
    def test_roundtrip_export_and_import_binary_aaf(self):
        plan = {
            "timeline_name": "Ceremony Multicam AAF",
            "edit_rate": {"numerator": 24000, "denominator": 1001},
            "start_tc_frames": 86400,
            "drop_frame": False,
            "tracks": [
                {
                    "slot_id": 1,
                    "name": "V - Sony FX3",
                    "is_video": True,
                    "edit_rate": {"numerator": 24000, "denominator": 1001},
                    "segments": [
                        {"kind": "Filler", "length_units": 48},
                        {
                            "kind": "Clip",
                            "length_units": 240,
                            "source_start_units": 120,
                            "clip_name": "FX3_0001.MP4",
                            "media_uri": "file:///Volumes/SSD/CamA/FX3_0001.MP4",
                            "umid_hex": "060A2B340101010501010D4313000000112233445566778899AABBCCDDEEFF00",
                            "sample_rate": 48000,
                            "channels": 2,
                            "muted": False,
                        },
                    ],
                },
                {
                    "slot_id": 2,
                    "name": "A - Zoom F3",
                    "is_video": False,
                    "edit_rate": {"numerator": 48000, "denominator": 1},
                    "segments": [
                        {
                            "kind": "Clip",
                            "length_units": 576000,
                            "source_start_units": 96000,
                            "clip_name": "ZOOM001.WAV",
                            "media_uri": "file:///Volumes/SSD/Audio/ZOOM001.WAV",
                            "umid_hex": "060A2B340101010501010D4313000000FFEEDDCCBBAA99887766554433221100",
                            "sample_rate": 48000,
                            "channels": 2,
                            "muted": False,
                        }
                    ],
                },
            ],
        }

        with tempfile.TemporaryDirectory() as tmp:
            aaf_file = Path(tmp) / "roundtrip.aaf"
            aaf_exporter.export_aaf_from_plan(plan, aaf_file)
            self.assertTrue(aaf_file.exists())

            imported = aaf_importer.import_aaf_to_plan(aaf_file)
            self.assertEqual(imported["timeline_name"], "Ceremony Multicam AAF")
            self.assertEqual(imported["start_tc_frames"], 86400)
            self.assertEqual(len(imported["tracks"]), 2)

            v_track = imported["tracks"][0]
            self.assertTrue(v_track["is_video"])
            self.assertEqual(len(v_track["segments"]), 2)
            self.assertEqual(v_track["segments"][0]["kind"], "Filler")
            self.assertEqual(v_track["segments"][0]["length_units"], 48)
            self.assertEqual(v_track["segments"][1]["kind"], "Clip")
            self.assertEqual(v_track["segments"][1]["length_units"], 240)
            self.assertEqual(v_track["segments"][1]["source_start_units"], 120)
            self.assertEqual(
                v_track["segments"][1]["media_uri"],
                "file:///Volumes/SSD/CamA/FX3_0001.MP4",
            )

            a_track = imported["tracks"][1]
            self.assertFalse(a_track["is_video"])
            self.assertEqual(a_track["segments"][0]["length_units"], 576000)
            self.assertEqual(a_track["segments"][0]["source_start_units"], 96000)
            self.assertEqual(
                a_track["segments"][0]["media_uri"],
                "file:///Volumes/SSD/Audio/ZOOM001.WAV",
            )


if __name__ == "__main__":
    unittest.main()
