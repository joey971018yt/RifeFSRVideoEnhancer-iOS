# RIFE + AMD FSR 1.0 / Apple MetalFX 影片補幀與超分 iOS App

結合 **RIFE v4.7 (Core ML FP16)** 光流補幀模型，以及可自由切換的 **AMD FidelityFX Super Resolution 1.0 (Metal Compute Shader EASU + RCAS)** 與 **Apple 原生 MetalFX Spatial Upscaling (`MTLFXSpatialScaler`)** 的原生 iOS 影片增強工具（支援 iOS 16.0+）。

## 核心功能

- **自由組合開關與雙超分引擎切換**：
  - **單獨開啟補幀**：僅執行 RIFE v4.7 AI 光流補幀（支援 `2x / 3x / 4x / 5x...` 倍率選擇，最高支援 **120 FPS**，內建轉場硬切保護防止果凍偽影）。
  - **單獨開啟超分（可自選演算法）**：
    - **AMD FSR 1.0**：EASU 12-tap 邊緣自適應空間放大 + RCAS 去噪自適應銳化（相容所有支援 Metal 的裝置）。
    - **Apple MetalFX**：呼叫 iOS 16+ 原生 `MTLFXSpatialScaler` 硬體加速空間超分（針對 Apple GPU 深度最佳化）。
    - 兩者皆支援 `1.5x` 與 `2.0x` 放大倍率。
  - **同時開啟補幀 + 超分**：嚴格依照 **「先於原解析度執行 RIFE 補幀 → 後執行所選超分演算法（FSR 1.0 或 Apple MetalFX）」** 流程，在單一 Metal Command Buffer 內直接以 GPU Private Texture 串接，大幅節省記憶體與算力。
- **零拷貝串流架構**：透過 `AVAssetReader` + `CVMetalTextureCache` (`IOSurface`) + `AVAssetWriter` (HEVC 硬體編碼) 逐幀串流處理並自動保留原始音軌，長影片不爆 RAM，亦支援直向/旋轉影片自動校正。

## 下載與安裝 `.ipa`（支援 BariStore / SideStore / AltStore 自動更新）

### 方式一：加入軟體源（推薦，自動偵測新版一鍵更新）
在 **BariStore / SideStore / AltStore** 的「來源（Sources）」加入以下網址：

```text
https://raw.githubusercontent.com/joey971018yt/RifeFSRVideoEnhancer-iOS/main/source.json
```

之後從該來源安裝 **RIFE超分補幀**，往後每次 GitHub 發佈新版 `.ipa` 時，BariStore 會自動在「我的 App」提示新版並支援一鍵覆蓋更新。

### 方式二：直接下載 `.ipa`
1. 前往本儲存庫的 [**Releases 頁面**](../../releases/latest) 下載最新的 `RifeFSRVideoEnhancer-iOS.ipa`。
2. 透過 **BariStore（從連結貼上 `.ipa` 直連）**、**Sideloadly**、**AltStore / SideStore** 或 **TrollStore** 安裝。

## 自行編譯（macOS + Xcode 16+）

```bash
brew install xcodegen
xcodegen generate
open RifeFSRVideoEnhancer.xcodeproj
```

如需重新從官方 PyTorch RIFE v4.7 權重轉換 Core ML 模型：

```bash
python3 scripts/convert_rife_to_coreml.py
```
