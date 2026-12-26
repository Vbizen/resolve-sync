# Changelog

All notable changes to **ResolveSync** are documented here.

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
