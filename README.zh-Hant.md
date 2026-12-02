# EasyCompressor

[English](README.md) | [简体中文](README.zh-Hans.md) | 繁體中文（台灣）

> **目前狀態：積極開發中（WIP）**  
> 本專案目前仍處於開發階段，尚未釋出正式簽章／公證的發行版本。功能、設定結構與介面細節仍可能持續調整，歡迎從原始碼建置體驗或回報問題。

專為 **Apple Silicon (arm64)** 與 **macOS 26+** 打造的原生 SwiftUI 影片壓縮與畫質比對工作台。透過獨立外部行程驅動 `ffmpeg` / `ffprobe`，兼顧透明可控的編碼參數、自適應畫面分析、無縫分段畫質編碼與原生 macOS 操作體驗。

> **系統需求**：Apple Silicon Mac（M 系列晶片） · macOS 26.0 或更新版本 · Xcode 26 / 27（Swift 6）

## 核心功能

- **多編碼器與硬體加速**：支援 **AV1 (SVT-AV1)**、**HEVC (x265 / VideoToolbox)**、**H.264 (x264 / VideoToolbox)** 與 **VP9**；支援 VideoToolbox 恆定畫質（`-q:v`）、離線策略（畫質／速度／節能）以及失敗自動回退軟體的硬體解碼。
- **自適應畫面分析與三檔畫質建議**：
  - 採用 Apple `Accelerate` (`vDSP`) 向量化計算影格間動態與空間細節殘差，依裝置核心數與記憶體自動調整取樣視窗數（3 / 5 / 7 視窗，每窗最多 2 影格）。
  - 於設定中提供 **畫質優先（CRF −1）／均衡（預設）／體積優先（CRF +1）** 三檔建議畫質傾向。
- **自動辨識 + 無縫分段畫質編碼**：
  - **兩階段複雜度掃描**：全片最高 2 fps 連續場景切點與亮度掃描，搭配每場景雙點高解析度空間紋理複核，自動標記**暗場保護**、**高動態／高細節**、**細膩紋理**與**靜態／低複雜度**區間，亦可於檢閱器中手動微調或擷取播放器時間點。
  - **零接縫封裝流程**：各段僅獨立編碼純影片串流（統一編碼器、像素格式、色彩參數與 `90000` 時間基，均自 IDR 關鍵影格起編），最後透過 `concat demuxer` 無損拼接影片，並自原始檔案單次連續封裝音軌、字幕、章節與 MKV 字型附件，避免接縫爆音與影音不同步。
- **單播放器同步比對與靜態影格比對**：支援 **並排／分隔滑動／原片／輸出** 檢視、1–8× 同步縮放與區域導覽、逐側音軌監聽，以及試編碼與成片比對。
- **完整日常媒體工作流程**：
  - 原生多選佇列、拖曳排序、轉檔前批次檢查、目前項目後停止、剩餘工作續跑與整組還原。
  - HDR10 / HLG 靜態中繼資料保留，以及 `zscale` + `tonemap` HDR→SDR 色調對應。
  - MKV 音軌／字幕編號選擇、預設軌與語言／標題編輯、SRT／ASS／SSA 隨剪輯自動裁切、字型附件保留與輸出複核。
  - 背景轉檔防系統閒置睡眠、Dock 即時進度條與批次完成通知。
- **多語系在地化與應用程式內切換**：內建**繁體中文（台灣，`zh-Hant`）**、**简体中文（`zh-Hans`）**與**英文（`en`）**，可於 **設定 → 外觀與語言 → 介面語言** 即時切換。

## 快速開始

### 1. 從原始碼建置（Xcode）
1. 複製本儲存庫並以 Xcode 開啟 `EasyCompressor.xcodeproj`。
2. 於 Project / Target 的 **Build Settings** 中確認：
   - **macOS Deployment Target**：`26.0`
   - **Architectures**：`arm64`（Apple Silicon）
3. 確認 `Localizable.xcstrings` 已加入 `EasyCompressor` target 的 **Copy Bundle Resources**，並於 Project → **Info → Localizations** 中啟用 `English`、`Chinese, Simplified (zh-Hans)` 與 `Chinese, Traditional (zh-Hant)`。
4. 選擇 **`EasyCompressor`** scheme，執行 **Product → Run**（或 **Product → Test** 執行 `CompressorCoreTests` 核心單元測試）。

### 2. 設定 FFmpeg 引擎
EasyCompressor 不於儲存庫內封裝 FFmpeg 執行檔，首次啟動可於 **設定 → 轉檔引擎** 任選以下三種方式：
- **應用程式內一鍵下載（建議）**：依需求下載經 SHA-256 雜湊與程式碼簽章驗證的 Apple Silicon 固定版本 FFmpeg（網路波動時自動重試最多 3 次），安裝至應用程式專用資料夾，無需管理員權限。
- **Homebrew 安裝**：於終端機執行 `brew install ffmpeg`，應用程式將自動偵測 `/opt/homebrew/bin`。
- **手動指定資料夾**：點擊「選擇現有引擎…」，選取包含 `ffmpeg` 與 `ffprobe` 的資料夾。

## 目錄結構

```text
Sources/
├── CompressorCore/      # 純 Swift 6 核心函式庫：參數規劃、FFmpeg 指令建構、vDSP 畫面分析、分段編碼、字幕裁切、輸出複核與在地化
└── CompressorApp/       # macOS SwiftUI 應用程式：工作台、檢閱器、同步比對檢視、預設集庫與多語系資源
    └── Resources/
        └── Localizable.xcstrings
Tests/
└── CompressorCoreTests/ # Swift Testing 單元測試與整合測試
Config/
└── Info.plist           # 應用程式中繼資料、檔案關聯與多語系宣告
```

## 開源授權與第三方說明

- **EasyCompressor 本體**：採用 [MIT License](LICENSE) 開源授權。
- **FFmpeg / ffprobe**：以獨立外部行程方式呼叫，不靜態連結或隨原始碼儲存庫散佈。關於 FFmpeg 的 LGPL / GPL 授權界線與第三方預編譯建置來源，請參閱 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
