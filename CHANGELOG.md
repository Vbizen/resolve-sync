# Changelog

All notable changes to **ResolveSync** are documented here.

## [0.9.1] — Precision, Reliability & Final Cut Pro Native Multicam (2026-12-30)

### Added
- **Final Cut Pro Native Multicam Export (3 Modes)**: Added `Standard Synchronized Timeline`, `Native Multicam Clip`, and `Both Timeline & Multicam` export modes in FCPXML (`v1.9`–`v1.14`, `.fcpxml` & `.fcpxmld`). Generates native `<media><multicam><mc-angle>` structures with standalone `<mc-clip>` in `<event>` plus ready `<project>` timelines, smart earliest-camera default selection, user-selectable primary camera & master audio recorder, unmatched clips trailing cleanly on each camera's own angle (matching stacked timelines 1-to-1 while honoring B-roll/exclude settings), deterministic overflow `<mc-angle>` lanes for overlaps, and full XML-reparse structural validation across all 3 modes.
- **DaVinci Resolve Flat Dark Studio UI**: Replaced Apple Liquid Glass with a flat, glare-free DaVinci charcoal dark palette (`#181818`–`#2D2D2D`), a single uncluttered `44pt` top bar (eliminating macOS 26 titlebar overlap), calm dynamic workflow buttons (`Import` / `Synchronize` → green `Synced ✓` / `Reset` / `Settings` / `Export`), `Fill Window` default track height sizing (plus taller `116/96pt` `Tall` preset), 100% opaque solid video & audio clip bars with bottom filename strips, maroon-red `V1`/`A1` track badges with Track Lock & Clip Lock controls, unified dark scrollable popovers for `Groups / Synced / Unmatched / Drift / Review` with `◀ Prev` / `Next ▶` stepping, non-intrusive auto-fading bottom-right status toasts, wider `420pt` Settings popover, and streamlined Export sheet (`Auto → OTIO → XML → FCPXML → AAF`) with overwrite confirmation.
- **One-Click macOS Terminal Installer & macOS 14.0+ Universal Compatibility**: Added zero-dependency `scripts/install_macos.sh` (auto-downloads latest universal release, verifies `.sha256` checksum and `codesign --verify`, clears Gatekeeper quarantine, installs atomically, and launches) and exported `MACOSX_DEPLOYMENT_TARGET=14.0` across Rust, C++ AAF shim, and SIMD assembly builds for zero linker warnings across macOS 14 Sonoma, 15 Sequoia, and 26 Tahoe.
- **Smart Re-Sync, Crash Recovery & Redacted Diagnostics**: Added one-click `Retry Unmatched` (locks verified clips and re-runs only unmatched clips), `Undo Sync`, background atomic autosave with startup Crash Recovery banner (`Restore` / `Discard`), Duplicate Sony Filename relink protection (scores content hash, file size, and trailing parent folders; refuses ambiguous ties), and `Export Diagnostic Report...` (build/commit, stage timings, cache hit rate, peak RSS, redacted decoder errors, and export validation summary).
- **Storage-Aware Adaptive I/O & DSP/Export Optimization**: Added `Auto / Local SSD / External HDD / NAS SMB` concurrency throttling in `AVFoundationMediaDecoder` & `FFmpegFallback` to prevent SMB/NAS thrashing, thread-local FFT workspace reuse in `sync-dsp` GCC-PHAT & cached Hann/FFT plan in fingerprinting, and `O(n)` pre-grouped track exports across FCPXML, OTIO, and XMEML.
- **Original Timeline Metadata & Schema Migration**: Added `TimelineMetadata`, `MetadataProvenance`, `ImportedTimelineFormat`, and `RetimingKind` (`#[serde(default)]` for full v0.9.0 `.syncproj` compatibility) preserving resolution, start timecode, DF/NDF, pixel aspect ratio, audio sample rate, and retiming state across import/export.
- **High-Frame-Rate & Exact Rational Time Support**: Extended `FrameRate` and Swift `FrameRateFormatting` with `47.952`, `48`, `100`, `119.88`, and `120` fps; added overflow-safe `i128` boundary conversion helpers on `RationalTime` and tightened approximate FPS matching tolerance to `0.01`.
- **Centralized Export Validation & Atomic Writes**: Added `crates/sync-interchange/src/validate.rs` for pre-export validation, post-export DOM re-parse verification, and atomic temp-file replacement (including `.fcpxmld` bundles). Exposed `validate_export_preflight` to Swift.
- **FCPXML v1.12 & v1.14**: Added version preservation and serialization for FCPXML `1.9` through `1.14`, plus FCPXML-only `<timeMap>` drift compensation option with double-drift protection.
- **Pass 2 Ambiguity Guard**: When two distinct competing audio matches remain within 90% score (with z-score < 22), ResolveSync declines to guess so the clip stays unmatched for human review.

