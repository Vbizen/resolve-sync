<div align="center">

<img src="docs/assets/logo.png" alt="ResolveSync App Icon" width="128" height="128" />

# ResolveSync

**Free, open-source, wedding-scale multicam audio sync built natively for DaVinci Resolve editors.**

[![License: GPL v3](https://img.shields.io/badge/License-GPL--3.0-22c55e?style=for-the-badge)](LICENSE)
[![Release](https://img.shields.io/github/v/release/Vbizen/resolve-sync?style=for-the-badge&color=0ea5e9)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/Vbizen/resolve-sync/ci.yml?branch=main&style=for-the-badge&label=CI)](https://github.com/Vbizen/resolve-sync/actions/workflows/ci.yml)
[![Platform](https://img.shields.io/badge/macOS-14%2B%20Universal-6366f1?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![Core](https://img.shields.io/badge/Core-Rust%20DSP%20%2B%20Swift%206%20%C2%B7%20Metal-f97316?style=for-the-badge&logo=rust&logoColor=white)](#%EF%B8%8F-architecture)

<p align="center">
  Drop 100–500+ stop-start camera &amp; external recorder clips (6–12 hr shoots), verify lip-sync on a <strong>DaVinci Resolve-style 2×2 / 3×3 / 4×4 multicam viewer</strong> and <strong>120 fps Metal GPU waveform timeline</strong>, and export <strong>Native Resolve Multicam Clips</strong> or <strong>Stacked Timelines</strong> with automatic clock-drift correction.
</p>

<p align="center">
  <a href="https://github.com/Vbizen/resolve-sync/releases/latest"><strong>⬇️ Download Latest macOS DMG</strong></a> &nbsp;•&nbsp;
  <a href="#-key-features">Features</a> &nbsp;•&nbsp;
  <a href="#-verified-500-clip-benchmark">Benchmarks</a> &nbsp;•&nbsp;
  <a href="#-install--quick-start-macos">Quick Start</a> &nbsp;•&nbsp;
  <a href="#-open-source-roadmap">Roadmap</a> &nbsp;•&nbsp;
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

<br/>

<img src="docs/assets/hero-banner.svg" alt="ResolveSync — Multicam Audio Sync for DaVinci Resolve" width="100%" />

</div>

---

## ✨ Key Features

| Capability | What ResolveSync Does |
| :--- | :--- |
| **DaVinci Resolve-Style Multicam Workspace** | Full-width **`1×1` / `2×2` / `3×3` / `4×4` live multicam preview grid**, `Vn..V1` video & `A1..Am` audio Resolve track headers, Eye / `M` / `S` toggles, per-track height resize, clip-count pills, J/K/L shuttle, frame nudge (`⌥←/→`), and collapsible Clip Inspector. |
| **Native Multicam Clip Export (`⌥⌘E`)** | Emits Resolve-ready FCPXML v1.10 `<media><multicam><mc-angle>` + `<mc-clip>` with exact stop-start `<gap>`s, automatic camera video + external recorder master audio `<mc-source>` binding, and `-96dB` camera scratch muting. |
| **Automatic Clock-Drift Correction** | Detects crystal drift (`ppm`) across long recordings, anchors each sync island to its consensus master clock (`0 ppm`), applies non-destructive FCPXML `<timeMap>` speed conforms on export, and includes a **16-tap Hann-windowed sinc resampler** to bake drift-corrected 32-bit float WAVs in one click. |
| **Wedding-Scale 2-Stage Rust DSP** | Handles 500+ stop-start clips across 3–6 cameras + external recorders in reverberant/noisy venues using STFT peak-pair landmarks (`FxHash`), spectral-flux onset-envelope FFT rescue, band-limited GCC-PHAT sub-sample alignment, triangle cycle pruning, and Huber IRLS refinement. |
| **120 FPS Metal Waveform Timeline** | Viewport-tracked `MTKView` GPU waveform renderer with 4-level `BLAKE3`-cached mipmaps, Option+Scroll & pinch zoom, `Shift+Z` Zoom-to-Fit, Sync Group navigation, Unmatched B-roll drawer, Lock-and-Re-Sync (`⌘L`), and lossless Undo/Redo (`⌘Z`). |
| **Save & Reopen Sync Projects (`.syncproj`)** | Save your full synced timeline, track heights, grid layout, and manual nudges as a `.syncproj` project file — with Finder double-click support and automatic Offline Media Relink if external drives move. |
| **DaVinci Resolve Studio Bridge** | Pull active timelines directly from Resolve (`Pull Resolve`) and push synced Stacked or Multicam timelines straight back (`Push Resolve`), plus FCPXML v1.10 & Linked-Media AAF export for Resolve Free & Studio. |
| **100% Free, Open Source & Auto-Updating** | Licensed under **GNU GPL-3.0** with zero trial limits, zero subscriptions, and built-in **Sparkle 2** update notifications (`ResolveSync → Check for Updates...`). |

---

## 📊 Verified 500-Clip Benchmark

Benchmarked via `cargo run --release -p sync-bench` on a synthetic full-day wedding shoot (**500 clips**, 5 cameras + 2 external recorders, 3 disconnected time islands, reverberant venue noise, +35 ppm backup recorder drift, and 15 unrelated B-roll clips):

| Metric | Result | Target |
| :--- | :---: | :---: |
| **Sync Recall** | **100.00%** (`485 / 485`) | ≥ 99% |
| **False Positives (B-Roll)** | **0 / 15** | 0 |
| **Sync Islands Detected** | **3 / 3** | 3 / 3 |
| **Median Timing Error** | **0.012 ms** | < 1.0 ms |
| **P95 Timing Error** | **1.332 ms** | < 5.0 ms |
| **Clock Drift Attribution** | **`-35.0 ppm`** (`1 / 1` exact) | Exact secondary device |
| **Residual Drift After Sinc Conform** | **< 1.5 ppm** | < 2.0 ppm |
| **Automated Test Suite** | **34 Rust + 1 C++ CTest + 3 Python** | 100% Pass |

---

## 🚀 Install & Quick Start (macOS)

> **Requirements:** macOS 14 Sonoma or later (Apple Silicon M1–M4 or Intel) · DaVinci Resolve 18–21+ (Free or Studio).

### 1. Download from GitHub Releases
1. Open [**Latest Release**](https://github.com/Vbizen/resolve-sync/releases/latest) and download **`ResolveSync-*-universal.dmg`**.
2. Open the DMG and drag **`ResolveSync.app`** into `/Applications`.
3. *(One-time step for open-source ad-hoc builds prior to Apple Developer ID notarization)*:
   ```bash
   xattr -cr /Applications/ResolveSync.app
   ```
4. To stay updated anytime, open **`ResolveSync → Check for Updates...`** in the macOS menu bar.

### 2. 60-Second Built-In Smoke Test
1. Launch **ResolveSync** and click **Import → Load Sample Wedding Shoot** (or drop a root shoot folder containing `Cam A`, `Cam B`, `Zoom` subfolders — or an FCPXML exported from Resolve).
2. Click **Sync** — waveforms snap into alignment across all tracks.
3. Press **Spacebar** (or **J / K / L**) to verify lip-sync across the `2×2` / `3×3` / `4×4` multicam viewer and toggle **Eye / M / S** in the track headers.
4. Click **Export → Export Native Multicam Clip (FCPXML)... (`⌥⌘E`)**.
5. In **DaVinci Resolve**, choose **File → Import → Timeline...** and select the exported `.fcpxml`.

### 3. Direct Resolve Studio Pull / Push *(Studio Only)*
In DaVinci Resolve Studio, enable **Preferences → System → General → External scripting using → Local**, restart Resolve, then use **Import → Pull from DaVinci Resolve** and **Export → Push to DaVinci Resolve**.

---

## 🗺 Open-Source Roadmap

Now that ResolveSync is **GPL-3.0 open source**, contributors can help bring best-in-class open-source multimedia engines directly into the app:

- [x] **Sparkle 2** (`sparkle-project/Sparkle`) — Native macOS update checks & automated public GitHub Releases DMG
- [ ] **Symphonia + Rubato** (`pdeljanov/symphonia`, `HEnquist/rubato`) — 100% pure-Rust multi-codec audio demuxing & ultra-fast sinc resampling with zero external binary dependencies
- [ ] **MPVKit / FFmpegKit** (`mpvkit/MPVKit`, `kingslay/KSPlayer`) — Native hardware-accelerated multicam preview for `MXF`, `BRAW`, `10-bit HEVC`, `ProRes`, `MTS`, and `MKV`
- [ ] **OpenTimelineIO** (`AcademySoftwareFoundation/OpenTimelineIO`) — Universal interchange across DaVinci Resolve, Premiere Pro, Final Cut Pro, and Avid
- [ ] **Pro Timeline UX Polish** — Timeline minimap, Ghost Waveform phase overlay, `1–9` live angle-switching HUD, and Sync Health / Drift ribbon

Want to help build any of these? Check out [CONTRIBUTING.md](CONTRIBUTING.md) or open an issue!

---

## 🏗 Architecture

<div align="center">
  <img src="docs/assets/pipeline-diagram.svg" alt="ResolveSync End-to-End Pipeline" width="100%" />
</div>

<details>
<summary><strong>Explore Workspace Crates &amp; Native Modules (12 Components)</strong></summary>

<br/>

| Module | Responsibility |
| :--- | :--- |
| `crates/sync-model` | Exact `RationalTime`, 8 broadcast/cinema `FrameRate`s (23.976–60 fps), `.syncproj` JSON persistence, `DriftWarning`, `SyncConfig`. |
| `crates/sync-cache` | Fast `BLAKE3` head/tail file hashing, 4-level min/max waveform mipmaps (`256/1024/4096/16384`), LRU `DiskCache`. |
| `crates/sync-dsp` | Anti-aliased mono downsampling, STFT landmark fingerprinter (`FxHash`), spectral-flux onset-envelope FFT rescue, band-limited GCC-PHAT, clock-drift detector, and 16-tap Hann-windowed sinc resampler. |
| `crates/sync-solver` | Triangle cycle-consistency pruning, per-track non-overlap enforcement, locked-clip anchoring, Huber IRLS refinement, consensus clock attribution, island compaction, and unmatched tail placement. |
| `crates/sync-engine` | `MediaDecoder` trait, `WavMediaDecoder`, `conform_drifted_wav`, and parallel cache-backed `SyncEngine` + adversarial QA test suite. |
| `crates/sync-interchange` | Pure-Rust **FCPXML v1.10** writer/parser (`StackedTimeline`, `NativeMulticam`, `<timeMap>` drift conform) + Linked-Media **AAF** planner (SMPTE ST 330M Basic UMIDs) + C++ FFI validation. |
| `crates/sync-ffi` | UniFFI 0.33 bindings (`SyncSession`, `ForeignMediaDecoder`, `ForeignProgressListener`) targeting Swift 6. |
| `crates/sync-cli` | Cross-platform CLI (`sync`, `roundtrip`, `conform-drift`, `inspect`). |
| `crates/sync-bench` | Synthetic 500-clip noisy wedding stress-test harness. |
| `native/aaf-shim` | C++17 C ABI shim for AMWA AAF SDK linked-media `.aaf` generation & CTest suite. |
| `scripts/resolve_bridge.py` | Bundled DaVinci Resolve Studio Python Scripting API bridge (`detect`, `pull`, `push`). |
| `macos/` | Native Swift 6 / SwiftUI / Metal app (`AVFoundationMediaDecoder`, `MultiTrackAudioEngine`, `LipSyncVideoController`, `MetalWaveformRenderer`, `WaveformTimelineView`, `UpdaterController` via Sparkle 2, XcodeGen `project.yml`, DMG packager). |

</details>

---

## 💻 CLI Usage

```bash
# Sync camera & external recorder folders into a Native Resolve Multicam FCPXML with automatic drift conform
cargo run --release -p sync-cli -- sync \
  --cam "Cam A=/path/to/CamA" \
  --cam "Cam B=/path/to/CamB" \
  --audio "Zoom=/path/to/Zoom" \
  --fps 23.976 \
  --mute-scratch \
  --multicam \
  --correct-drift \
  --out ./Ceremony_Multicam.fcpxml

# Roundtrip an FCPXML exported from DaVinci Resolve
cargo run --release -p sync-cli -- roundtrip \
  --in ./FromResolve.fcpxml \
  --out ./SyncedForResolve.fcpxml \
  --multicam --correct-drift

# Bake a sinc-resampled drift-corrected 32-bit float WAV
cargo run --release -p sync-cli -- conform-drift \
  --in ./Tascam_Backup.wav \
  --out ./Tascam_Conformed.wav \
  --ppm -35.0
```

---

## 🛠 Build from Source

See [CONTRIBUTING.md](CONTRIBUTING.md) for full developer setup instructions.

```bash
# Verify Core Engine (Linux or macOS)
cargo test --workspace
cargo run --release -p sync-bench
cmake -S native/aaf-shim -B native/aaf-shim/build && cmake --build native/aaf-shim/build && ctest --test-dir native/aaf-shim/build --output-on-failure
python3 -m unittest scripts/test_resolve_bridge.py -v

# Build Universal macOS App (macOS 14+ · Xcode 16+ · XcodeGen)
rustup target add aarch64-apple-darwin x86_64-apple-darwin
./macos/scripts/build_rust_xcframework.sh
cd macos && xcodegen generate && open ResolveSync.xcodeproj
```

---

## 📄 License

ResolveSync is free and open-source software licensed under the **[GNU General Public License v3.0](LICENSE)** (`GPL-3.0-only`).

<div align="center">
  <sub>Open Source (GPL-3.0) · Built for DaVinci Resolve editors</sub>
</div>
