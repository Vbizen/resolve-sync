<div align="center">

<img src="docs/assets/logo.png" alt="ResolveSync Logo" width="112" height="112" />

# ResolveSync

### Fast, zero-lag, open-source macOS multicam audio & timecode sync for DaVinci Resolve, Adobe Premiere Pro, Final Cut Pro & Avid.

[![Download Latest](https://img.shields.io/github/v/release/Vbizen/resolve-sync?style=for-the-badge&color=2563eb&label=Download)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![macOS Universal](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon%20%2B%20Intel-6366f1?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/Vbizen/resolve-sync/releases/latest)
[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-10b981?style=for-the-badge)](LICENSE)

<br/>

<p align="center">
  <a href="#-one-click-terminal-install-recommended"><strong>⚡ One-Click Terminal Install</strong></a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="https://github.com/Vbizen/resolve-sync/releases/latest"><strong>⬇️ Download Mac App (.dmg)</strong></a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-3-step-timeline-roundtrip">Workflow</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-whats-new-in-v091">What's New</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-supported-cameras--exports">Cameras &amp; Exports</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-verified-benchmarks">Benchmarks</a>
  &nbsp;&nbsp;•&nbsp;&nbsp;
  <a href="#-architecture--build-from-source">Build</a>
</p>

<p align="center"><sub>Free &amp; open source · No account required · Processes all footage 100% offline on your Mac</sub></p>

<br/>

<img src="docs/assets/hero-banner.svg" alt="ResolveSync — Native macOS Multicam Audio Sync Workspace" width="100%" />

</div>

---

## ⚡ One-Click Terminal Install (Recommended)

> **Requirements:** macOS 14 Sonoma, 15 Sequoia, or 26 Tahoe (Universal **Apple Silicon M1–M4 + Intel**) · DaVinci Resolve (Free or Studio), Adobe Premiere Pro, Final Cut Pro, or Avid Media Composer.

Install, verify checksums & bundle signature, clear the macOS Gatekeeper warning automatically, move to `/Applications`, and launch **ResolveSync** in **one command**:

1. Open the **Terminal** app on your Mac *(press `⌘ Space`, type **Terminal**, press **Enter**)*.
2. Copy & paste this single line and press **Enter**:

```bash
curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash
```

3. Done — **ResolveSync** installs itself to `/Applications/ResolveSync.app` and opens automatically.

<details>
<summary><strong>Advanced Terminal Installer Options (Specific Version / Side-by-Side / Local File)</strong></summary>

```bash
# Install a specific release side-by-side without replacing your existing app:
curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash -s -- --version v0.9.1 --name "ResolveSync 0.9.1"

# Install from an already-downloaded .dmg or .zip:
curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash -s -- --local ~/Downloads/ResolveSync-0.9.1-universal.dmg

# Install without auto-launching:
curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash -s -- --no-launch
```

</details>

<details>
<summary><strong>Manual DMG Install (Without Terminal Installer)</strong></summary>

1. Download **`ResolveSync-0.9.1-universal.dmg`** from [**GitHub Releases**](https://github.com/Vbizen/resolve-sync/releases/latest).
2. Open the `.dmg` file and drag **ResolveSync** into your **Applications** folder.
3. **One-time fix if macOS won't open it** *(because it's free & open-source without a paid Apple Developer ID)*:
   - Open the **Terminal** app on your Mac.
   - Paste this line and press **Enter** *(nothing will pop up — that means it worked)*:
     ```bash
     xattr -cr /Applications/ResolveSync.app
     ```
   - Close Terminal and open **ResolveSync** from Applications.

</details>

---

## 🎬 3-Step Timeline Roundtrip

> **Import → Synchronize → Export.** No timecode generator required.

<table>
<tr>
<td width="33%" valign="top">

### 1. Drop Your Timeline
Stack each camera and external audio recorder on its own track in your editor, export your timeline (**OTIO**, **FCPXML**, **XML**, or **AAF**), and drop it into ResolveSync.

</td>
<td width="33%" valign="top">

### 2. Click Synchronize
ResolveSync's 5-layer pure-audio & timecode engine aligns every camera and recorder across disconnected recording groups on a 120 Hz Metal timeline map.

</td>
<td width="33%" valign="top">

### 3. Export & Edit
Export straight back to your NLE (or as a **Final Cut Pro Native Multicam Clip**) — preserving original resolution, mixed FPS, sample rates, channels, and source trims.

</td>
</tr>
</table>

---

## ✨ What's New in v0.9.1

- **DaVinci Resolve Flat Dark Studio Workspace** — Glare-free flat charcoal surfaces (`#181818`–`#2D2D2D`), a single uncluttered `44pt` top bar (`Import` → `Synchronize` → calm green `Synced ✓` → `Export...`), **`Fill Window`** automatic track height sizing, 100% opaque solid video & audio waveform bars, unified dark scrollable popovers for **`Groups` / `Synced` / `Unmatched` / `Drift` / `Review`** with `◀ Prev` / `Next ▶` stepping, and non-intrusive auto-fading bottom-right status toasts.
- **Final Cut Pro Native Multicam Export (3 Modes)** — Export **`Standard Synchronized Timeline`**, **`Native Multicam Clip`** (standalone `<mc-clip>` in `<event>` for instant FCP Angle Viewer switching + ready `<project>`), or **`Both Timeline & Multicam`** across **FCPXML `v1.9`–`v1.14`** (`.fcpxml` & `.fcpxmld`). Keeps unmatched clips trailing cleanly on each camera's own angle, prevents silent overlap displacement via deterministic overflow angles, and auto-selects the earliest available camera & master recorder audio.
- **True Mixed-FPS & Original Metadata Preservation** — Preserves imported timeline resolution (HD, UHD, DCI 4K, Vertical, Custom), start timecode, DF/NDF, pixel aspect ratio, **13 exact rational frame rates (`23.976` through `120` fps)**, source `in`/`out` trims, **44.1 / 48 / 88.2 / 96 / 192 kHz** audio sample rates, and **mono / stereo / 4-ch / 6-ch / 8-ch** audio tracks without silent clamping or downmixing.
- **5-Layer Pure-Audio Sync Engine + False-Match Guard** — Built for real wedding & event shoots: automatic **Anti-Phase stereo cable protection** (`L = -R`), STFT acoustic landmarks, voice-band GCC-PHAT with thread-local FFT workspace reuse, **4-Band Log-Energy FFT Global Rescue** for reverberant halls & loud DJ music, Pass 2 ambiguity guard (leaves genuinely ambiguous clips unmatched rather than guessing wrong), wrong-clock-safe `Clip Order` hints, and earlier 60s clock drift detection.
- **Smart Re-Sync, Crash Recovery & NAS-Safe Performance** — One-click **`Retry Unmatched`** (locks all verified clips as anchors and re-runs Deep Rescue on unmatched clips only), **`Undo Sync`**, atomic background autosave & startup **Crash Recovery**, **Duplicate Sony Filename relink protection**, redacted **Diagnostic Reports**, and adaptive **`Auto` / `Local SSD` / `External HDD` / `NAS SMB`** I/O concurrency throttling so Synology/SMB shares never thrash.
- **Pre-Export & Post-Export Validation with Atomic Writes** — Every exported `.otio`, `.fcpxml`/`.fcpxmld`, `.xml`, and `.aaf` is written to a temp target, re-parsed and structurally verified (clip counts, absolute positions, source trims, angles, channels, sample rates), and atomically swapped so failed exports can never corrupt an existing file or lose your sync results.

---

## 🎥 Supported Cameras & Exports

| Category | Supported Formats & Standards |
| :--- | :--- |
| **Sony Cinema & Mirrorless** | **FX3 / FX30 / A7S III / A7 IV / A1 / ZV-E1** (XAVC-S / HS / S-I `.MP4` & Atomos `.MOV` with embedded `NonRealTimeMeta` `LtcChangeTable` or `*M01.XML` sidecar, 50p/59.94p/120p, 4-ch XLR handles) · **FX6 / FX9 / FS7 / Burano** (pure-Rust native **MXF** KLV timecode + 24-bit PCM audio) |
| **Canon · Blackmagic · Panasonic · Nikon · Fuji · ARRI · RED · Mobile** | **Canon** (`.MP4` / `.MOV` / `.MXF` / `.CRM`), **Blackmagic** (`.BRAW` / `.MOV`), **Panasonic** (`.MOV` / `.MP4` / `.MXF`), **Nikon** (`.MOV` / `.NEV`), **Fujifilm** (`.MOV` / `.MP4`), **ARRI** (`.MXF` / `.MOV`), **RED** (`.R3D` via `ffprobe`), **DJI / GoPro / iPhone** (`.MP4` / `.MOV` + **VFR detection badge**) |
| **Audio Recorders & LTC Generators** | **Zoom F8n / F6 / F3 / H-series**, **Sound Devices MixPre / 8-Series**, **Tascam**, **RØDE Wireless PRO**, **Tentacle Sync E**, **Deity TC-1** — 16/24/32-bit float poly-WAV (`bext` `TimeReference`, 44.1–192 kHz, multi-channel), AIFF, FLAC, M4A, MP3 + non-destructive **SMPTE 12M Audio LTC** decoding + **Anti-Phase stereo cable protection** |
| **Universal Roundtrip Formats** | **Auto (Match Imported Format)** · **OpenTimelineIO (`.otio`)** (DaVinci Resolve Free & Studio, Premiere Pro) · **FCPXML (`.fcpxml` / `.fcpxmld`, `v1.9`–`v1.14`, Standard Timeline + Native Multicam + Both)** (Final Cut Pro & DaVinci Resolve) · **XMEML v5 (`.xml`)** (Premiere Pro & DaVinci Resolve) · **Linked-Media AAF (`.aaf`)** (Avid Media Composer, Pro Tools, DaVinci Resolve) |
| **Non-Destructive Defaults & Opt-In Cleanups** | Original gaps, unmatched clips (trailing cleanly on their own camera track), sample rates, channels & mixed FPS preserved by default · Opt-in **Chronological Unsynced**, **Separate B-Roll Track**, **Remove Common Gaps**, **Cut Lone Recorder Audio** (`±2s` handles), **Auto-Split Long Audio at Silence**, and **Auto-Bake Drift-Free WAVs** (`_ConformedAudio/`) |

---

## 📊 Verified Benchmarks

Measured directly by `cargo run --release -p sync-bench` on v0.9.1 CI across a **500-clip full-day noisy wedding multicam shoot** (5 cameras + 2 external recorders, `485` syncable clips + `15` unrelated B-roll clips, `3` disconnected time islands, reverberant venue noise, and `-35.0 ppm` recorder clock drift):

| Metric | Measured v0.9.1 Result | Target |
| :--- | :---: | :---: |
| **Full-Day Shoot Size** | **500 clips** (485 syncable + 15 B-roll) | Unlimited capacity |
| **Total End-to-End Sync Time** | **15.2 s** *(ingest 3.1s · index 3.5s · GCC-PHAT 6.2s · rescue 2.4s · solve < 1ms)* | Fast multi-core |
| **Sync Recall** | **100.00%** (`485 / 485`) | ≥ 99% |
| **False Positives (Unrelated B-Roll)** | **0%** (`0 / 15`) | 0% |
| **Disconnected Recording Groups** | **3 / 3** exact | Exact |
| **Median Timing Error** | **0.011 ms** *(~0.0003 frames @ 24 fps)* | < 1.0 ms |
| **P95 Timing Error** | **0.932 ms** *(~0.022 frames @ 24 fps)* | < 5.0 ms |
| **Clock Drift Detection** | **`-35.0 ppm`** (`1 / 1` exact device, `~21.0 ms` / `0.50 frames`) | Exact device |
| **Lock & Re-Sync Disk Cache Speedup** | **2.7× faster** (`24 ms` cold → `9 ms` warm, **`0.000 ms`** anchor error) | Instant re-sync |
| **Automated Regression Suite** | **100% Pass** (`68` Rust tests incl. `1,005`-clip stress & `14` mixed-FPS pairs · C++17 AAF · Python AAF) | 100% Pass |

---

## 🏗 Architecture & Build from Source

<details>
<summary><strong>Pipeline Diagram</strong></summary>

<br/>

<div align="center">
  <img src="docs/assets/pipeline-diagram.svg" alt="ResolveSync End-to-End Pipeline" width="100%" />
</div>

</details>

<details>
<summary><strong>Workspace Modules (12 Components)</strong></summary>

<br/>

| Module | Responsibility |
| :--- | :--- |
| `crates/sync-model` | Exact `RationalTime` with overflow-safe `i128` math, 13 rational `FrameRate`s (`23.976–120 fps`), `TimelineMetadata` & provenance, `RetimingKind`, `.syncproj` JSON persistence with backward-compatible schema migration, `TimecodeSyncPolicy`, `UnmatchedExportMode`, `DriftWarning`, `SyncMode`. |
| `crates/sync-cache` | Fast `BLAKE3` head/tail file hashing, 4-level min/max waveform mipmaps (`256/1024/4096/16384`), LRU `DiskCache`. |
| `crates/sync-dsp` | Pure-Rust **SMPTE 12M Audio LTC demodulator** & smart multi-channel speech/LTC picker, anti-aliased mono downsampling, STFT landmark fingerprinter (`FxHash`) with cached Hann/FFT plan, speech-active soft-AGC + 4-band zero-phase reverb rescue, thread-local FFT GCC-PHAT, clock-drift detector, and Rubato/sinc drift resampler. |
| `crates/sync-solver` | Triangle cycle-consistency pruning, Pass 2 ambiguity guard, chronological timestamp tie-breaking, per-track non-overlap enforcement, locked-clip anchoring, Huber IRLS refinement, consensus clock attribution, and island compaction. |
| `crates/sync-engine` | `MediaDecoder` trait, pure-Rust **SMPTE ST 377-1 MXF KLV reader** (`mxf.rs`), `SymphoniaMediaDecoder`, Safe Auto Hybrid TC/LTC + Audio `SyncEngine`, `conform_drifted_wav`, and adversarial QA test suite. |
| `crates/sync-interchange` | Pure-Rust **OpenTimelineIO (`.otio`)**, **FCPXML `v1.9`–`v1.14` (`.fcpxml`/`.fcpxmld`)** with **3-mode Native Multicam**, **XMEML v5 (`.xml`)**, Linked-Media **AAF** planner (SMPTE ST 330M Basic UMIDs), and centralized pre/post-export DOM validation & atomic file writes (`validate.rs`). |
| `crates/sync-ffi` | UniFFI 0.33 bindings (`SyncSession`, `ForeignMediaDecoder`, Smart Re-Sync `lock_verified_clips`, preflight & post-export validation) targeting Swift 6. |
| `crates/sync-cli` | Cross-platform CLI (`sync`, `roundtrip`, `conform-drift`, `inspect`). |
| `crates/sync-bench` | Full-day 500-clip noisy wedding multicam stress-test harness. |
| `native/aaf-shim` | C++17 C ABI shim for AMWA AAF SDK linked-media `.aaf` generation & CTest suite. |
| `scripts/` | One-click macOS Terminal installer (`install_macos.sh`) + bundled pure-Python `pyaaf2` binary `.aaf` reader/writer (`aaf_importer.py`, `aaf_exporter.py`). |
| `macos/` | Native Swift 6 / SwiftUI / 120 Hz Metal app (DaVinci Flat Dark Studio UI, `AVFoundationMediaDecoder` with Sony `NonRealTimeMeta`, QuickTime `tmcd`, BWF `bext`, native MXF, VFR detection, multi-track channel summing & adaptive SSD/HDD/NAS I/O; `ExportTimelineSheet`; `MetalWaveformRenderer`; `WaveformTimelineView`; `DiagnosticExporter`; Sparkle 2 `UpdaterController`; XcodeGen `project.yml`; universal macOS 14.0+ DMG packager). |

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

# 2. Build Universal macOS 14.0+ App, DMG, ZIP & SHA-256 checksums (Apple Silicon + Intel)
rustup target add aarch64-apple-darwin x86_64-apple-darwin
brew install xcodegen
./macos/scripts/build_rust_xcframework.sh
./macos/scripts/package_dmg.sh 0.9.1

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
  <p>If <strong>ResolveSync</strong> saves you editing time, consider giving it a ⭐ on GitHub!</p>
  <p>Licensed under the <strong><a href="LICENSE">GNU General Public License v3.0</a></strong> · Free &amp; open source forever · <a href="CHANGELOG.md">Changelog</a> · <a href="CONTRIBUTING.md">Contribute</a></p>
</div>
