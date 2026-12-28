#!/usr/bin/env python3
"""
ResolveSync — Native Binary SMPTE ST 377-1 AAF Timeline Importer.

Reads a binary `.aaf` file exported from DaVinci Resolve, Avid Media Composer,
Premiere Pro, or Pro Tools via pure-Python `pyaaf2` and emits an `AafExportPlan`
JSON document on stdout (or to `--out`) so ResolveSync's Rust interchange layer
(`project_from_aaf_import_json`) can ingest every Video/Audio track, clip start,
duration, embedded source start, and linked `NetworkLocator` file URI.

Usage:
    python3 aaf_importer.py --in timeline.aaf
    python3 aaf_importer.py --in timeline.aaf --out imported.aaf.json
"""

from __future__ import annotations

import argparse
import json
import sys
from fractions import Fraction
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

# Automatically load bundled pure-Python pyaaf2 from sibling `aaf_vendor/` directory
_SCRIPT_DIR = Path(__file__).resolve().parent
for _candidate_vendor in (
    _SCRIPT_DIR / "aaf_vendor",
    _SCRIPT_DIR.parent / "macos" / "Resources" / "aaf_vendor",
):
    if _candidate_vendor.is_dir():
        _vendor_str = str(_candidate_vendor)
        if _vendor_str not in sys.path:
            sys.path.insert(0, _vendor_str)

try:
    import aaf2  # type: ignore
except ImportError as exc:  # pragma: no cover
    sys.stderr.write(
        "ResolveSync AAF Importer error: pure-Python 'pyaaf2' module not found.\n"
        "Install with: python3 -m pip install pyaaf2==1.7.1\n"
        f"Details: {exc}\n"
    )
    sys.exit(2)


def _fraction_to_edit_rate(rate: Any) -> Dict[str, int]:
    try:
        frac = Fraction(rate)
        num = int(frac.numerator)
        den = int(frac.denominator)
        if num > 0 and den > 0:
            return {"numerator": num, "denominator": den}
    except Exception:
        pass
    return {"numerator": 24000, "denominator": 1001}


def _resolve_locator_and_meta(
    source_clip: Any,
) -> Tuple[str, str, int, int, int]:
    """Walk SourceClip -> MasterMob -> File SourceMob chain to extract:
    `(media_uri, clip_name, sample_rate, channels, extra_source_offset_units)`.
    """
    clip_name = ""
    media_uri = ""
    sample_rate = 48000
    channels = 2
    source_offset = int(getattr(source_clip, "start", 0) or 0)

    visited = set()
    cur = source_clip
    depth = 0
    while cur is not None and depth < 8:
        depth += 1
        try:
            mob = getattr(cur, "mob", None)
        except Exception:
            mob = None
        if mob is None:
            break
        mob_id_str = str(getattr(mob, "mob_id", id(mob)))
        if mob_id_str in visited:
            break
        visited.add(mob_id_str)

        if not clip_name:
            name = getattr(mob, "name", None)
            if name:
                clip_name = str(name)

        # Inspect EssenceDescriptor for NetworkLocator URL & audio sample rate/channels
        desc = getattr(mob, "descriptor", None)
        if desc is not None:
            locators = getattr(desc, "locator", None) or []
            for loc in locators:
                try:
                    url = loc["URLString"].value
                    if url:
                        media_uri = str(url)
                        break
                except Exception:
                    pass
            try:
                if "AudioSamplingRate" in desc:
                    sr_val = float(Fraction(desc["AudioSamplingRate"].value))
                    if sr_val >= 8000:
                        sample_rate = int(round(sr_val))
            except Exception:
                pass
            try:
                if "Channels" in desc:
                    ch_val = int(desc["Channels"].value)
                    if ch_val >= 1:
                        channels = ch_val
            except Exception:
                pass

        if media_uri:
            break

        # Follow the referenced slot inside the mob if present
        next_clip = None
        try:
            slot_id = getattr(cur, "slot_id", None)
            target_slot = None
            for sl in getattr(mob, "slots", []):
                if slot_id is not None and getattr(sl, "slot_id", None) == slot_id:
                    target_slot = sl
                    break
            if target_slot is None:
                for sl in getattr(mob, "slots", []):
                    seg = getattr(sl, "segment", None)
                    if seg is not None and seg.__class__.__name__ in ("SourceClip", "Sequence"):
                        target_slot = sl
                        break
            if target_slot is not None:
                seg = getattr(target_slot, "segment", None)
                if seg is not None:
                    if seg.__class__.__name__ == "SourceClip":
                        next_clip = seg
                    elif seg.__class__.__name__ == "Sequence":
                        for comp in getattr(seg, "components", []):
                            if comp.__class__.__name__ == "SourceClip":
                                next_clip = comp
                                break
        except Exception:
            next_clip = None

        cur = next_clip

    return media_uri, clip_name, sample_rate, channels, max(0, source_offset)


