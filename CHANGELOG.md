# Changelog

All notable changes to **ResolveSync** are documented here.

## [0.9.1] — Precision, Reliability & Universal Interchange (Release Candidate)

### Added
- **Original Timeline Metadata & Schema Migration**: Added `TimelineMetadata`, `MetadataProvenance`, `ImportedTimelineFormat`, and `RetimingKind` (`#[serde(default)]` for full v0.9.0 `.syncproj` compatibility) preserving resolution, start timecode, DF/NDF, pixel aspect ratio, audio sample rate, and retiming state across import/export.
- **High-Frame-Rate & Exact Rational Time Support**: Extended `FrameRate` and Swift `FrameRateFormatting` with `47.952`, `48`, `100`, `119.88`, and `120` fps; added overflow-safe `i128` boundary conversion helpers on `RationalTime` and tightened approximate FPS matching tolerance to `0.01`.
- **Centralized Export Validation & Atomic Writes**: Added `crates/sync-interchange/src/validate.rs` for pre-export validation, post-export re-parse verification, and atomic temp-file replacement (including `.fcpxmld` bundles). Exposed `validate_export_preflight` to Swift.
- **FCPXML v1.12 & v1.14**: Added version preservation and serialization for FCPXML `1.9` through `1.14`.
- **Unified Export Sheet & Timeline Info Strip**: Replaced Target Editor selector with unified format dropdown (`Auto`, `XML`, `FCPXML`, `OTIO`, `AAF`, `All Compatible Formats`), collapsed advanced cleanup/drift options, added preflight validation status, compact timeline metadata strip, expanded post-sync result counts, and collapsible Inspector sections.
- **Pass 2 Ambiguity Guard**: When two distinct competing audio matches remain within 90% score (with z-score < 22), ResolveSync declines to guess so the clip stays unmatched for human review.

### Fixed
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
