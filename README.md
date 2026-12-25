<div align="center">

<img src="docs/assets/logo.png" alt="ResolveSync Logo" width="116" height="116" />

# ResolveSync

### Free, open-source multicam audio sync built natively for DaVinci Resolve editors.

[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-10b981?style=for-the-badge)](LICENSE)
[![Latest Release](https://img.shields.io/github/v/release/Vbizen/resolve-sync?style=for-the-badge&color=2563eb&label=Download)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![macOS Universal](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon%20%2B%20Intel-6366f1?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![CI Status](https://img.shields.io/github/actions/workflow/status/Vbizen/resolve-sync/ci.yml?branch=main&style=for-the-badge&label=Build)](https://github.com/Vbizen/resolve-sync/actions/workflows/ci.yml)

<br/>

<p align="center">
  <a href="https://github.com/Vbizen/resolve-sync/releases/latest"><strong>⬇️ Download macOS DMG (v0.3.0)</strong></a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-whats-new-in-v030">What's New</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-editor-workflow">Workflow</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-verified-full-day-multicam-benchmarks">Benchmarks</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-open-source-roadmap">Roadmap</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

<br/>

<img src="docs/assets/hero-banner.svg" alt="ResolveSync v0.3 — 3-Zone DaVinci Resolve Multicam Workspace" width="100%" />

</div>

---

## 🆕 What's New in v0.3.0 (Open-Source Launch)

- **100% Free & Open Source (`GPL-3.0`)** — Unlimited clips, unlimited cameras, zero trial limits, zero subscriptions.
- **DaVinci Resolve 3-Zone Workspace** — Full-width **`1×1` / `2×2` / `3×3` / `4×4` live multicam viewer**, unified transport bar (`Space` / `J-K-L` / stereo dB meter / Snap / Follow / `Shift+Z`), and scroll-locked **`Vn..V1` + `A1..Am`** Resolve track headers with Eye / `M` / `S` toggles, drag-resize heights, and right-click context menus.
- **Crash-Free Rolling Playback Engine** — Real-time-safe CoreAudio audio mixer with 45s rolling window prep, poly-WAV (>2ch Zoom/MixPre) support, and smooth multicam playback without frame drops.
- **Save & Reopen Projects (`.syncproj`)** — Full timeline, track heights, grid layout, and manual nudges persist across sessions, with Finder double-click support and 1-click **Offline Media Relink**.
- **Built-In Auto-Updates (`Sparkle 2`)** — Native `ResolveSync → Check for Updates...` wired straight to public GitHub Releases.

---

## 🎬 Editor Workflow

<table>
<tr>
<td width="25%" valign="top">

### 1. Import Anything
Drop a **root shoot folder** (auto-detects nested `Cam A`, `Cam B`, `Zoom` subfolders), drag raw clips, import **Resolve FCPXML / FCP7 XML**, or pull straight from Resolve Studio.

</td>
<td width="25%" valign="top">

### 2. Fast Rust DSP Sync
2-stage **STFT landmark + onset-envelope FFT + GCC-PHAT** aligns **unlimited** stop-start camera & recorder clips in seconds, handles silent/B-roll clips safely, and detects crystal **clock drift (ppm)**.

</td>
<td width="25%" valign="top">

### 3. Verify in 2×2–4×4
Play back live with **Spacebar / J-K-L**, toggle per-track **Eye / M / S**, nudge clips ±1 frame (`⌥←/→`), lock anchors (`⌘L`), and save `.syncproj` anytime.

</td>
<td width="25%" valign="top">

### 4. Export to Resolve
Export **Native Multicam Clips (`⌥⌘E`)** with `-96dB` scratch muting and `<timeMap>` drift conform, **Stacked FCPXML**, **Linked-Media AAF**, or **Push directly to Resolve Studio**.

</td>
</tr>
</table>

---

## 🚀 Install on macOS

> **Requirements:** macOS 14 Sonoma or later (Apple Silicon M1–M4 or Intel) · DaVinci Resolve 18–21+ (Free or Studio).

1. Download **`ResolveSync-0.3.0-universal.dmg`** from [**GitHub Releases**](https://github.com/Vbizen/resolve-sync/releases/latest).
2. Open the DMG and drag **`ResolveSync.app`** into `/Applications`.
3. *(One-time step for open-source ad-hoc builds)* Run in Terminal if macOS Gatekeeper warns:
   ```bash
   xattr -cr /Applications/ResolveSync.app
   ```
4. Launch **ResolveSync** and click **Import → Load Sample Wedding Shoot** for a 60-second test, or drop your own shoot folder / Resolve XML!

<details>
<summary><strong>Direct Resolve Studio Pull / Push Setup (Studio Only)</strong></summary>

In DaVinci Resolve Studio, enable **Preferences → System → General → External scripting using → Local**, restart Resolve, then use **Import → Pull from DaVinci Resolve** and **Export → Push to DaVinci Resolve**.

</details>

---

## 📊 Verified Full-Day Multicam Benchmarks

Stress-tested via `cargo run --release -p sync-bench` on a full-day multi-camera wedding shoot with disconnected time islands, reverberant venue noise, +35 ppm backup recorder drift, and unrelated B-roll:

| Metric | ResolveSync Result | Target |
| :--- | :---: | :---: |
| **Clip & Track Capacity** | **Unlimited** | No artificial cap |
| **Sync Recall** | **100.00%** | ≥ 99% |
| **False Positives (B-Roll)** | **0%** | 0% |
| **Median Timing Error** | **0.012 ms** | < 1.0 ms |
| **P95 Timing Error** | **1.023 ms** | < 5.0 ms |
| **Clock Drift Attribution** | **`-35.0 ppm`** (exact device) | Exact device |
| **Residual Drift After Sinc Conform** | **< 1.5 ppm** | < 2.0 ppm |
| **Automated Test Suite** | **100% Pass** (Rust · C++ · Python) | 100% Pass |

---

## 🗺 Open-Source Roadmap

Going **GPL-3.0** unlocks top open-source multimedia engines to make ResolveSync even stronger for real-world camera formats:

- [x] **Sparkle 2** (`sparkle-project/Sparkle`) — Native macOS update checks & automated public GitHub Releases DMG
- [x] **Symphonia + Rubato** (`pdeljanov/symphonia`, `HEnquist/rubato`) — Pure-Rust multi-codec audio decoding (`MP4`/`MOV`/`MKV`/`WAV`/`FLAC`/`AIFF`/`M4A`/`MP3`) + 128-tap Blackman-Harris sinc & FFT resampling with NEON/AVX SIMD
- [x] **MXF / MKV / MTS Hardware Preview Proxy** — Automatic background lossless remux (`-c:v copy`) + Apple VideoToolbox `h264_videotoolbox` preview cache for pro camera containers while keeping original untouched media paths on Resolve export
- [ ] **Native BRAW / libmpv Direct Decode** (`MPVKit` / Blackmagic RAW SDK) — Direct GPU preview for `.BRAW` & `.R3D` without external tools
- [ ] **OpenTimelineIO** (`AcademySoftwareFoundation/OpenTimelineIO`) — Universal timeline interchange across DaVinci Resolve, Premiere Pro, Final Cut Pro, and Avid
- [ ] **Pro Timeline UX Polish** — Timeline minimap, Ghost Waveform phase check, `1–9` angle-key HUD, and Sync Health / Drift ribbon

Want to contribute a codec, UI feature, or real-footage test case? Read [**CONTRIBUTING.md**](CONTRIBUTING.md)!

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
| `crates/sync-interchange` | Pure-Rust **FCPXML v1.10** & **FCP7 XMEML** writer/parser (`StackedTimeline`, `NativeMulticam`, `<timeMap>` drift conform) + Linked-Media **AAF** planner (SMPTE ST 330M Basic UMIDs). |
| `crates/sync-ffi` | UniFFI 0.33 bindings (`SyncSession`, `ForeignMediaDecoder`, `ForeignProgressListener`) targeting Swift 6. |
| `crates/sync-cli` | Cross-platform CLI (`sync`, `roundtrip`, `conform-drift`, `inspect`). |
| `crates/sync-bench` | Full-day noisy wedding multicam stress-test harness. |
| `native/aaf-shim` | C++17 C ABI shim for AMWA AAF SDK linked-media `.aaf` generation & CTest suite. |
| `scripts/resolve_bridge.py` | Bundled DaVinci Resolve Studio Python Scripting API bridge (`detect`, `pull`, `push`). |
| `macos/` | Native Swift 6 / SwiftUI / Metal app (`AVFoundationMediaDecoder`, `MultiTrackAudioEngine`, `LipSyncVideoController`, `MetalWaveformRenderer`, `WaveformTimelineView`, `UpdaterController` via Sparkle 2, XcodeGen `project.yml`, DMG packager). |

</details>

<details>
<summary><strong>CLI Usage &amp; Build from Source</strong></summary>

<br/>

```bash
# Sync camera & external recorder folders into a Native Resolve Multicam FCPXML with drift conform
cargo run --release -p sync-cli -- sync \
  --cam "Cam A=/path/to/CamA" \
  --cam "Cam B=/path/to/CamB" \
  --audio "Zoom=/path/to/Zoom" \
  --fps 23.976 --mute-scratch --multicam --correct-drift \
  --out ./Ceremony_Multicam.fcpxml

# Run all core tests (Linux or macOS)
cargo test --workspace
cargo run --release -p sync-bench
cmake -S native/aaf-shim -B native/aaf-shim/build && cmake --build native/aaf-shim/build && ctest --test-dir native/aaf-shim/build --output-on-failure
python3 -m unittest scripts/test_resolve_bridge.py -v

# Build Universal macOS App (macOS 14+ · Xcode 16+ · XcodeGen)
rustup target add aarch64-apple-darwin x86_64-apple-darwin
./macos/scripts/build_rust_xcframework.sh
cd macos && xcodegen generate && open ResolveSync.xcodeproj
```

</details>

---

<div align="center">
  <p>Licensed under the <strong><a href="LICENSE">GNU General Public License v3.0</a></strong> · Built for DaVinci Resolve editors</p>
</div>
