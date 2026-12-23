# ResolveSync — Multicam Audio Sync for DaVinci Resolve

Commercial-grade, wedding-scale (100–500+ stop-start clips, 6–12 hours) multicam audio sync engine with a **portable Rust DSP/solver core** and a **native macOS SwiftUI / AVFoundation / AVAudioEngine app**.

## Architecture

- **`crates/sync-model`** — Exact `RationalTime`, broadcast/cinema `FrameRate`, `.syncproj` JSON persistence, `DriftWarning`, and `SyncConfig`.
- **`crates/sync-cache`** — Fast `BLAKE3` head/tail file hashing (prevents `C0001.MP4` same-name collisions), 4-level min/max waveform mipmaps, and LRU `DiskCache`.
- **`crates/sync-dsp`** — Anti-aliased mono downsampling, Stage 1 STFT peak-pair landmark fingerprinting (`FxHash` inverted index), Pass 2 $O(N \log N)$ spectral-flux onset-envelope rescue, Stage 2 band-limited regularized GCC-PHAT, and clock drift detection.
- **`crates/sync-solver`** — Triangle cycle-consistency outlier pruning, per-track non-overlap enforcement, locked-clip anchoring, Huber IRLS refinement, chronological island compaction, and unmatched clip tail placement.
- **`crates/sync-engine`** — Platform-agnostic `MediaDecoder` trait, cross-platform `WavMediaDecoder`, and parallel cache-backed `SyncEngine`.
- **`crates/sync-interchange`** — Pure-Rust **FCPXML v1.10** writer/parser + Linked-Media **AAF** planner (SMPTE ST 330M Basic UMIDs).
- **`crates/sync-ffi`** — UniFFI 0.33 bindings exposing `SyncSession` and Swift `ForeignMediaDecoder` / `ForeignProgressListener` callbacks.
- **`crates/sync-cli`** — End-to-end CLI (`sync`, `roundtrip`, `inspect`).
- **`crates/sync-bench`** — Synthetic 500-clip noisy wedding stress-test harness.
- **`native/aaf-shim`** — CMake C++ wrapper around the AMWA AAF SDK for linked-media `.aaf` emission.
- **`scripts/resolve_bridge.py`** — DaVinci Resolve Studio Scripting API bridge (`detect`, `pull`, `push`).
- **`macos/`** — Native macOS app (`AVFoundationMediaDecoder`, `MultiTrackAudioEngine`, `LipSyncVideoController`, `WaveformTimelineView`, `SyncWorkspaceViewModel`, XcodeGen `project.yml`, and universal XCFramework build script).

## Quick Verification (Linux / macOS)

```bash
# Run all Rust unit tests across the workspace
cargo test --workspace

# Run the 500-clip synthetic wedding benchmark in release mode
cargo run --release -p sync-bench

# Build and test the C++ linked-media AAF shim
cmake -S native/aaf-shim -B native/aaf-shim/build
cmake --build native/aaf-shim/build
ctest --test-dir native/aaf-shim/build --output-on-failure

# Run DaVinci Resolve Studio bridge unit tests
python3 -m unittest scripts/test_resolve_bridge.py -v
```

## Building the macOS App (on macOS with Xcode 16+ & XcodeGen)

```bash
rustup target add aarch64-apple-darwin x86_64-apple-darwin
chmod +x macos/scripts/build_rust_xcframework.sh
./macos/scripts/build_rust_xcframework.sh
cd macos && xcodegen generate && open ResolveSync.xcodeproj
```
