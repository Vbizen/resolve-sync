# Changelog

All notable changes to **ResolveSync** are documented here.

## [0.3.0] — Open-Source Launch (GNU GPL-3.0)

### Added
- **Open-Source Release (`GPL-3.0`)**: Removed all commercial trial/license locks — ResolveSync is free forever with unlimited clips, cameras, and audio tracks.
- **New macOS App Icon**: Native Apple HIG transparent squircle **Stacked Sync Timeline Bars** icon (`Assets.xcassets/AppIcon`) and GitHub hero branding.
- **Sparkle 2 Auto-Updates**: Built-in `ResolveSync → Check for Updates...` connected to public GitHub Releases (`appcast.xml`).
- **Automated Public DMG & ZIP Releases**: Tagging `v*` publishes Universal macOS (`arm64` + `x86_64`) `.dmg` and `.zip` builds automatically.

### Improved
- **DaVinci Resolve 3-Zone Workspace**: Full-width `1×1` / `2×2` / `3×3` / `4×4` live multicam preview grid, scroll-locked `Vn..V1` / `A1..Am` Resolve track headers (Eye / `M` / `S`, drag-resize heights, right-click menus), unified transport bar (`Space`, `J-K-L`, live dB meter, Snap, Follow, `Shift+Z`), and `.syncproj` save/reopen + Offline Media Relink.
- **Crash-Free Rolling Playback Engine**: Real-time-safe CoreAudio tap (`nonisolated` Swift 6), 45s rolling window audio preparation, >2-channel poly-WAV support (Zoom/MixPre), and `Equatable` multicam slot diffing.
- **Fast Real-Footage Sync**: GCD-based parallel media decode (`ExtAudioFile` + `AVAssetReader` + `ffmpeg` fallback for `MXF`/`MTS`/`BRAW`/`MKV`), source deduplication, and audio-less clip tolerance.
- **Resolve XML Roundtrip**: Native support for both DaVinci Resolve FCPXML v1.10 and FCP7 XMEML timelines.
