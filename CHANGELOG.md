# Changelog

All notable changes to **ResolveSync** are documented here.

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