def _flatten_components(segment: Any) -> List[Any]:
    """Flatten Sequence / OperationGroup / Selector wrappers down to SourceClip & Filler items."""
    if segment is None:
        return []
    cls = segment.__class__.__name__
    if cls in ("SourceClip", "Filler"):
        return [segment]
    if cls == "Sequence":
        out: List[Any] = []
        for comp in getattr(segment, "components", []):
            out.extend(_flatten_components(comp))
        return out
    if cls == "OperationGroup":
        inputs = list(getattr(segment, "segments", []) or [])
        if inputs:
            return _flatten_components(inputs[0])
        return []
    if cls == "Selector":
        sel = getattr(segment, "selected", None)
        return _flatten_components(sel)
    return []


def import_aaf_to_plan(aaf_path: Path) -> Dict[str, Any]:
    """Parse a binary `.aaf` file into a ResolveSync `AafExportPlan` dictionary."""
    with aaf2.open(str(aaf_path), "r") as f:
        toplevel = list(f.content.toplevel())
        if not toplevel:
            comps = list(f.content.compositionmobs())
            if not comps:
                raise ValueError("AAF file contains no top-level CompositionMob.")
            comp = comps[0]
        else:
            comp = toplevel[0]

        timeline_name = str(getattr(comp, "name", None) or aaf_path.stem)
        seq_edit_rate = {"numerator": 24000, "denominator": 1001}
        has_seq_rate = False
        start_tc_frames = 0
        drop_frame = False
        tracks_out: List[Dict[str, Any]] = []

        # First scan for Composition Timecode slot
        for slot in getattr(comp, "slots", []):
            seg = getattr(slot, "segment", None)
            if seg is not None and seg.__class__.__name__ == "Timecode":
                seq_edit_rate = _fraction_to_edit_rate(getattr(slot, "edit_rate", None))
                has_seq_rate = True
                start_tc_frames = int(getattr(seg, "start", 0) or 0)
                drop_frame = bool(getattr(seg, "drop", False))
                break

        # Extract Picture and Sound TimelineMobSlots
        for slot in getattr(comp, "slots", []):
            if slot.__class__.__name__ != "TimelineMobSlot":
                continue
            seg = getattr(slot, "segment", None)
            if seg is None:
                continue
            dd = getattr(seg, "media_kind", None) or ""
            dd_lower = str(dd).lower()
            if "picture" in dd_lower:
                is_video = True
            elif "sound" in dd_lower:
                is_video = False
            else:
                continue

            slot_rate = _fraction_to_edit_rate(getattr(slot, "edit_rate", None))
            if is_video and not has_seq_rate:
                seq_edit_rate = slot_rate
                has_seq_rate = True

            components = _flatten_components(seg)
            segments_out: List[Dict[str, Any]] = []
            has_any_clip = False

            for comp_item in components:
                length = int(getattr(comp_item, "length", 0) or 0)
                if length <= 0:
                    continue
                cls = comp_item.__class__.__name__
                if cls == "Filler":
                    segments_out.append({"kind": "Filler", "length_units": length})
                elif cls == "SourceClip":
                    uri, cname, sr, ch, src_start = _resolve_locator_and_meta(comp_item)
                    if not uri:
                        segments_out.append({"kind": "Filler", "length_units": length})
                        continue
                    has_any_clip = True
                    segments_out.append(
                        {
                            "kind": "Clip",
                            "length_units": length,
                            "source_start_units": src_start,
                            "clip_name": cname,
                            "media_uri": uri,
                            "umid_hex": "",
                            "sample_rate": sr,
                            "channels": ch,
                            "muted": False,
                        }
                    )

            if not has_any_clip:
                continue

            tracks_out.append(
                {
                    "slot_id": int(getattr(slot, "slot_id", len(tracks_out) + 1) or (len(tracks_out) + 1)),
                    "name": str(getattr(slot, "name", "") or ""),
                    "is_video": is_video,
                    "edit_rate": slot_rate,
                    "segments": segments_out,
                }
            )

        return {
            "timeline_name": timeline_name,
            "edit_rate": seq_edit_rate,
            "start_tc_frames": start_tc_frames,
            "drop_frame": drop_frame,
            "tracks": tracks_out,
        }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="ResolveSync binary SMPTE ST 377-1 AAF importer (pure-Python pyaaf2)."
    )
    parser.add_argument("--in", dest="in_path", required=True, help="Input binary .aaf file path")
    parser.add_argument("--out", dest="out_path", help="Optional output JSON path (defaults to stdout)")
    args = parser.parse_args(argv)

    try:
        plan = import_aaf_to_plan(Path(args.in_path))
        payload = json.dumps(plan, indent=2)
        if args.out_path:
            Path(args.out_path).write_text(payload, encoding="utf-8")
        else:
            sys.stdout.write(payload)
        return 0
    except Exception as exc:
        sys.stderr.write(f"ResolveSync AAF import failed: {exc}\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