### Fixed
- Fixed `fcpxml.rs` multicam export silently shifting overlapping clips (`timeline_offset_seconds.max(cursor_sec)`) by routing overlaps to deterministic overflow `<mc-angle>` lanes.
- Fixed `AVFoundationMediaDecoder` and `FFmpegFallback` reporting only the first audio track's channels (now sums all audio tracks/streams for 4ch/8ch Sony/Canon/RED cameras and correctly reports `0` channels for silent video clips).
- Removed silent `.max(48_000)` sample-rate clamps and hardcoded `48k`/`48000` values across `project.rs`, `xmeml.rs`, `fcpxml.rs`, `otio.rs`, `aaf.rs`, and `sync-ffi`.
- Eliminated silent overlap shifting in OTIO (`start_frame.max(cursor_frames)`), XMEML, FCPXML, and AAF via overflow tracks/lanes.
- Fixed XMEML import/export discarding source `in`/`out` trims, overwriting source FPS with timeline FPS, forcing 4+ channels to stereo, hardcoding `clipindex=1` in `<link>`, and hardcoding `NDF` on `<file><timecode>`.
- Fixed `refresh_unprobed_clips_inner` provenance handling so inferred/timeline FPS cannot overwrite physical media FPS.
- Fixed `aaf_importer.py` overwriting a real `24000/1001` timecode slot rate, switched `aaf_exporter.py` to atomic `os.replace()`, and added `PCMDescriptor` metadata for audio-only `SourceMob`s.
- Changed default `Remove Common Gaps` to `false` and default `Unmatched Export Mode` to `keepOnTrack`.
- Replaced hardcoded `1920`, `1080`, `3600.0`, and `isDropFrameCapable(fps)` in `SyncWorkspaceViewModel.swift` with imported timeline metadata.

## [0.9.0] — Pro Studio Glass UI

### Added
- **Spacious Icon + Text Unified Toolbar**: Clear **Icon + Text** buttons with generous spacing across **`Import`**, sapphire-blue **`Synchronize`**, **`Settings`**, **`Export...`** (highlights emerald green once sync finishes), **`Fit`**, and **`Inspector`**, plus a compact Track Height menu and capsule zoom slider.
- **Post-Sync Group & Issue Jump Pill Bar**: Appears cleanly after synchronization with color-coded **`Group 1` / `Group 2` / `Group 3`** jump pills to navigate long multicam timelines in one click, plus an amber **`⚠ Drift / Issues`** pill that cycles straight to clips needing attention.
- **Pro Studio Blue-Slate Palette & 6pt Glass-Rimmed Clip Cards**: Deeper calibrated studio blue-slate surfaces (`#12151B`), luminous Cyan/Emerald/Violet Sync Group colors, 6pt rounded clip cards with subtle top specular sheen, right-aligned amber **`⚠ +ppm`** drift pills, and crisp Metal GPU waveforms on both camera video and audio tracks.
- **Upgraded Clip Inspector (`⌥⌘I`) with Live Waveform Preview**: Displays a live mini waveform preview card for the selected clip, a color-coded Sync Group pill, semantic sync status summary card, and full timecode/drift diagnostics.

### Improved
- **Rock-Solid Swift 6 + 120 Hz Metal + 5-Layer Pure-Audio Sync**: Includes all v0.8.1 Swift 6 crash fixes, streaming multi-channel audio decode, Anti-Phase protection, 4-band log-energy FFT rescue, and deadlock-free large timeline roundtrip across **`.otio`**, **`.fcpxml`/`.fcpxmld` (`v1.9`–`v1.13`)**, **Stereo-Fixed FCP7 `.xml`**, and **Linked-Media `.aaf`**, with zero Compound Clips by default.

## [0.8.1] — Native macOS Overhaul, 120 Hz Metal Timeline & Swift 6 Isolation Fix

### Added
- **120 Hz ProMotion Metal Timeline & Synchronized Track Headers**: Triple-buffered Metal GPU waveforms inside a unified AppKit timeline container (`CoordinatedTimelineContainerNSView`) with synchronous Track Header scrolling, zero SwiftUI re-renders per scroll frame, and full track-header scroll wheel support.
- **Native macOS Design System, Unified Toolbar & Settings (`⌘,`)**: Upgraded to a native macOS unified toolbar preserving the strict 3-button **`Import` → `Synchronize` → `Export...`** roundtrip workflow, native macOS **Clip Inspector** (`⌥⌘I`), native **Settings (`⌘,`)** window with **Studio Dark / Match System** appearance, consistent status colors across timeline/inspector/log, 50+ VoiceOver accessibility labels, and macOS 14+ `UTImportedTypeDeclarations` for `.otio`, `.fcpxml`, `.fcpxmld`, `.xml`, and `.aaf`.
- **5-Layer Pure-Audio Sync Engine & Zero-Compound-Clip Roundtrip**: Full roundtrip across **`.otio`**, **`.fcpxml`/`.fcpxmld` (`v1.9`–`v1.13`)**, **Stereo-Fixed FCP7 `.xml`**, and **Linked-Media `.aaf`**, with Anti-Phase protection, 4-band log-energy FFT rescue, and zero Compound Clips by default.

### Fixed & Improved
- **Fixed Immediate Crash on Timeline Import & Drag-and-Drop (Swift 6 Isolation Fix)**: Fixed a Swift 6 runtime actor-isolation crash in `MetalWaveformRenderer` (`MTLCommandBuffer.addCompletedHandler`) and drag-and-drop (`NSItemProvider.loadItem`) where Objective-C background callbacks inherited `@MainActor` isolation, plus guarded sheet-over-sheet `Choose Folder...` presentation in the Export dialog.
- **Zero Main-Thread Freezes & Deadlock-Free Large Timelines**: Moved all 4-format exports (including `Auto-Split Long Audio at Silence` & `Auto-Bake Drift-Free WAVs`), `.syncproj` open/save, media relinking, mipmap cache loading, and file size calculation off the main thread; replaced blocking modal dialogs with window-attached macOS sheets; fixed 64 KB pipe deadlocks on huge `.aaf` and Resolve Studio timelines.
- **Dramatically Lower Memory on Long Multi-Channel Shoots + 2 GB Cache Cap**: Streaming 30-second multi-channel speech probe in both Rust (WAV/MXF) and AVFoundation drops unused channels immediately, releases the acoustic landmark index right after matching, and caps disk cache automatically at 2 GB with a manual **Clear Cache** control.
