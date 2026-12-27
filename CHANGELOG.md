# Changelog

All notable changes to **ResolveSync** are documented here.

## [0.7.0] — Pure Roundtrip Edition (3-Button Workflow, 5-Layer No-TC Audio Engine & Zero-Compound-Clip Drift Fixes)

### Added
- **Full 4-Format Timeline Roundtrip (`.otio`, `.fcpxml`/`.fcpxmld`, `.xml`, `.aaf`)**: Added pure-Rust OpenTimelineIO (`.otio`) parser, `.fcpxmld` bundle import, and bundled pure-Python `pyaaf2` binary `.aaf` timeline importer (`scripts/aaf_importer.py`) — with instant `< 100 ms` timeline opening and lazy hashing/decoding during `Synchronize`.
- **5-Layer Pure-Audio Sync Engine for No-Timecode / Wrong-Clock Shoots**:
  - Automatic **Anti-Phase stereo cable protection** (`corr(L, R) < -0.5` detection — never sums L+R out of phase).
  - **All-Track Full-Length 4-Band Log-Energy FFT Global Rescue** across all active island tracks for heavy church/hall reverb, wind, distant scratch mics, and clipped DJ audio.
  - Wrong-clock-safe **`Clip Order` Policy** (`Auto` / `By Date & Time` / `By Filename` / `Ignore`) and earlier 60s clock drift detection.
  - Per-clip **`sync_note`** diagnostic log surfaced in the **Clip Inspector** and clickable **Sync Log & Issues** popover.
- **Post-Sync Cleanups & Zero-Compound-Clip Drift Fixes**:
  - Wrong-clock-safe **Chronological Unsynced Placement** (same-track sequence interpolation between synced neighbors), **Remove Common Gaps**, and **Cut Lone Recorder Audio** (`±2s` handles).
  - Opt-in **Auto-Split Long Audio at Silence** (RMS quiet-valley scan within `±15s`, zero Compound Clips) and **Auto-Bake Drift-Free WAVs** (`_ConformedAudio/`, zero Compound Clips) right inside the Export popup.
- **3-Button Roundtrip UI & Read-Only Color-Coded Metal Timeline Map**: Streamlined top bar (`Import` → `Synchronize` + 1 compact Settings popover → `Export...` with pre-filled Output Folder & Filename) and vivid per-Sync-Group clip bars with subtle GPU Metal waveforms inside.

### Removed
- Stripped audio playback/transport controls, scrubber/playhead, track M/S buttons, clip drag-nudge editing, folder drop, and sample shoot generator to deliver a focused, zero-clutter roundtrip tool.

## [0.6.0] — Multi-Brand Native Cinema Engine, Non-Destructive Audio LTC, Hybrid TC & OpenTimelineIO

### Added
- **Pure-Rust SMPTE ST 377-1 MXF KLV Reader**: Probes Material Package Start Timecode, FPS, duration, and decodes uncompressed 16/24/32-bit BWF/AES3 PCM audio directly from **Sony FX6/FX9/FS7/Burano**, **Canon C70/C80/C300/C500**, **Panasonic**, and **ARRI** `.MXF` files without requiring Homebrew `ffmpeg`.
- **Expanded Multi-Brand Format & Proxy Support**: Added `.BRAW`, `.CRM` (Canon Cinema RAW Light), `.NEV` (Nikon N-RAW), `.R3D` (RED), and `.WEBM`, automatic skipping of camera proxy/junk folders & files (`SUB/`, `PROXY/`, `THM/`, `CLIPINF/`, `LRV/`, `*S03.MP4`, `._*`), and automatic **Variable Frame Rate (VFR)** detection with an amber warning badge in the Clip Inspector.
- **Smart Per-Channel Audio + Non-Destructive SMPTE 12M Audio LTC**: Automatically analyzes up to 8 discrete channels per clip (handling RØDE Wireless PRO / Tentacle Sync E / Deity TC-1 `L:LTC / R:Scratch` and 4-ch Sony/Canon XLR handles), isolates the cleanest speech channel for waveform sync, and displays decoded **Audio LTC** in the Clip Inspector without ever overwriting original camera conform timecode.
- **Safe Auto Hybrid Timecode + Audio Sync**: Added compact **Sync Options** popover (`Auto` [Recommended] / `Off` / `Force TC / LTC`) that uses intentional Audio LTC and audio-confirmed jammed timecode to lock silent or wind-blasted cameras while guaranteeing 0% false TC snaps on non-TC shoots.
- **Pure-Rust OpenTimelineIO (`.otio`) Exporter**: Native `Timeline.1` / `Clip.2` export for **DaVinci Resolve Free & Studio (17–21)** with direct media linking, exact embedded SMPTE timecodes, linked camera video+audio, and zero Compound Clips.
- **Clean NLE Export Sheet (`⌘E`) & Unmatched B-Roll Modes**: Unified export dialog with presets for **DaVinci Resolve** (`.otio`), **Adobe Premiere Pro** (Stereo-Fixed FCP7 `.xml`), **Final Cut Pro** (`FCPXML v1.13`), and **Avid / Pro Tools** (`.aaf`), plus **Unmatched B-Roll** handling (*Keep on Camera Tracks* / *Group into B-Roll Track* / *Exclude*).

