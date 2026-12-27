# Changelog

All notable changes to **ResolveSync** are documented here.

## [0.8.1] — Native macOS Overhaul, 120 Hz Metal Timeline & Swift 6 Isolation Fix

### Added
- **120 Hz ProMotion Metal Timeline & Synchronized Track Headers**: Triple-buffered Metal GPU waveforms inside a unified AppKit timeline container (`CoordinatedTimelineContainerNSView`) with synchronous Track Header scrolling, zero SwiftUI re-renders per scroll frame, and full track-header scroll wheel support.
- **Native macOS Design System, Unified Toolbar & Settings (`⌘,`)**: Upgraded to a native macOS unified toolbar preserving the strict 3-button **`Import` → `Synchronize` → `Export...`** roundtrip workflow, native macOS **Clip Inspector** (`⌥⌘I`), native **Settings (`⌘,`)** window with **Studio Dark / Match System** appearance, consistent status colors across timeline/inspector/log, 50+ VoiceOver accessibility labels, and macOS 14+ `UTImportedTypeDeclarations` for `.otio`, `.fcpxml`, `.fcpxmld`, `.xml`, and `.aaf`.
- **5-Layer Pure-Audio Sync Engine & Zero-Compound-Clip Roundtrip**: Full roundtrip across **`.otio`**, **`.fcpxml`/`.fcpxmld` (`v1.9`–`v1.13`)**, **Stereo-Fixed FCP7 `.xml`**, and **Linked-Media `.aaf`**, with Anti-Phase protection, 4-band log-energy FFT rescue, and zero Compound Clips by default.

### Fixed & Improved
- **Fixed Immediate Crash on Timeline Import & Drag-and-Drop (Swift 6 Isolation Fix)**: Fixed a Swift 6 runtime actor-isolation crash in `MetalWaveformRenderer` (`MTLCommandBuffer.addCompletedHandler`) and drag-and-drop (`NSItemProvider.loadItem`) where Objective-C background callbacks inherited `@MainActor` isolation, plus guarded sheet-over-sheet `Choose Folder...` presentation in the Export dialog.
- **Zero Main-Thread Freezes & Deadlock-Free Large Timelines**: Moved all 4-format exports (including `Auto-Split Long Audio at Silence` & `Auto-Bake Drift-Free WAVs`), `.syncproj` open/save, media relinking, mipmap cache loading, and file size calculation off the main thread; replaced blocking modal dialogs with window-attached macOS sheets; fixed 64 KB pipe deadlocks on huge `.aaf` and Resolve Studio timelines.
- **Dramatically Lower Memory on Long Multi-Channel Shoots + 2 GB Cache Cap**: Streaming 30-second multi-channel speech probe in both Rust (WAV/MXF) and AVFoundation drops unused channels immediately, releases the acoustic landmark index right after matching, and caps disk cache automatically at 2 GB with a manual **Clear Cache** control.
