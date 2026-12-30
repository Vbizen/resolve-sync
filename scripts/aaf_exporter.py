#!/usr/bin/env python3
"""
ResolveSync — Native Binary SMPTE ST 377-1 Linked-Media AAF Exporter.

Reads a ResolveSync AAF export plan JSON (`AafExportPlan` produced by
`sync-interchange`) and writes a genuine binary Microsoft Structured Storage
(.aaf) composition file via pure-Python `pyaaf2` — zero external C++ SDK or
runtime `pip install` required when bundled inside ResolveSync.app.

Compatible with DaVinci Resolve, Avid Media Composer, and Pro Tools.

Usage:
    python3 aaf_exporter.py --plan timeline.aaf.json --out timeline.aaf
    python3 aaf_exporter.py --out timeline.aaf < timeline.aaf.json
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from fractions import Fraction
from pathlib import Path
from typing import Any, Dict, Tuple

# Automatically load bundled pure-Python pyaaf2 from sibling `aaf_vendor/` directory
# (inside ResolveSync.app/Contents/Resources/aaf_vendor or repo build output).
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
    from aaf2.mobid import MobID  # type: ignore
except ImportError as exc:  # pragma: no cover
    sys.stderr.write(
        "ResolveSync AAF Exporter error: pure-Python 'pyaaf2' module not found.\n"
        "Install with: python3 -m pip install pyaaf2==1.7.1\n"
        f"Details: {exc}\n"
    )
    sys.exit(2)


def _edit_rate_to_fraction(rate: Dict[str, Any]) -> Fraction:
    num = int(rate["numerator"])
    den = int(rate["denominator"])
    if num <= 0 or den <= 0:
        raise ValueError(f"Invalid AAF edit rate: {num}/{den}")
    return Fraction(num, den)


def _umid_hex_to_mob_id(umid_hex: str, instance_byte: int = 0) -> MobID:
    """Convert a 64-char hex SMPTE ST 330M Basic UMID into a deterministic pyaaf2 MobID."""
    cleaned = umid_hex.strip()
    if len(cleaned) != 64:
        return MobID.new()
    raw = bytearray(bytes.fromhex(cleaned))
    # Differentiate File SourceMob (0x00) and MasterMob (0x01) deterministically
    # using the SMPTE UMID instance low byte so their MobIDs never collide.
    raw[15] = (raw[15] ^ (instance_byte & 0xFF)) & 0xFF
    return MobID(bytes_le=bytes(raw))


def export_aaf_from_plan(plan: Dict[str, Any], out_path: Path) -> Dict[str, Any]:
    """Write a linked-media SMPTE ST 377-1 binary `.aaf` file from an `AafExportPlan` dict."""
    timeline_name = str(plan.get("timeline_name") or "ResolveSync Timeline")
    seq_rate = _edit_rate_to_fraction(plan["edit_rate"])
    start_tc_frames = int(plan.get("start_tc_frames", 0))
    drop_frame = bool(plan.get("drop_frame", False))
    tracks = list(plan.get("tracks") or [])

    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = out_path.parent / f".{out_path.name}.{os.getpid()}.tmp"
    if tmp_path.exists():
        tmp_path.unlink()

    # Pre-scan clips to determine maximum source extent and audio properties per (umid_hex, media_kind)
    # so SourceMob / MasterMob timeline slots cover every clip segment cleanly.
    source_extents: Dict[Tuple[str, str], Tuple[Fraction, int]] = {}
    audio_meta_by_umid: Dict[str, Tuple[int, int]] = {}
    max_timeline_seconds = 0.0
    for track in tracks:
        t_rate = _edit_rate_to_fraction(track["edit_rate"])
        media_kind = "Picture" if track.get("is_video") else "Sound"
        track_units = 0
        for seg in track.get("segments") or []:
            length_units = max(1, int(seg["length_units"]))
            track_units += length_units
            if seg.get("kind") == "Clip":
                umid = str(seg.get("umid_hex") or "")
                src_start = max(0, int(seg.get("source_start_units", 0)))
                needed = src_start + length_units
                key = (umid, media_kind)
                prev = source_extents.get(key)
                if prev is None or needed > prev[1]:
                    source_extents[key] = (t_rate, needed)
                if media_kind == "Sound":
                    sr = int(seg.get("sample_rate") or 48000)
                    ch = max(1, int(seg.get("channels") or 2))
                    audio_meta_by_umid.setdefault(umid, (sr, ch))
        dur_sec = float(track_units) / float(t_rate)
        if dur_sec > max_timeline_seconds:
            max_timeline_seconds = dur_sec

    total_comp_frames = max(1, int(round(max_timeline_seconds * float(seq_rate))))
    nominal_fps = max(1, int(round(float(seq_rate))))

    clip_count = 0
    track_count = 0

    try:
        with aaf2.open(str(tmp_path), "w") as f:
            comp = f.create.CompositionMob(timeline_name)
            comp.usage = "Usage_TopLevel"
            f.content.mobs.append(comp)

            # Slot 1: Composition Timecode Track
            tc_slot = comp.create_timeline_slot(seq_rate)
            tc_slot.slot_id = 1
            tc_slot.name = "TC1"
            tc = f.create.Timecode(fps=nominal_fps, drop=drop_frame, length=total_comp_frames)
            tc.start = start_tc_frames
            tc_slot.segment = tc

            # Cache (SourceMob, MasterMob) per unique UMID so linked video+audio from the same
            # camera file share one File SourceMob + MasterMob with both Picture and Sound slots.
            mobs_by_umid: Dict[str, Tuple[Any, Any]] = {}
            master_slot_by_key: Dict[Tuple[str, str], Any] = {}

            def get_or_create_master_slot(
                umid_hex: str,
                clip_name: str,
                media_uri: str,
                media_kind: str,
                edit_rate: Fraction,
            ) -> Tuple[Any, Any]:
                if umid_hex not in mobs_by_umid:
                    src_mob = f.create.SourceMob(clip_name)
                    src_mob.mob_id = _umid_hex_to_mob_id(umid_hex, instance_byte=0x00)
                    has_picture = (umid_hex, "Picture") in source_extents
                    if not has_picture and umid_hex in audio_meta_by_umid:
                        sr, ch = audio_meta_by_umid[umid_hex]
                        _, sound_len = source_extents.get((umid_hex, "Sound"), (Fraction(sr, 1), 1))
                        bits_per_sample = 24
                        block_align = ch * (bits_per_sample // 8)
                        average_bps = sr * block_align
                        try:
                            desc = f.create.PCMDescriptor()
                            desc["AudioSamplingRate"].value = Fraction(sr, 1)
                            desc["Channels"].value = ch
                            desc["QuantizationBits"].value = bits_per_sample
                            desc["SampleRate"].value = Fraction(sr, 1)
                            desc["BlockAlign"].value = block_align
                            desc["AverageBPS"].value = average_bps
                            desc["Length"].value = max(1, int(sound_len))
                        except Exception:
                            desc = f.create.ImportDescriptor()
                    else:
                        desc = f.create.ImportDescriptor()
                    loc = f.create.NetworkLocator()
                    loc["URLString"].value = media_uri
                    desc["Locator"].append(loc)
                    src_mob.descriptor = desc
                    f.content.mobs.append(src_mob)

                    master_mob = f.create.MasterMob(clip_name)
                    master_mob.mob_id = _umid_hex_to_mob_id(umid_hex, instance_byte=0x01)
                    f.content.mobs.append(master_mob)

                    mobs_by_umid[umid_hex] = (src_mob, master_mob)

                src_mob, master_mob = mobs_by_umid[umid_hex]
                slot_key = (umid_hex, media_kind)
                if slot_key not in master_slot_by_key:
                    slot_rate, extent_units = source_extents.get(slot_key, (edit_rate, 1))
                    src_slot = src_mob.create_timeline_slot(slot_rate)
                    src_slot.name = media_kind
                    src_slot.segment = f.create.SourceClip(
                        media_kind=media_kind,
                        start=0,
                        length=max(1, extent_units),
                    )

                    m_slot = master_mob.create_timeline_slot(slot_rate)
                    m_slot.name = media_kind
                    m_slot.segment = src_mob.create_source_clip(
                        slot_id=src_slot.slot_id,
                        start=0,
                        length=max(1, extent_units),
                        media_kind=media_kind,
                    )
                    master_slot_by_key[slot_key] = m_slot

                return master_mob, master_slot_by_key[slot_key]

            # Build Composition TimelineMobSlots for each video and audio track
            next_slot_id = 2
            for track in tracks:
                is_video = bool(track.get("is_video"))
                media_kind = "Picture" if is_video else "Sound"
                track_rate = _edit_rate_to_fraction(track["edit_rate"])
                segments = list(track.get("segments") or [])
                if not segments:
                    continue

                track_muted = (not is_video) and any(
                    seg.get("kind") == "Clip" and bool(seg.get("muted"))
                    for seg in segments
                )
                track_name = str(track.get("name") or f"Track {next_slot_id}")
                if track_muted and "[Muted]" not in track_name:
                    track_name = f"{track_name} [Muted]"

                comp_slot = comp.create_timeline_slot(track_rate)
                comp_slot.slot_id = next_slot_id
                next_slot_id += 1
                comp_slot.name = track_name

                seq = f.create.Sequence(media_kind)
                for seg in segments:
                    kind = seg.get("kind")
                    length_units = max(1, int(seg["length_units"]))
                    if kind == "Filler":
                        seq.components.append(f.create.Filler(media_kind, length_units))
                    elif kind == "Clip":
                        umid_hex = str(seg.get("umid_hex") or "")
                        clip_name = str(seg.get("clip_name") or "Clip")
                        media_uri = str(seg.get("media_uri") or "")
                        src_start = max(0, int(seg.get("source_start_units", 0)))

                        master_mob, master_slot = get_or_create_master_slot(
                            umid_hex=umid_hex,
                            clip_name=clip_name,
                            media_uri=media_uri,
                            media_kind=media_kind,
                            edit_rate=track_rate,
                        )
                        src_clip = master_mob.create_source_clip(
                            slot_id=master_slot.slot_id,
                            start=src_start,
                            length=length_units,
                            media_kind=media_kind,
                        )
                        seq.components.append(src_clip)
                        clip_count += 1
                    else:
                        raise ValueError(f"Unsupported AAF segment kind: {kind!r}")

                comp_slot.segment = seq
                track_count += 1

        os.replace(str(tmp_path), str(out_path))
    except Exception:
        if tmp_path.exists():
            tmp_path.unlink()
        raise

    return {
        "out_path": str(out_path),
        "timeline_name": timeline_name,
        "tracks": track_count,
        "clips": clip_count,
        "bytes": out_path.stat().st_size if out_path.exists() else 0,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Write a native SMPTE ST 377-1 binary linked-media .aaf file from a ResolveSync AAF plan JSON."
    )
    parser.add_argument(
        "--plan",
        help="Path to input AafExportPlan JSON file (reads stdin if omitted).",
    )
    parser.add_argument(
        "--out",
        required=True,
        help="Destination .aaf file path.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Print structured JSON summary to stdout on success.",
    )
    args = parser.parse_args(argv)

    if args.plan:
        raw_text = Path(args.plan).read_text(encoding="utf-8")
    else:
        raw_text = sys.stdin.read()

    plan = json.loads(raw_text)
    summary = export_aaf_from_plan(plan, Path(args.out))
    if args.json:
        print(json.dumps(summary))
    else:
        print(
            f"Exported linked-media AAF: {summary['out_path']} "
            f"({summary['tracks']} tracks, {summary['clips']} clips, {summary['bytes']} bytes)"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
