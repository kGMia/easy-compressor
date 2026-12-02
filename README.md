# EasyCompressor

English | [简体中文](README.zh-Hans.md) | [繁體中文（台灣）](README.zh-Hant.md)

> **Status: Active Development (WIP)**  
> EasyCompressor is currently under active development and has not yet had a formal signed/notarized release. Features, settings schemas, and UI details may continue to evolve. You are welcome to build from source, explore the codebase, and report issues.

A native SwiftUI video compression and visual comparison workbench built for **Apple Silicon (arm64)** and **macOS 26+**. EasyCompressor drives `ffmpeg` and `ffprobe` as standalone external processes, combining transparent encoding controls, adaptive content analysis, seamless segmented quality encoding, and native macOS ergonomics.

> **Requirements**: Apple Silicon Mac (M-series) · macOS 26.0 or later · Xcode 26 / 27 (Swift 6)

## Key Features

- **Multi-Codec & Hardware Acceleration**: Supports **AV1 (SVT-AV1)**, **HEVC (x265 / VideoToolbox)**, **H.264 (x264 / VideoToolbox)**, and **VP9**; includes VideoToolbox constant quality (`-q:v`), offline encoding strategies (Quality / Speed / Efficiency), and hardware decoding with automatic software fallback.
- **Adaptive Content Analysis & 3-Tier Quality Bias**:
  - Uses Apple `Accelerate` (`vDSP`) to measure temporal motion and spatial detail residuals, scaling sampling depth automatically based on CPU core count and memory (3 / 5 / 7 windows, up to 2 spatial frames per window).
  - Offers three recommendation bias presets in Settings: **Quality First (CRF −1)**, **Balanced (Default)**, and **Smaller Size (CRF +1)**.
- **Auto-Detected & Seamless Segmented Quality Encoding**:
  - **Two-Pass Complexity Analysis**: Scans the full timeline at up to 2 fps to snap segment boundaries to real scene cuts and luma distributions, then runs dual-point high-resolution spatial texture verification per scene. Automatically identifies **Dark Scene Protection**, **High Action / High Detail**, **Fine Texture**, and **Static / Low Complexity** segments—all manually editable in the Inspector.
  - **Seamless Concatenation Pipeline**: Encodes each segment's video stream independently with identical codec, pixel format, color metadata, and `90000` timescale (starting on IDR keyframes), then losslessly concatenates video via FFmpeg's `concat` demuxer while muxing continuous audio, subtitles, chapters, and MKV font attachments in a single pass.
- **Synchronized & Still-Frame Visual Comparison**: Supports **Side by Side / Split Slider / Source / Output** views, 1–8× synchronized zoom with a region navigator, per-side audio track monitoring, and both trial-encode and final-output comparisons.
- **Complete Daily Media Workflow**:
  - Native multi-select queue, drag-to-reorder, batch preflight validation, stop-after-current, resume-remaining, and batch undo.
  - HDR10 / HLG static metadata preservation and `zscale` + `tonemap` HDR-to-SDR conversion.
  - MKV audio/subtitle track selection, default track and language/title editing, automatic SRT/ASS/SSA subtitle trimming, font attachment preservation, and post-encode output verification.
  - Idle sleep prevention while encoding, real-time Dock progress bar, and batch completion notifications.
- **Localization & In-App Language Switching**: Built-in **English**, **Simplified Chinese (`zh-Hans`)**, and **Traditional Chinese – Taiwan (`zh-Hant`)** localization, switchable live in **Settings → Appearance & Language**.

## Getting Started

### 1. Build from Source (Xcode)
1. Clone this repository and open `EasyCompressor.xcodeproj` in Xcode.
2. Verify in Project / Target **Build Settings**:
   - **macOS Deployment Target**: `26.0`
   - **Architectures**: `arm64` (Apple Silicon)
3. Ensure `Localizable.xcstrings` is included in the `EasyCompressor` target's **Copy Bundle Resources**, and that `English`, `Chinese, Simplified (zh-Hans)`, and `Chinese, Traditional (zh-Hant)` are enabled under Project → **Info → Localizations**.
4. Select the **`EasyCompressor`** scheme and run **Product → Run** (or **Product → Test** to run `CompressorCoreTests`).

### 2. Configure FFmpeg
EasyCompressor does not bundle FFmpeg binaries in this repository. On first launch, choose any of three setup options in **Settings → Transcode Engine**:
- **One-Click In-App Download (Recommended)**: Downloads a pinned Apple Silicon FFmpeg build verified by SHA-256 checksum and code signature (with automatic retry up to 3 times) into the app's private Application Support directory—no admin privileges required.
- **Homebrew**: Run `brew install ffmpeg` in Terminal; the app automatically detects `/opt/homebrew/bin`.
- **Custom Folder**: Click **Choose Existing Engine…** and select a directory containing `ffmpeg` and `ffprobe`.

## Project Structure

```text
Sources/
├── CompressorCore/      # Pure Swift 6 core library: planner, FFmpeg args, vDSP analysis, segmented encoding, subtitle trimming, verification & localization
└── CompressorApp/       # macOS SwiftUI app: workbench, inspector, comparison viewer, preset library & localization resources
    └── Resources/
        └── Localizable.xcstrings
Tests/
└── CompressorCoreTests/ # Swift Testing unit and integration tests
Config/
└── Info.plist           # App metadata, document types, and localization declarations
```

## Licensing & Third-Party Notices

- **EasyCompressor**: Licensed under the [MIT License](LICENSE).
- **FFmpeg / ffprobe**: Invoked strictly as independent external executables and not statically linked or redistributed with this repository. See [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for FFmpeg LGPL/GPL compliance details and third-party build sources.
