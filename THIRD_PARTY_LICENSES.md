# Third-Party Notices & Licenses

EasyCompressor itself is licensed under the [MIT License](LICENSE).

## FFmpeg & ffprobe (External Process)

EasyCompressor does **not** statically link or bundle FFmpeg source code or binaries inside this repository. Instead, it invokes user-provided or user-requested `ffmpeg` and `ffprobe` executables as separate external processes.

- **Official Project & Legal Information**: https://ffmpeg.org/legal.html
- **Source Code**: https://ffmpeg.org/download.html
- **License**: FFmpeg is licensed under the GNU Lesser General Public License (LGPL) version 2.1 or later. However, FFmpeg incorporates several optional parts and optimizations (such as `libx264` and `libx265`) that are covered by the GNU General Public License (GPL) version 2 or later, or GPL version 3. If those components are enabled in the FFmpeg build you use, the resulting binary is governed by the GPL.

### Optional On-Demand Download Source (Apple Silicon)

When a user explicitly clicks **下载并安装 FFmpeg** inside Settings, EasyCompressor downloads a pinned, code-signed Apple Silicon (`arm64`) macOS build of `ffmpeg` and `ffprobe` to the app's local Application Support directory after verifying its SHA-256 checksum and code signature:

- **Provider**: Martin Riedl macOS FFmpeg Builds — https://ffmpeg.martin-riedl.de/
- **Pinned Version**: FFmpeg 9.0.2 (`arm64`)
- **Build Configuration & Corresponding Source**: Available on the provider's release page above and via the official FFmpeg source archive (https://ffmpeg.org/download.html).

Users may alternatively install FFmpeg independently (for example via Homebrew: `brew install ffmpeg`) and select it in Settings.

## Apple System Frameworks

EasyCompressor uses standard macOS system frameworks provided by Apple (SwiftUI, AppKit, AVFoundation, AVKit, CoreImage, CoreVideo, Accelerate, CryptoKit, UserNotifications, Synchronization), subject to Apple's macOS SDK terms.