### Fixed & Improved
- **Premiere Pro & Resolve Stereo FCP7 XML Fix**: Added proper stereo `<audio>` bus outputs, `premiereTrackType="Stereo"`, `premiereChannelType="stereo"`, and `<layout>stereo</layout>` so stereo camera & recorder clips never split into duplicate mono tracks.

## [0.5.0] — Pure Sync-Only Speed, Universal Camera Timecode Relink & FCPXML v1.9–v1.13

### Added
- **Universal Embedded SMPTE & BWF Timecode Reader**: Reads real source timecode directly from **Sony XAVC `NonRealTimeMeta` (`LtcChangeTable`)** inside `.MP4`/`.MOV` (with or without `*M01.XML` sidecars, including reversed-BCD `FFSSMMHH`, 50p/59.94p/60p `halfStep`, and Drop-Frame flags), **QuickTime `tmcd`/`tc64`** (Canon, Blackmagic, Panasonic, Nikon, Fuji, ProRes, DJI, GoPro), **WAV Broadcast Wave `bext` `TimeReference`** (Zoom, Sound Devices, Tascam), and **`ffprobe` tags** (MXF/MKV/MTS/BRAW) — eliminating DaVinci Resolve *"timecode extents do not match"* Media Pool offline errors.
- **Selectable FCPXML Versions (`v1.9`, `v1.10`, `v1.11`, `v1.13 Latest`)**: Pick the exact FCPXML schema version right inside the **Save dialog** or **Export menu** (defaulting to universal `v1.10`, persisted across launches), alongside **Linked-Media AAF (`.aaf`)** and **FCP7 XML (`.xml`)**.
- **Clip Inspector Source Timecode & FPS**: Displays each clip's detected embedded **Source Start TC** and native **Clip FPS** directly in the Clip Inspector.
- **PluralEyes-Style Chronological Folder Drop**: Drop camera and recorder folders directly onto the timeline (with drop-zone highlight) — audio-only folders automatically become **External Audio (`A1..An`)** tracks, video folders become **Camera (`V1..Vn`)** tracks, and clips lay out side-by-side chronologically before syncing.
- **Auto-Detect Timeline FPS**: Automatically detects the shoot's delivery frame rate from imported video clips (handling mixed shoots like `23.976` + `59.94` slow-mo intelligently) with a compact manual override menu.
- **Reset Sync & Close/New Project**: One-click **Reset Sync** reverts clips back to pre-sync order and `Pending` status for clean `Normal` ↔ `Bad Audio` re-syncing; **New (`⌘N`)** and **Close (`⌘W`)** clear the workspace (prompting *Save / Don't Save / Cancel* only when unsaved) without quitting.

### Fixed & Improved
- **Zero Compound Clips & Zero Audio Crackling in Resolve**: Defaulted **Auto-Correct Clock Drift (`<timeMap>`)** to **OFF** (drifted clips still receive timeline markers, with opt-in toggle or per-clip *Bake Drift-Corrected WAV*) and restructured FCPXML `<spine>` so **Camera 1 sits directly on `V1`** (matching Resolve's own native FCPXML layout 1:1).
- **Zero-Lag Pure Sync-Only Workspace**: Removed heavy simultaneous 4K 60fps video preview decoding, grid controls, and track Eye icons — dedicating 100% of the window to the 120 fps Metal Waveform Timeline and instant multi-track audio verification (`Space` / `J-K-L` / `M` / `S` + stereo dB meter).
- **Fluid Multi-Hour Timeline Navigation**: Lowered minimum zoom floor to dynamic `0.002 px/s` so 6–12 hour shoots shrink cleanly inside the window (`Shift+Z`), added playhead- & cursor-centered zoom anchoring, logarithmic zoom slider, trackpad pinch-to-zoom, and `⌥`/`⌘`+scroll zoom.
- **Clean Export Menu**: Removed Native Multicam clutter and third-party naming everywhere.
