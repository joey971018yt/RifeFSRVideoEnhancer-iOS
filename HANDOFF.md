# RifeFSRVideoEnhancer-iOS Agent 接力交接文件 (`HANDOFF.md`)

> 最後更新於 2027-01-01 15:52 (UTC+8)。目前最新發布版本為 **v1.3.0**（build `5`）。

## 1. 當前最新狀態

- **最新版本**：[`v1.3.0`](https://github.com/joey971018yt/RifeFSRVideoEnhancer-iOS/releases/tag/v1.3.0)（`CFBundleShortVersionString = 1.3.0`、`CFBundleVersion = 5`、iOS 16.0+）
- **近期主要變更**：
  - `v1.3.0`：新增輸出碼率控制（低／中／高動態推薦值與自訂拉桿／鍵盤輸入，上限 300 Mbps）
  - `v1.2.0`：新增端到端 10-bit HDR 色彩管線與影片格式參數狀態欄
  - `v1.1.0`：新增可自由切換的 Apple MetalFX Spatial Upscaling 與 AMD FSR 1.0
  - `v1.0.0`：初始版本（RIFE v4.7 Core ML 補幀最高 120 FPS + AMD FSR 1.0 超分）
- **自動更新來源（BariStore / SideStore / AltStore）**：`source.json`（透過 `scripts/update_altsource.py` 自動更新）

---

## 2. Agent 接力協作規範與交接紀錄

> **本專案可能由多個 Agent 輪流協作開發。** 每位 Agent 接手前請先閱讀本節規則與最新紀錄，結束／交接前請在「交接紀錄」**最上方**補上一筆交接紀錄。

### 接力規則
1. **接手前**：先執行 `git status -sb && git log -n 5 --oneline`，確認當前分支、基準 Commit 與未提交改動。
2. **Release 文案須含白話說明（置於更新細節前）**：每次更新的 Release 文案說明（包含 GitHub Release 說明與 `source.json` 的 `localizedDescription`），**除了專業技術術語外，必須同時附上給一般大眾用戶閱讀的白話說明**，讓大眾用戶更容易理解這次更新做了什麼。
   - **排版順序**：請將**白話說明放在技術／更新細節前面**。
   - **建議結構**：
     1. **白話說明（給一般用戶）**：用淺顯直白的語氣說明這次新增了什麼好用功能、修復了什麼問題、對日常使用有什麼幫助（例如畫質更清楚、檔案大小更好控制、不閃退等）。
     2. **技術／更新細節（給進階用戶與開發者）**：保留完整的專業術語、色彩管線／演算法名詞、模組異動、建置編號與相容性資訊。
   - **注意**：`.github/workflows/build-ipa.yml` 目前會自動組合 `NOTES` 發布 Release，更新版本時請同步調整該處文案格式，確保白話說明位於更新細節之前。
3. **純文件提交**：若僅更新文件並推送至 `main`，commit message 請務必加上 `[skip ci]`，避免觸發不必要的 macOS IPA 建置與發布流程。
4. **版本與 Build 同步**：發布新版時需同步遞增 `project.yml` 內的 `CFBundleShortVersionString` 與 `CFBundleVersion`（需大於上一版），以確保 BariStore / SideStore / AltStore 能正確辨識更新。
5. **交接前**：在下方「交接紀錄」最上方新增一筆紀錄（時間、Agent／環境、Commit 狀態、完成內容、主要異動檔案、驗證結果、待辦與注意事項）。

### 標準紀錄模板
```markdown
### YYYY-MM-DD HH:mm (UTC+8) — <Agent 名稱>（<環境>）
- **Commit / 狀態**：`<基準 SHA>` → `<結束 SHA>`（或標註本地未提交改動）
- **完成內容**：...
- **主要異動檔案**：...
- **驗證結果**：...
- **待辦與注意事項**：...
```

### 交接紀錄（最新在前）

#### 2027-01-01 15:52 (UTC+8) — Antigravity（遠端文件維護）
- **Commit / 狀態**：`3bbfbf3` → 本次純文件提交（`[skip ci]`）
- **完成內容**：建立專案首份 Agent 接力文件 `HANDOFF.md`，並納入「Release 文案除專業術語外須含白話說明，且白話說明置於更新細節前面」的規範。
- **主要異動檔案**：`HANDOFF.md`
- **驗證結果**：純文件新增，未修改程式碼或 workflow。
- **待辦與注意事項**：下次發布新版時，請一併將 `.github/workflows/build-ipa.yml` 的 Release `NOTES` 模板調整為「白話說明在前、技術細節在後」的格式。

---

## 3. 核心架構與關鍵檔案

- `project.yml`：XcodeGen 設定檔（Bundle ID：`com.rifefsr.videoenhancer`、iOS 16.0+、相簿讀寫權限、`RifeFlowNet.mlpackage` 編譯後置腳本）。
- `RifeFSRVideoEnhancer/Engine/`：
  - `EnhancementConfig.swift`：增強參數設定。
  - `MetalEnhancerContext.swift`：Metal / MetalFX 運算環境。
  - `RifeCoreMLRunner.swift`：RIFE v4.7 Core ML 光流補幀執行器。
  - `VideoEnhancementPipeline.swift`：`AVAssetReader` + `CVMetalTextureCache` + `AVAssetWriter` 串流處理管線（先原解析度補幀、後超分）。
- `RifeFSRVideoEnhancer/Shaders/VideoEnhancerShaders.metal`：AMD FSR 1.0 (EASU + RCAS) 與相關 GPU 著色器。
- `RifeFSRVideoEnhancer/Models/RifeFlowNet.mlpackage`：Core ML 模型。
- `RifeFSRVideoEnhancer/ViewModels/EnhancerViewModel.swift` & `Views/ContentView.swift`：UI 與狀態管理。
- `scripts/convert_rife_to_coreml.py`：PyTorch RIFE v4.7 → Core ML 轉換腳本。
- `scripts/update_altsource.py`：更新 `source.json`（自動計算大小與 SHA-256）。

---

## 4. 建置與發布流程

- **本地產生 Xcode 工程**：
  ```bash
  brew install xcodegen
  xcodegen generate
  open RifeFSRVideoEnhancer.xcodeproj
  ```
- **CI 自動化（`.github/workflows/build-ipa.yml`）**：
  - 推送至 `main`（未忽略的路徑且未含 `[skip ci]`）會編譯 arm64 Release 未簽名／Ad-Hoc IPA、驗證 `Info.plist` 與 `default.metallib` / `RifeFlowNet.mlmodelc`、發布 GitHub Release 並更新 `source.json`。
  - `.github/workflows/discord-notify.yml` 負責在公開發布後觸發 Discord 通知去重檢查。
