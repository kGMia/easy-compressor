# EasyCompressor

[English](README.md) | 简体中文 | [繁體中文（台灣）](README.zh-Hant.md)

> **当前状态：正在开发中（WIP）**  
> 本项目目前仍处于积极开发阶段，尚未发布正式签名／公证发行版。功能、参数结构与界面细节仍可能持续调整，欢迎从源码构建体验或反馈问题。

面向 **Apple Silicon (arm64)** 与 **macOS 26+** 的原生 SwiftUI 视频压缩与画质对比工作台。通过独立外部进程驱动 `ffmpeg` / `ffprobe`，兼顾透明可控的编码参数、自适应画面分析、无缝分段质量编码与原生 macOS 交互体验。

> **系统要求**：Apple Silicon Mac（M 系列芯片） · macOS 26.0 或更高版本 · Xcode 26 / 27（Swift 6）

## 核心特性

- **多编码器与硬件加速**：支持 **AV1 (SVT-AV1)**、**HEVC (x265 / VideoToolbox)**、**H.264 (x264 / VideoToolbox)** 与 **VP9**；支持 VideoToolbox 恒定质量（`-q:v`）、离线策略（质量 / 速度 / 节能）以及失败自动回退软件的硬件解码。
- **自适应画面分析与三档质量推荐**：
  - 使用 Apple `Accelerate` (`vDSP`) 向量化计算帧间运动与空间细节残差，按设备核心数与内存自动扩展采样窗口（3 / 5 / 7 窗口，每窗最多 2 帧）。
  - 在设置中提供 **画质优先（CRF −1）/ 均衡（默认）/ 体积优先（CRF +1）** 三档推荐质量倾向。
- **自动识别 + 无缝分段质量编码**：
  - **两阶段复杂度扫描**：全片最高 2 fps 连续场景切点与亮度扫描 + 每场景双点高分辨率空间纹理复核，自动标注**暗场保护**、**高动态/高细节**、**细腻纹理**与**静态/低复杂度**区间，也可手动微调或拾取播放器时间点。
  - **零接缝封装管线**：各段仅独立编码纯视频流（统一编码器、像素格式、色彩参数与 `90000` 时间基，均以 IDR 关键帧起编），最终通过 `concat demuxer` 无损拼接视频，同时从原文件单次连续封装音轨、字幕、章节与 MKV 字体附件，避免接缝爆音与音画漂移。
- **单播放器同步对比与静帧对比**：支持 **并排 / 分隔滑动 / 原片 / 输出** 视图、1–8× 同步缩放与缩略导航、音轨逐轨监听，以及试编码与成片对比。
- **完整日常媒体工作流**：
  - 原生多选队列、拖拽排序、转码前批量预检、当前项后停止、失败续跑与整组撤销。
  - HDR10 / HLG 静态元数据保留与 `zscale` + `tonemap` HDR→SDR 映射。
  - MKV 音轨/字幕编号选择、默认轨与语言/标题编辑、SRT/ASS/SSA 随剪切自动裁切、字体附件复制与输出复核。
  - 后台转码防系统空闲睡眠、Dock 实时进度条与完成汇总通知。
- **多语言本地化与设置内切换**：内置**简体中文（`zh-Hans`）**、**繁体中文（台湾，`zh-Hant`）**与**英文（`en`）**，可在 **设置 → 外观与语言 → 界面语言** 中实时切换。

## 快速开始

### 1. 从源码构建（Xcode）
1. 克隆本仓库并用 Xcode 打开 `EasyCompressor.xcodeproj`。
2. 在 Project / Target 的 **Build Settings** 中确认：
   - **macOS Deployment Target**：`26.0`
   - **Architectures**：`arm64`（Apple Silicon）
3. 确认 `Localizable.xcstrings` 已加入 `EasyCompressor` target 的 **Copy Bundle Resources**，且在 Project → **Info → Localizations** 中启用了 `English`、`Chinese, Simplified (zh-Hans)` 与 `Chinese, Traditional (zh-Hant)`。
4. 选择 **`EasyCompressor`** scheme，执行 **Product → Run**（或 **Product → Test** 运行 `CompressorCoreTests` 核心单元测试）。

### 2. 配置 FFmpeg 引擎
EasyCompressor 不在仓库中打包 FFmpeg 二进制文件，首次运行提供三种配置方式（均位于 **设置 → 转码引擎**）：
- **应用内一键下载（推荐）**：按需下载经 SHA-256 摘要与代码签名校验的 Apple Silicon 固定版本 FFmpeg（支持网络波动自动重试最多 3 次），安装到应用专用目录，无需管理员权限。
- **Homebrew 安装**：在终端执行 `brew install ffmpeg`，应用会自动探测 `/opt/homebrew/bin`。
- **手动指定目录**：点击「选择已有引擎…」，选择包含 `ffmpeg` 与 `ffprobe` 的文件夹。

## 目录结构

```text
Sources/
├── CompressorCore/      # 纯 Swift 6 核心库：参数规划、FFmpeg 命令构造、vDSP 画面分析、分段编码、字幕裁切、复核与本地化
└── CompressorApp/       # macOS SwiftUI 应用：工作台、检查器、同步对比视图、预设库与多语言资源
    └── Resources/
        └── Localizable.xcstrings
Tests/
└── CompressorCoreTests/ # Swift Testing 单元测试与集成测试
Config/
└── Info.plist           # 应用元数据、文件关联与多语言声明
```

## 开源许可与第三方说明

- **EasyCompressor 本体**：采用 [MIT License](LICENSE) 开源。
- **FFmpeg / ffprobe**：以独立外部进程方式调用，不静态链接或随源码仓库分发。关于 FFmpeg 的 LGPL / GPL 许可边界及第三方预编译构建来源，请查阅 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
