# Contributing to ResolveSync

Thank you for helping make **ResolveSync** the best open-source multicam audio sync tool for DaVinci Resolve editors!

Whether you are a video editor reporting real-world camera footage edge cases or a Rust/Swift engineer improving DSP speed and native macOS polish, your contributions are welcome.

---

## Ways to Contribute

1. **Report real-world footage issues** — Include camera models, codec/container (`MP4`, `MOV`, `MXF`, `BRAW`, poly-WAV), frame rate, and an exported Diagnostic Report (`ResolveSync → Export Diagnostic Report...`, which strips all file paths and private media).
2. **Test releases on macOS** — Download the latest `.dmg` from [GitHub Releases](https://github.com/Vbizen/resolve-sync/releases) and share feedback on wedding/event/podcast multicam projects.
3. **Submit Pull Requests** — Help tackle items on our open-source roadmap (e.g., `symphonia`/`rubato` pure-Rust audio decoding, `MPVKit`/`FFmpegKit` universal codec preview, `OpenTimelineIO` interchange, timeline UX polish).

---

## Development Setup

### Core Rust Engine (Linux or macOS)
```bash
# Run all workspace unit & integration tests
cargo test --workspace

# Run the 500-clip synthetic wedding benchmark
cargo run --release -p sync-bench

# Build and test the C++ linked-media AAF shim
cmake -S native/aaf-shim -B native/aaf-shim/build
cmake --build native/aaf-shim/build
ctest --test-dir native/aaf-shim/build --output-on-failure

# Run DaVinci Resolve Studio Python bridge unit tests
python3 -m unittest scripts/test_resolve_bridge.py -v
```

### Native macOS App (macOS 14+ · Xcode 16+ · XcodeGen)
```bash
rustup target add aarch64-apple-darwin x86_64-apple-darwin
brew install xcodegen

# Build universal Rust XCFramework & regenerate UniFFI Swift bindings
chmod +x macos/scripts/build_rust_xcframework.sh
./macos/scripts/build_rust_xcframework.sh

# Generate ResolveSync.xcodeproj (SwiftPM fetches Sparkle automatically)
cd macos && xcodegen generate
open ResolveSync.xcodeproj
```

> **Note:** Do not commit `macos/ResolveSync.xcodeproj` — edit `macos/project.yml` and regenerate with `xcodegen generate`.

---

## Pull Request Guidelines

- Keep PRs focused and well-scoped.
- Ensure `cargo test --workspace`, `cargo run --release -p sync-bench`, CTest, and Python unit tests pass before opening a PR.
- Swift code targets **Swift 6 strict concurrency**:
  - Keep audio render/tap callbacks (`AVAudioMixerNode.installTap`) inside `nonisolated static` helpers so CoreAudio real-time threads never trigger `@MainActor` assertions.
  - Never block the Swift cooperative thread pool (`Task.detached` / `DispatchSemaphore.wait()`) during Rust FFI or media decoding — use GCD background queues.
- All contributions are licensed under the **GNU General Public License v3.0** (`GPL-3.0-only`).
