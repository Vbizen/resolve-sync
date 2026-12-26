<div align="center">

<img src="docs/assets/logo.png" alt="ResolveSync Logo" width="112" height="112" />

# ResolveSync

### Fast, zero-lag, open-source multicam audio sync built natively for DaVinci Resolve.

[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-10b981?style=for-the-badge)](LICENSE)
[![Latest Release](https://img.shields.io/github/v/release/Vbizen/resolve-sync?style=for-the-badge&color=2563eb&label=Download)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![macOS Universal](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon%20%2B%20Intel-6366f1?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![CI Status](https://img.shields.io/github/actions/workflow/status/Vbizen/resolve-sync/ci.yml?branch=main&style=for-the-badge&label=Build)](https://github.com/Vbizen/resolve-sync/actions/workflows/ci.yml)

<br/>

<p align="center">
  <a href="https://github.com/Vbizen/resolve-sync/releases/latest"><strong>⬇️ Download macOS DMG (v0.5.0)</strong></a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-highlights">Highlights</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-how-it-works">Workflow</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-supported-cameras--exports">Cameras &amp; Exports</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-benchmarks">Benchmarks</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-build-from-source">Build</a>
</p>

<br/>

<img src="docs/assets/hero-banner.svg" alt="ResolveSync — Native macOS Multicam Audio Sync Workspace" width="100%" />

</div>

---

## ✨ Highlights

- **Zero-Lag Pure Sync-Only Workspace** — No heavy 4K 60fps multi-stream video playback stalling your system. 100% of the window is dedicated to a **120 fps GPU Metal Waveform Timeline** and instant multi-track audio verification (**`Space` / `J-K-L` / `M` / `S`** + live stereo dB meter).
- **Two Workflows — Drop Folders OR Resolve XML** — Drag camera & recorder folders straight onto the timeline (each folder automatically becomes its own **`V`** or **`A`** track laid out chronologically with **Auto-FPS**), or import a DaVinci Resolve XML/FCPXML timeline and roundtrip back.
- **Automatic DaVinci Resolve Media Pool Relinking** — Reads real embedded SMPTE timecodes directly from **Sony XAVC `NonRealTimeMeta` (`LtcChangeTable`)**, **QuickTime `tmcd`/`tc64`**, **Broadcast Wave (`bext`)**, and **`ffprobe` tags** (with or without sidecar XMLs) so clips link automatically inside Resolve without *"timecode extents do not match"* Media Offline errors.
- **Zero Compound Clips & Clean Export Suite** — Exports clean **V1 primary-storyline FCPXML (`v1.9`, `v1.10`, `v1.11`, `v1.13 Latest`)**, **Real Binary Linked-Media AAF (`.aaf`)**, and **FCP7 XML (`.xml`)** with `<timeMap>` off by default so Resolve never wraps your clips in Compound Clips or crackles audio.
- **Bad-Audio Rescue Engine (`Normal` / `Bad Audio`)** — Fast sample-accurate **STFT + Speech-Active GCC-PHAT** in `Normal` mode, plus **Soft-AGC + 4-Band Zero-Phase Reverb Rescue** and chronological timestamp tie-breaking in `Bad Audio` mode for weddings, halls, wind, and clipped DJ feeds.
- **Effortless Multi-Hour Navigation** — Unlimited dynamic zoom-out (fit 6–12 hour shoots cleanly with **`Shift+Z`**), playhead- & cursor-centered zoom, logarithmic zoom slider, trackpad pinch-to-zoom, **Reset Sync**, and **New (`⌘N`) / Close (`⌘W`) Project**.

---

## 🎬 How It Works

<table>
<tr>
<td width="25%" valign="top">

### 1. Drop Folders or XML
Drop **camera & audio folders** directly onto the timeline (auto-detected **`V`** / **`A`** tracks in chronological order + **Auto-FPS**), or import a **Resolve XML / FCPXML**.

</td>
<td width="25%" valign="top">

### 2. Sync in Seconds
Choose **Normal** (fast sample-accurate sync) or **Bad Audio** (heavy reverb / wind / distant scratch mic rescue) for **unlimited clips & cameras**, with automatic **clock drift (ppm)** detection.

</td>
<td width="25%" valign="top">

### 3. Verify by Ear & Waveform
Audition any moment instantly at **0% video lag** with **Space / J-K-L**, toggle per-track **M / S**, inspect **Source Start TC** & confidence, nudge ±1 frame (`⌥←/→`), or **Reset Sync** anytime.

</td>
<td width="25%" valign="top">

### 4. Export to Resolve
Export **FCPXML (`v1.9–v1.13`)**, **Linked-Media AAF (`.aaf`)**, **FCP7 XML (`.xml`)**, or **Push directly to Resolve Studio** — Camera 1 lands cleanly on **V1** with zero Compound Clips.

</td>
</tr>
</table>

---

## 🎥 Supported Cameras & Exports

| Category | Supported Formats & Standards |
| :--- | :--- |
| **Embedded Camera Timecode** | **Sony FX3 / FX30 / A7S III / A7 IV / A1 / FX6** (embedded MP4 `NonRealTimeMeta` `LtcChangeTable` + `*M01.XML` sidecar, NDF/DF & 50p/59.94p `halfStep`) · **Canon / Blackmagic / Panasonic / Nikon / Fuji / ProRes / DJI / GoPro** (`tmcd` / `tc64`) · **MXF / MKV / MTS / BRAW** (`ffprobe`) |
| **External Audio Recorders** | **Zoom F8n / F6 / F3 / H-series**, **Sound Devices MixPre / 8-Series**, **Tascam**, **Tentacle**, **Deity** — Broadcast Wave (`bext` `TimeReference`), poly-WAV (1–16 ch), AIFF, FLAC, M4A, MP3 |
| **Timeline Exports** | **FCPXML** (`v1.9`, `v1.10` default, `v1.11`, `v1.13 Latest` — selectable right in the Save dialog & Export menu) · **Native Binary Linked-Media AAF (`.aaf`)** (bundled SMPTE ST 377-1 `pyaaf2`) · **FCP7 XML (`.xml`)** · **Direct Resolve Studio Push** |
| **Frame Rates** | Auto-detected across `23.976`, `24`, `25`, `29.97`, `30`, `50`, `59.94`, and `60 fps` (with mixed-FPS asset `<format>` support & manual override) |

---

## 🚀 Install on macOS

> **Requirements:** macOS 14 Sonoma or later (Apple Silicon M1–M4 or Intel) · DaVinci Resolve 18–21+ (Free or Studio).

1. Download **`ResolveSync-0.5.0-universal.dmg`** from [**GitHub Releases**](https://github.com/Vbizen/resolve-sync/releases/latest).
2. Open the DMG and drag **`ResolveSync.app`** into `/Applications`.
3. *(One-time step for open-source ad-hoc builds)* If macOS Gatekeeper warns on first launch, run:
   ```bash
   xattr -cr /Applications/ResolveSync.app
   ```
4. Launch **ResolveSync** and drop your camera & audio folders (or click **Import → Load Sample Wedding Shoot** for an instant test).

<details>
<summary><strong>Direct DaVinci Resolve Studio Pull / Push Setup (Optional)</strong></summary>

In DaVinci Resolve Studio, enable **Preferences → System → General → External scripting using → Local**, restart Resolve, then use **Import → Pull Timeline from Resolve Studio** and **Export → Push Directly to Resolve Studio**.

</details>

---

## 📊 Benchmarks

Stress-tested via `cargo run --release -p sync-bench` on a full-day noisy wedding multicam shoot (5 cameras + 2 external recorders, 3 disconnected time islands, reverberant venue noise, `-35 ppm` recorder clock drift, and unrelated B-roll):

| Metric | ResolveSync Result | Target |
| :--- | :---: | :---: |
| **Clip & Track Capacity** | **Unlimited** | No artificial cap |
| **Sync Recall** | **100.00%** | ≥ 99% |
| **False Positives (B-Roll)** | **0%** | 0% |
| **Median Timing Error** | **0.011 ms** | < 1.0 ms |
| **P95 Timing Error** | **0.932 ms** | < 5.0 ms |
| **Clock Drift Attribution** | **`-35.0 ppm`** (exact device) | Exact device |
| **Residual Drift After Sinc Conform** | **< 1.5 ppm** | < 2.0 ppm |
| **Automated Test Suite** | **100% Pass** (Rust · C++ · Python) | 100% Pass |

---

## 🏗 Architecture & Build from Source

<div align="center">
  <img src="docs/assets/pipeline-diagram.svg" alt="ResolveSync End-to-End Pipeline" width="100%" />
</div>

<details>
<summary><strong>Workspace Modules (12 Components)</strong></summary>

<br/>

| Module | Responsibility |
| :--- | :--- |
| `crates/sync-model` | Exact `RationalTime`, 8 broadcast/cinema `FrameRate`s (`23.976–60 fps`), `.syncproj` JSON persistence, chronological layout, `reset_sync`, `DriftWarning`, `SyncMode`. |
| `crates/sync-cache` | Fast `BLAKE3` head/tail file hashing, 4-level min/max waveform mipmaps (`256/1024/4096/16384`), LRU `DiskCache`. |
| `crates/sync-dsp` | Anti-aliased mono downsampling, STFT landmark fingerprinter (`FxHash`), speech-active soft-AGC + 4-band zero-phase reverb rescue, band-limited GCC-PHAT, clock-drift detector, and Rubato/sinc drift resampler. |
| `crates/sync-solver` | Triangle cycle-consistency pruning, chronological timestamp tie-breaking, per-track non-overlap enforcement, locked-clip anchoring, Huber IRLS refinement, consensus clock attribution, and island compaction. |
| `crates/sync-engine` | `MediaDecoder` trait, pure-Rust `SymphoniaMediaDecoder`, `conform_drifted_wav`, parallel cache-backed `SyncEngine`, and adversarial QA test suite. |
| `crates/sync-interchange` | Pure-Rust **FCPXML v1.9–v1.13** (V1 primary storyline, per-clip native `<format>`, embedded SMPTE timecode) & **FCP7 XMEML** writer/parser + Linked-Media **AAF** planner (SMPTE ST 330M Basic UMIDs). |
| `crates/sync-ffi` | UniFFI 0.33 bindings (`SyncSession`, `ForeignMediaDecoder`, `ForeignProgressListener`) targeting Swift 6. |
| `crates/sync-cli` | Cross-platform CLI (`sync`, `roundtrip`, `conform-drift`, `inspect`). |
| `crates/sync-bench` | Full-day noisy wedding multicam stress-test harness. |
| `native/aaf-shim` | C++17 C ABI shim for AMWA AAF SDK linked-media `.aaf` generation & CTest suite. |
| `scripts/` | Bundled pure-Python `pyaaf2` binary `.aaf` writer (`aaf_exporter.py`) + DaVinci Resolve Studio Scripting API bridge (`resolve_bridge.py`). |
| `macos/` | Native Swift 6 / SwiftUI / Metal app (`AVFoundationMediaDecoder` with Sony `NonRealTimeMeta` / QuickTime `tmcd` / BWF `bext` timecode readers, `MultiTrackAudioEngine`, `MetalWaveformRenderer`, `WaveformTimelineView`, `AafExportService`, Sparkle 2 `UpdaterController`, XcodeGen `project.yml`, DMG packager). |

</details>

<details id="-build-from-source">
<summary><strong>Build from Source &amp; CLI Usage</strong></summary>

<br/>

```bash
# 1. Run all Rust, C++, and Python tests + benchmark (macOS or Linux)
cargo test --workspace
cargo run --release -p sync-bench
cmake -S native/aaf-shim -B native/aaf-shim/build && cmake --build native/aaf-shim/build && ctest --test-dir native/aaf-shim/build --output-on-failure
python3 -m unittest scripts/test_resolve_bridge.py -v

# 2. Build Universal macOS App & DMG (macOS 14+ · Xcode 16+ · XcodeGen)
rustup target add aarch64-apple-darwin x86_64-apple-darwin
brew install xcodegen
./macos/scripts/build_rust_xcframework.sh
./macos/scripts/package_dmg.sh 0.5.0

# 3. Headless CLI multicam sync (optional)
cargo run --release -p sync-cli -- sync \
  --cam "Cam A=/path/to/CamA" \
  --cam "Cam B=/path/to/CamB" \
  --audio "Zoom=/path/to/Zoom" \
  --fps 23.976 --mute-scratch \
  --out ./Ceremony_Synced.fcpxml
```

</details>

---

<div align="center">
  <p>Licensed under the <strong><a href="LICENSE">GNU General Public License v3.0</a></strong> · Free &amp; open source forever · <a href="CHANGELOG.md">Changelog</a> · <a href="CONTRIBUTING.md">Contribute</a></p>
</div>
