<div align="center">

<img src="docs/assets/logo.png" alt="ResolveSync Logo" width="112" height="112" />

# ResolveSync

### Fast, zero-lag, open-source multicam audio & timecode sync built natively for DaVinci Resolve, Premiere Pro, Final Cut Pro & Avid.

[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-10b981?style=for-the-badge)](LICENSE)
[![Latest Release](https://img.shields.io/github/v/release/Vbizen/resolve-sync?style=for-the-badge&color=2563eb&label=Download)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![macOS Universal](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon%20%2B%20Intel-6366f1?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![CI Status](https://img.shields.io/github/actions/workflow/status/Vbizen/resolve-sync/ci.yml?branch=main&style=for-the-badge&label=Build)](https://github.com/Vbizen/resolve-sync/actions/workflows/ci.yml)

<br/>

<p align="center">
  <a href="https://github.com/Vbizen/resolve-sync/releases/latest"><strong>⬇️ Download macOS DMG (Latest)</strong></a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-install-on-macos">Install</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-3-step-xml-roundtrip">Workflow</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-highlights">Highlights</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-supported-cameras--exports">Cameras &amp; Exports</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-benchmarks">Benchmarks</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-architecture--build-from-source">Build</a>
</p>

<br/>

<img src="docs/assets/hero-banner.svg" alt="ResolveSync — Native macOS Multicam Audio Sync Workspace" width="100%" />

</div>

---

## 🚀 Install on macOS

> **Requirements:** macOS 14 Sonoma or later (Apple Silicon M1–M4 or Intel) · DaVinci Resolve 17–21+ (Free or Studio), Adobe Premiere Pro, Final Cut Pro, or Avid Media Composer.

### One-Line Terminal Install (Recommended)
Downloads the latest universal macOS release, verifies checksums, removes Gatekeeper quarantine, installs to `/Applications`, and launches ResolveSync:

```bash
curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash
```

<details>
<summary><strong>Installer Options (Specific Version / Side-by-Side / Local Archive)</strong></summary>

```bash
# Install a specific release tag side-by-side without replacing your current ResolveSync.app:
curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash -s -- --version v0.9.1 --name "ResolveSync 0.9.1"

# Install from an already-downloaded .dmg or .zip:
curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash -s -- --local ~/Downloads/ResolveSync-macos-universal.zip

# Install the latest green CI build from a branch (requires `gh` CLI):
curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash -s -- --ci-branch release/v0.9.1 --name "ResolveSync 0.9.1"
```

</details>

### Manual DMG Install
1. Download the latest **`ResolveSync-*-universal.dmg`** from [**GitHub Releases**](https://github.com/Vbizen/resolve-sync/releases/latest).
2. Open the DMG and drag **`ResolveSync.app`** into `/Applications`.
3. *(One-time step for open-source ad-hoc builds)* If macOS Gatekeeper warns on first launch, run:
   ```bash
   xattr -cr /Applications/ResolveSync.app
   ```
4. Launch **ResolveSync**, drop your exported `.otio` / `.fcpxml` / `.xml` / `.aaf` timeline, click **Synchronize**, and click **Export...**!

<details>
<summary><strong>Direct DaVinci Resolve Studio Pull / Push Setup (Optional)</strong></summary>

In DaVinci Resolve Studio, enable **Preferences → System → General → External scripting using → Local**, restart Resolve, then use **File → Pull Timeline from DaVinci Resolve Studio** and **Export (`⌘E`) → Push to Resolve Studio**.

</details>

---

## 🎬 3-Step XML Roundtrip

> **Export from your editor → Sync in ResolveSync → Import back.** No timecode needed.

<table>
<tr>
<td width="33%" valign="top">

### 1. Export & Drop
Stack each camera and audio recorder on its own track in your editor, export your timeline (**XML**, **FCPXML**, **OTIO**, or **AAF**), and drop it into ResolveSync.

</td>
<td width="33%" valign="top">

### 2. Synchronize
Click **Synchronize**. ResolveSync listens to your audio and locks every camera and recorder into place on a color-coded timeline map.

</td>
<td width="33%" valign="top">

### 3. Re-Import
Click **Export** and open the synced XML / timeline back in DaVinci Resolve, Premiere Pro, Final Cut Pro, or Avid — ready to edit, with zero Compound Clips.

</td>
</tr>
</table>

---

## ✨ Highlights

- **Ultra-Clean 3-Button Timeline Roundtrip (`Import` → `Synchronize` → `Export`)** — Native macOS unified toolbar, zero playback bloat, zero editing clutter, instant `< 100 ms` timeline open, and non-blocking background exports. Full roundtrip import & export across **OpenTimelineIO (`.otio`)**, **FCPXML (`.fcpxml` / `.fcpxmld`, `v1.9`–`v1.14`)**, **Stereo-Fixed FCP7 XML (`.xml`)**, and **Linked-Media AAF (`.aaf`)**.
- **5-Layer Pure-Audio Sync Engine (Built for No-Timecode & Wrong-Clock Shoots)** — Automatic **Anti-Phase stereo cable protection** (`L = -R` detection), STFT acoustic landmarks + voice-band GCC-PHAT + Soft-AGC, **All-Track Full-Length 4-Band Log-Energy FFT Global Rescue** for heavy hall reverb / wind / clipped DJ audio, wrong-clock-safe `Clip Order` hints (`Auto` / `By Date & Time` / `By Filename` / `Ignore`), streaming multi-channel decode, and earlier 60s clock drift detection.
- **Non-Destructive Defaults & Opt-In Post-Sync Cleanups** — Original gaps, unmatched clips, sample rates, multichannel layouts, resolutions, and mixed frame rates are preserved by default; optional advanced cleanup includes **Chronological Unsynced Placement**, **Remove Common Gaps**, **Cut Lone Recorder Audio** (`±2s` handles), and two opt-in **Zero-Compound-Clip** drift fixes right inside the Export sheet: **Auto-Split Long Audio at Silence** (RMS pause detection within `±15s`) and **Auto-Bake Drift-Free WAVs** (`_ConformedAudio/`).
- **120 Hz Color-Coded Metal Timeline Map + Native Inspector & Settings (`⌘,`)** — Triple-buffered Metal GPU waveforms inside vivid per-Sync-Group clip bars, synchronized 120 Hz AppKit Track Headers, native macOS **Clip Inspector** (`⌥⌘I`), **Sync Log & Issues** (`⌥⌘L`), **Studio Dark / Match System** appearance, and automatic **2 GB disk cache management**.
- **Maximum Multi-Brand Camera & Audio Coverage** — Pure-Rust SMPTE ST 377-1 **MXF KLV reader** (Sony FX6/FX9/FS7/Burano, Canon C70/C80/C300, Panasonic, ARRI) + **Sony XAVC `NonRealTimeMeta`** (MP4/MOV) + **QuickTime `tmcd`/`tc64`** + **16/24/32-bit float poly-WAV `bext`** + **BRAW / CRM / NEV / R3D** + non-destructive **SMPTE 12M Audio LTC** decoding + **VFR** detection badge.

---

## 🎥 Supported Cameras & Exports

| Category | Supported Formats & Standards |
| :--- | :--- |
| **Sony Cinema & Mirrorless** | **FX3 / FX30 / A7S III / A7 IV / A1 / ZV-E1** (XAVC-S / HS / S-I `.MP4` & Atomos `.MOV` with embedded `NonRealTimeMeta` `LtcChangeTable` or `*M01.XML` sidecar, 50p/59.94p `halfStep`, 4-ch XLR handles) · **FX6 / FX9 / FS7 / Burano** (pure-Rust native **MXF** KLV timecode + 24-bit PCM audio) |
| **Canon · Blackmagic · Panasonic · Nikon · Fuji · ARRI · RED · Mobile** | **Canon** (`.MP4` / `.MOV` / `.MXF` / `.CRM`), **Blackmagic** (`.BRAW` / `.MOV`), **Panasonic** (`.MOV` / `.MP4` / `.MXF`), **Nikon** (`.MOV` / `.NEV`), **Fujifilm** (`.MOV` / `.MP4`), **ARRI** (`.MXF` / `.MOV`), **RED** (`.R3D` via `ffprobe`), **DJI / GoPro / iPhone** (`.MP4` / `.MOV` + **VFR detection badge**) |
| **Audio Recorders & LTC Generators** | **Zoom F8n / F6 / F3 / H-series**, **Sound Devices MixPre / 8-Series**, **Tascam**, **RØDE Wireless PRO**, **Tentacle Sync E**, **Deity TC-1** — 16/24/32-bit float poly-WAV (`bext` `TimeReference`), AIFF, FLAC, M4A, MP3 + non-destructive **SMPTE 12M Audio LTC** decoding + **Anti-Phase stereo cable protection** |
| **Full Roundtrip Timeline Formats** | **OpenTimelineIO (`.otio`)** (DaVinci Resolve Free & Studio, Recommended) · **FCPXML (`.fcpxml` / `.fcpxmld`, `v1.9`–`v1.13`)** (DaVinci Resolve & Final Cut Pro) · **Stereo-Fixed FCP7 XML (`.xml`)** (Premiere Pro & DaVinci Resolve) · **Linked-Media AAF (`.aaf`)** (Avid Media Composer, Pro Tools, DaVinci Resolve) · **Resolve Studio Pull / Push** (via File menu) |
| **Zero-Compound-Clip Cleanups** | Wrong-clock-safe **Chronological Unsynced Placement** · **Remove Common Gaps** · **Cut Lone Recorder Audio** (`±2s` handles) · **Auto-Split Long Audio at Silence** · **Auto-Bake Drift-Free WAVs** (`_ConformedAudio/`) |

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
| `crates/sync-model` | Exact `RationalTime`, 8 broadcast/cinema `FrameRate`s (`23.976–60 fps`), `.syncproj` JSON persistence, `TimecodeSyncPolicy`, `UnmatchedExportMode`, chronological layout, `reset_sync`, `DriftWarning`, `SyncMode`. |
| `crates/sync-cache` | Fast `BLAKE3` head/tail file hashing, 4-level min/max waveform mipmaps (`256/1024/4096/16384`), LRU `DiskCache`. |
| `crates/sync-dsp` | Pure-Rust **SMPTE 12M Audio LTC demodulator** & smart multi-channel speech/LTC channel picker, anti-aliased mono downsampling, STFT landmark fingerprinter (`FxHash`), speech-active soft-AGC + 4-band zero-phase reverb rescue, band-limited GCC-PHAT, clock-drift detector, and Rubato/sinc drift resampler. |
| `crates/sync-solver` | Triangle cycle-consistency pruning, chronological timestamp tie-breaking, per-track non-overlap enforcement, locked-clip anchoring, Huber IRLS refinement, consensus clock attribution, and island compaction. |
| `crates/sync-engine` | `MediaDecoder` trait, pure-Rust **SMPTE ST 377-1 MXF KLV reader** (`mxf.rs`), `SymphoniaMediaDecoder`, Safe Auto Hybrid TC/LTC + Audio `SyncEngine`, `conform_drifted_wav`, and adversarial QA test suite. |
| `crates/sync-interchange` | Pure-Rust **OpenTimelineIO (`.otio`, `Timeline.1`/`Clip.2`)**, **FCPXML v1.9–v1.13** (V1 primary storyline, embedded SMPTE TC), **Stereo-Fixed FCP7 XMEML (`.xml`)**, and Linked-Media **AAF** planner (SMPTE ST 330M Basic UMIDs). |
| `crates/sync-ffi` | UniFFI 0.33 bindings (`SyncSession`, `ForeignMediaDecoder`, native MXF & LTC channel analysis helpers) targeting Swift 6. |
| `crates/sync-cli` | Cross-platform CLI (`sync`, `roundtrip`, `conform-drift`, `inspect`). |
| `crates/sync-bench` | Full-day noisy wedding multicam stress-test harness. |
| `native/aaf-shim` | C++17 C ABI shim for AMWA AAF SDK linked-media `.aaf` generation & CTest suite. |
| `scripts/` | Bundled pure-Python `pyaaf2` binary `.aaf` reader/writer (`aaf_importer.py`, `aaf_exporter.py`) + DaVinci Resolve Studio Scripting API bridge (`resolve_bridge.py`). |
| `macos/` | Native Swift 6 / SwiftUI / Metal app (`AVFoundationMediaDecoder` with Sony `NonRealTimeMeta`, QuickTime `tmcd`, BWF `bext`, native MXF, VFR detection, & multi-channel LTC rejection; `ExportTimelineSheet`; `MetalWaveformRenderer`; `WaveformTimelineView`; `AafExportService`; Sparkle 2 `UpdaterController`; XcodeGen `project.yml`; DMG packager). |

</details>

<details id="-build-from-source">
<summary><strong>Build from Source &amp; CLI Usage</strong></summary>

<br/>

```bash
# 1. Run all Rust, C++, and Python tests + benchmark (macOS or Linux)
cargo test --workspace
cargo run --release -p sync-bench
cmake -S native/aaf-shim -B native/aaf-shim/build && cmake --build native/aaf-shim/build && ctest --test-dir native/aaf-shim/build --output-on-failure
python3 -m unittest discover -s scripts -p "test_*.py" -v

# 2. Build Universal macOS App & DMG (macOS 14+ · Xcode 16+ · XcodeGen)
rustup target add aarch64-apple-darwin x86_64-apple-darwin
brew install xcodegen
./macos/scripts/build_rust_xcframework.sh
./macos/scripts/package_dmg.sh 0.9.0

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
