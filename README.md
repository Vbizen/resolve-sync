<div align="center">

<img src="docs/assets/hero-banner.svg" alt="ResolveSync — Multicam Audio Sync for DaVinci Resolve" width="100%" />

<br/>

![Platform](https://img.shields.io/badge/macOS-14%2B%20Universal%20(Apple%20Silicon%20%2B%20Intel)-0ea5e9?style=for-the-badge&logo=apple&logoColor=white)
![Core](https://img.shields.io/badge/Core-Rust%20DSP%20%2B%20UniFFI%200.33-f97316?style=for-the-badge&logo=rust&logoColor=white)
![UI](https://img.shields.io/badge/UI-Swift%206%20%C2%B7%20SwiftUI%20%C2%B7%20Metal-6366f1?style=for-the-badge&logo=swift&logoColor=white)
![Target](https://img.shields.io/badge/DaVinci%20Resolve-18%E2%80%9321%2B%20Free%20%26%20Studio-10b981?style=for-the-badge)
![Repo](https://img.shields.io/badge/Repository-Private-334155?style=for-the-badge&logo=github&logoColor=white)

<p align="center">
  <strong>Commercial-grade, wedding-scale multicam audio sync built natively for DaVinci Resolve editors.</strong><br/>
  Drop 100–500+ stop-start camera &amp; recorder clips (6–12 hr shoots), preview at 120 fps on Metal GPU waveforms, and export Native Resolve Multicam Clips or Stacked Timelines with automatic clock-drift correction.
</p>

<p align="center">
  <a href="#-key-features">Features</a> &nbsp;•&nbsp;
  <a href="#-verified-500-clip-benchmark">Benchmarks</a> &nbsp;•&nbsp;
  <a href="#-install--quick-start-macos">Quick Start</a> &nbsp;•&nbsp;
  <a href="#-architecture">Architecture</a> &nbsp;•&nbsp;
  <a href="#-cli-usage">CLI</a> &nbsp;•&nbsp;
  <a href="#-build-from-source">Build</a>
</p>

</div>

---

## ✨ Key Features

| Capability | What ResolveSync Does |
| :--- | :--- |
| **Native Multicam Clip Export (`⌥⌘E`)** | Emits Resolve-ready FCPXML v1.10 `<media><multicam><mc-angle>` + `<mc-clip>` with exact stop-start `<gap>`s, automatic camera video + external recorder master audio `<mc-source>` binding, and `-96dB` camera scratch muting. |
| **Automatic Clock-Drift Correction** | Detects crystal drift (`ppm`) across long recordings, anchors each sync island to its consensus master clock (`0 ppm`), applies non-destructive FCPXML `<timeMap>` speed conforms on export, and includes a **16-tap Hann-windowed sinc resampler** to bake drift-corrected 32-bit float WAVs in one click. |
| **Wedding-Scale 2-Stage Rust DSP** | Handles 500+ stop-start clips across 3–6 cameras + external recorders in reverberant/noisy venues using STFT peak-pair landmarks (`FxHash`), spectral-flux onset-envelope FFT rescue, band-limited GCC-PHAT sub-sample alignment, triangle cycle pruning, and Huber IRLS refinement. |
| **120 FPS Metal Waveform Timeline** | Viewport-tracked `MTKView` GPU waveform renderer with 4-level `BLAKE3`-cached mipmaps, Option+Scroll & pinch zoom, Sync Group navigation, Unmatched B-roll drawer, Lock-and-Re-Sync (`⌘L`), and Undo/Redo (`⌘Z`). |
| **Live Multi-Track M/S & Lip-Sync** | Host-time scheduled `AVAudioEngine` playback (mono/stereo/mixed rates) with Spacebar play/pause, per-track Mute/Solo monitoring, and frame-accurate `AVPlayer` lip-sync video preview. |
| **DaVinci Resolve Studio Bridge** | Pull active timelines directly from Resolve (`Pull Resolve`) and push synced Stacked or Multicam timelines straight back (`Push Resolve`), plus FCPXML v1.10 & Linked-Media AAF export for Resolve Free & Studio. |
| **Collision-Free Media Linking** | Assigns every unique file a deterministic `BLAKE3` UID + RFC 8089 `file://` `<media-rep>` URI so duplicate camera card filenames (`C0001.MP4` across 4 cards) never mis-link inside Resolve. |
| **Offline Commercial Licensing** | Full-featured 14-day trial with clock-rollback protection and offline Ed25519 perpetual license keys (`RSYNC1.<payload>.<sig>`). |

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

### 1. Download the Latest Private Build
1. Open the **Actions** tab in this repository and select the latest green **`CI`** run.
2. Scroll to **Artifacts** and download **`ResolveSync-macos-universal`**.
3. Unzip and drag **`ResolveSync.app`** into `/Applications`.
4. *(One-time step for ad-hoc dev builds prior to Apple Developer ID notarization)*:
   ```bash
   xattr -cr /Applications/ResolveSync.app
   ```

### 2. 60-Second Built-In Smoke Test
1. Launch **ResolveSync** and click **Load Sample Wedding Shoot**.
2. Click **Sync** — waveforms snap into alignment across all tracks.
3. Press **Spacebar** to monitor multi-track audio and toggle **M** / **S** in the track sidebar.
4. Click **Export → Export Native Multicam Clip (FCPXML)... (`⌥⌘E`)**.
5. In **DaVinci Resolve**, choose **File → Import → Timeline...** and select the exported `.fcpxml`.

### 3. Direct Resolve Studio Pull / Push *(Studio Only)*
In DaVinci Resolve Studio, enable **Preferences → System → General → External scripting using → Local**, restart Resolve, then use **Pull Resolve** and **Push Resolve** directly from the ResolveSync toolbar.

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
| `crates/sync-license` | Offline Ed25519 perpetual keys (`RSYNC1`), rollback-resistant 14-day trial `LicenseStore`, and `license-keygen` CLI. |
| `crates/sync-ffi` | UniFFI 0.33 bindings (`SyncSession`, `LicenseManager`, `ForeignMediaDecoder`, `ForeignProgressListener`) targeting Swift 6. |
| `crates/sync-cli` | Cross-platform CLI (`sync`, `roundtrip`, `conform-drift`, `inspect`). |
| `crates/sync-bench` | Synthetic 500-clip noisy wedding stress-test harness. |
| `native/aaf-shim` | C++17 C ABI shim for AMWA AAF SDK linked-media `.aaf` generation & CTest suite. |
| `scripts/resolve_bridge.py` | Bundled DaVinci Resolve Studio Python Scripting API bridge (`detect`, `pull`, `push`). |
| `macos/` | Native Swift 6 / SwiftUI / Metal app (`AVFoundationMediaDecoder`, `MultiTrackAudioEngine`, `LipSyncVideoController`, `MetalWaveformRenderer`, `WaveformTimelineView`, XcodeGen `project.yml`, DMG packager). |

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

### Verify Core Engine (Linux or macOS)
```bash
# Run all 34 Rust workspace tests
cargo test --workspace

# Run the 500-clip full-day wedding benchmark
cargo run --release -p sync-bench

# Build and test the C++ linked-media AAF shim
cmake -S native/aaf-shim -B native/aaf-shim/build
cmake --build native/aaf-shim/build
ctest --test-dir native/aaf-shim/build --output-on-failure

# Run DaVinci Resolve Studio bridge tests
python3 -m unittest scripts/test_resolve_bridge.py -v
```

### Build Universal macOS App (macOS 14+ · Xcode 16+ · XcodeGen)
```bash
rustup target add aarch64-apple-darwin x86_64-apple-darwin
chmod +x macos/scripts/build_rust_xcframework.sh
./macos/scripts/build_rust_xcframework.sh
cd macos && xcodegen generate && open ResolveSync.xcodeproj
```

---

<div align="center">
  <sub>Private repository · Built for DaVinci Resolve editors</sub>
</div>
