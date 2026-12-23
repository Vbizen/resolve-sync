#!/usr/bin/env python3
"""
DaVinci Resolve Studio Scripting API bridge for ResolveSync.

Invoked as a subprocess by the macOS Swift app (or CLI) using either Resolve's
embedded ResolvePython or system Python 3. Always emits a single JSON object on
stdout so callers never have to parse ad-hoc console output.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import sys
from pathlib import Path
from typing import Any


def _configure_resolve_env() -> None:
    """Populate Resolve scripting environment variables and sys.path if unset."""
    system = platform.system()
    if system == "Darwin":
        api_dir = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting"
        lib_path = "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fusionscript.so"
    elif system == "Windows":
        program_data = os.environ.get("PROGRAMDATA", r"C:\ProgramData")
        api_dir = os.path.join(
            program_data, "Blackmagic Design", "DaVinci Resolve", "Support", "Developer", "Scripting"
        )
        lib_path = r"C:\Program Files\Blackmagic Design\DaVinci Resolve\fusionscript.dll"
    else:
        api_dir = "/opt/resolve/Developer/Scripting"
        lib_path = "/opt/resolve/libs/Fusion/fusionscript.so"

    os.environ.setdefault("RESOLVE_SCRIPT_API", api_dir)
    if os.path.exists(lib_path):
        os.environ.setdefault("RESOLVE_SCRIPT_LIB", lib_path)

    modules_dir = os.path.join(os.environ["RESOLVE_SCRIPT_API"], "Modules")
    if os.path.isdir(modules_dir) and modules_dir not in sys.path:
        sys.path.insert(0, modules_dir)


def _load_resolve_module() -> Any:
    _configure_resolve_env()
    import DaVinciResolveScript as dvr  # type: ignore

    return dvr


def _connect_resolve() -> tuple[Any | None, str | None]:
    try:
        dvr = _load_resolve_module()
    except Exception as exc:
        return (
            None,
            f"DaVinci Resolve Scripting module unavailable ({exc}). "
            "Export/import FCPXML directly, or run with DaVinci Resolve Studio installed.",
        )

    try:
        resolve = dvr.scriptapp("Resolve")
    except Exception as exc:
        return None, f"Failed to connect to DaVinci Resolve: {exc}"

    if resolve is None:
        return (
            None,
            "Could not connect to a running DaVinci Resolve Studio instance. "
            "Open DaVinci Resolve Studio and ensure External Scripting is set to 'Local' "
            "in Preferences > System > General (note: Resolve Free does not expose external scripting).",
        )
    return resolve, None


def _is_studio(resolve: Any) -> bool:
    if hasattr(resolve, "IsStudio"):
        try:
            return bool(resolve.IsStudio())
        except Exception:
            pass
    try:
        product = str(resolve.GetProductName() or "")
        return "Studio" in product
    except Exception:
        return True


def _resolve_version(resolve: Any) -> str:
    try:
        ver = resolve.GetVersionString()
        if ver:
            return str(ver)
    except Exception:
        pass
    try:
        parts = resolve.GetVersion()
        if parts:
            return ".".join(str(p) for p in parts)
    except Exception:
        pass
    return "unknown"


def _list_timelines(project: Any) -> list[tuple[str, Any]]:
    count = int(project.GetTimelineCount() or 0)
    out: list[tuple[str, Any]] = []
    for idx in range(1, count + 1):
        tl = project.GetTimelineByIndex(idx)
        if tl is not None:
            out.append((str(tl.GetName()), tl))
    return out


def cmd_detect(_args: argparse.Namespace) -> dict[str, Any]:
    resolve, err = _connect_resolve()
    if resolve is None:
        return {"ok": False, "connected": False, "error": err}

    pm = resolve.GetProjectManager()
    project = pm.GetCurrentProject() if pm else None
    current_tl = project.GetCurrentTimeline() if project else None
    timelines = [name for name, _ in _list_timelines(project)] if project else []

    return {
        "ok": True,
        "connected": True,
        "version": _resolve_version(resolve),
        "is_studio": _is_studio(resolve),
        "project_name": project.GetName() if project else None,
        "current_timeline": current_tl.GetName() if current_tl else None,
        "available_timelines": timelines,
    }


def cmd_pull(args: argparse.Namespace) -> dict[str, Any]:
    resolve, err = _connect_resolve()
    if resolve is None:
        return {"ok": False, "error": err}

    pm = resolve.GetProjectManager()
    project = pm.GetCurrentProject() if pm else None
    if project is None:
        return {"ok": False, "error": "No open project in DaVinci Resolve."}

    timeline = None
    if args.timeline:
        for name, tl in _list_timelines(project):
            if name == args.timeline:
                timeline = tl
                break
        if timeline is None:
            return {"ok": False, "error": f"Timeline '{args.timeline}' not found in project."}
    else:
        timeline = project.GetCurrentTimeline()

    if timeline is None:
        return {"ok": False, "error": "No active timeline open in DaVinci Resolve."}

    out_path = Path(args.out).expanduser().resolve()
    out_path.parent.mkdir(parents=True, exist_ok=True)

    # Prefer FCPXML 1.10; gracefully fall back on older Resolve versions
    export_consts = [
        ("EXPORT_FCPXML_1_10", getattr(resolve, "EXPORT_FCPXML_1_10", None)),
        ("EXPORT_FCPXML_1_9", getattr(resolve, "EXPORT_FCPXML_1_9", None)),
        ("EXPORT_FCPXML_1_8", getattr(resolve, "EXPORT_FCPXML_1_8", None)),
    ]
    export_subtype = getattr(resolve, "EXPORT_NONE", 0)

    exported = False
    used_format = None
    for label, const in export_consts:
        if const is None:
            continue
        if timeline.Export(str(out_path), const, export_subtype):
            exported = True
            used_format = label
            break

    if not exported or not out_path.is_file() or out_path.stat().st_size == 0:
        return {
            "ok": False,
            "error": f"Resolve failed to export timeline '{timeline.GetName()}' to FCPXML.",
        }

    return {
        "ok": True,
        "project_name": project.GetName(),
        "timeline_name": timeline.GetName(),
        "export_format": used_format,
        "fcpxml_path": str(out_path),
        "bytes": out_path.stat().st_size,
    }


def cmd_push(args: argparse.Namespace) -> dict[str, Any]:
    fcpxml_path = Path(args.fcpxml).expanduser().resolve()
    if not fcpxml_path.is_file():
        return {"ok": False, "error": f"FCPXML file not found: {fcpxml_path}"}

    resolve, err = _connect_resolve()
    if resolve is None:
        return {"ok": False, "error": err}

    pm = resolve.GetProjectManager()
    project = pm.GetCurrentProject() if pm else None
    if project is None:
        return {"ok": False, "error": "No open project in DaVinci Resolve."}

    media_pool = project.GetMediaPool()
    if media_pool is None:
        return {"ok": False, "error": "Could not access Resolve MediaPool."}

    import_opts: dict[str, Any] = {
        "importSourceClips": bool(args.import_source_clips),
    }
    if args.name:
        import_opts["timelineName"] = args.name
    if args.source_dir:
        import_opts["sourceClipsFolders"] = [
            str(Path(d).expanduser().resolve()) for d in args.source_dir
        ]

    before_names = {name for name, _ in _list_timelines(project)}
    imported_tl = media_pool.ImportTimelineFromFile(str(fcpxml_path), import_opts)
    if imported_tl is None:
        return {
            "ok": False,
            "error": f"DaVinci Resolve rejected FCPXML import for '{fcpxml_path.name}'.",
        }

    # Verify by reading back from the project rather than trusting the call blindly
    created_name = str(imported_tl.GetName())
    after_timelines = {name: tl for name, tl in _list_timelines(project)}
    if created_name not in after_timelines:
        return {
            "ok": False,
            "error": f"Timeline '{created_name}' was returned by API but not found on read-back.",
        }

    if args.activate:
        project.SetCurrentTimeline(imported_tl)

    return {
        "ok": True,
        "project_name": project.GetName(),
        "timeline_name": created_name,
        "is_new_timeline": created_name not in before_names,
        "video_tracks": int(imported_tl.GetTrackCount("video") or 0),
        "audio_tracks": int(imported_tl.GetTrackCount("audio") or 0),
    }


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="ResolveSync DaVinci Resolve Studio bridge")
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("detect", help="Detect running DaVinci Resolve Studio instance and open project")

    p_pull = sub.add_parser("pull", help="Export the active or named Resolve timeline to FCPXML")
    p_pull.add_argument("--out", required=True, help="Output .fcpxml file path")
    p_pull.add_argument("--timeline", default=None, help="Optional timeline name (default: current)")

    p_push = sub.add_parser("push", help="Import a synced FCPXML timeline into Resolve")
    p_push.add_argument("--fcpxml", required=True, help="Input synced .fcpxml file path")
    p_push.add_argument("--name", default=None, help="Target timeline name in Resolve")
    p_push.add_argument(
        "--import-source-clips",
        action="store_true",
        default=True,
        help="Automatically import referenced clips into the Media Pool",
    )
    p_push.add_argument(
        "--no-import-source-clips",
        dest="import_source_clips",
        action="store_false",
        help="Relink against clips already in the Media Pool only",
    )
    p_push.add_argument(
        "--source-dir",
        action="append",
        default=[],
        help="Additional media search directories (repeatable)",
    )
    p_push.add_argument(
        "--activate",
        action="store_true",
        default=True,
        help="Switch Resolve's current timeline to the newly imported synced timeline",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.command == "detect":
        res = cmd_detect(args)
    elif args.command == "pull":
        res = cmd_pull(args)
    elif args.command == "push":
        res = cmd_push(args)
    else:
        res = {"ok": False, "error": f"Unknown command: {args.command}"}

    print(json.dumps(res, indent=2))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
