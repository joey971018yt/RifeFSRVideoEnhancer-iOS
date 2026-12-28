import AVKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var viewModel = EnhancerViewModel()
    @State private var showFileImporter = false
    @FocusState private var isBitrateFieldFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    sourceSelectionSection

                    if let meta = viewModel.sourceMetadata {
                        sourceFormatStatusBar(meta)
                    }

                    colorPipelineSection
                    rifeControlSection
                    fsrControlSection
                    bitrateControlSection
                    pipelineOverviewCard
                    actionAndProgressSection

                    if let res = viewModel.result {
                        resultSection(res)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("RIFE + FSR / MetalFX 增強")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        isBitrateFieldFocused = false
                        viewModel.commitCustomBitrateText()
                    }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie],
                allowsMultipleSelection: false
            ) { importResult in
                Task {
                    await viewModel.handleFileImport(importResult)
                }
            }
        }
    }

    // MARK: - 1. Source Video Picker

    private var sourceSelectionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("來源影片", systemImage: "film.stack")
                    .font(.headline)
                Spacer()
                if viewModel.isLoadingSource {
                    ProgressView()
                        .scaleEffect(0.85)
                }
            }

            if let meta = viewModel.sourceMetadata {
                HStack(spacing: 12) {
                    if let thumb = meta.thumbnail {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 78, height: 78)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    } else {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.secondary.opacity(0.2))
                            .frame(width: 78, height: 78)
                            .overlay(Image(systemName: "video.fill").foregroundStyle(.secondary))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(meta.fileName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 6) {
                            if let tier = meta.resolutionTierTag {
                                formatPill(tier, tint: .accentColor)
                            }
                            formatPill(
                                meta.dynamicRange.badgeText,
                                tint: meta.isHDR ? .orange : (meta.bitDepth >= 10 ? .indigo : .secondary)
                            )
                            formatPill(meta.codecShortName, tint: .secondary)
                        }

                        Text(String(format: "%d×%d · %.2f FPS · %@", meta.displayWidth, meta.displayHeight, meta.nominalFPS, meta.formattedFileSize))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            } else {
                Text("請從相簿或檔案選擇要進行補幀或超分的影片")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }

            HStack(spacing: 10) {
                PhotosPicker(
                    selection: $viewModel.selectedPhotoItem,
                    matching: .videos
                ) {
                    Label("從相簿選擇", systemImage: "photo.on.rectangle")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.accentColor.opacity(0.14))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .disabled(viewModel.isProcessing)

                Button {
                    showFileImporter = true
                } label: {
                    Label("從檔案匯入", systemImage: "folder")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(.tertiarySystemFill))
                        .foregroundStyle(.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .disabled(viewModel.isProcessing)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 1.5 Pre-Processing Video Format Parameter Status Bar

    private func sourceFormatStatusBar(_ meta: VideoMetadata) -> some View {
        let use10Bit = viewModel.options.shouldUse10BitPipeline(for: meta)
        let columns = [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8)
        ]

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("影片格式參數狀態欄", systemImage: "info.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: meta.isHDR ? "sun.max.fill" : "circle.lefthalf.filled")
                        .font(.caption2.weight(.bold))
                    Text(meta.dynamicRange.badgeText)
                        .font(.caption2.weight(.bold))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    meta.isHDR
                        ? Color.orange.opacity(0.18)
                        : (meta.bitDepth >= 10 ? Color.indigo.opacity(0.16) : Color(.tertiarySystemFill))
                )
                .foregroundStyle(
                    meta.isHDR
                        ? Color.orange
                        : (meta.bitDepth >= 10 ? Color.indigo : Color.secondary)
                )
                .clipShape(Capsule())
            }

            LazyVGrid(columns: columns, spacing: 8) {
                formatMetricCell(
                    icon: "aspectratio",
                    label: "解析度",
                    value: "\(meta.displayWidth) × \(meta.displayHeight)"
                )
                formatMetricCell(
                    icon: "speedometer",
                    label: "原始幀率",
                    value: String(format: "%.2f FPS", meta.nominalFPS)
                )
                formatMetricCell(
                    icon: "film",
                    label: "編碼 / 容器",
                    value: "\(meta.codecShortName) · \(meta.containerFormat)"
                )
                formatMetricCell(
                    icon: "paintpalette",
                    label: "色深 / 動態範圍",
                    value: "\(meta.bitDepth)-bit · \(meta.isHDR ? "HDR" : "SDR")",
                    highlight: meta.isHDR
                )
                formatMetricCell(
                    icon: "camera.filters",
                    label: "色彩空間",
                    value: meta.colorInfo.summaryLabel,
                    highlight: meta.colorInfo.isBT2020
                )
                formatMetricCell(
                    icon: "waveform.path.ecg",
                    label: "碼率 / 檔案大小",
                    value: "\(meta.formattedBitrate) · \(meta.formattedFileSize)"
                )
                formatMetricCell(
                    icon: "clock",
                    label: "時長 / 估算幀數",
                    value: "\(meta.formattedDuration) · \(meta.estimatedFrameCount) 幀"
                )
                formatMetricCell(
                    icon: meta.hasAudio ? "speaker.wave.2" : "speaker.slash",
                    label: "音訊軌",
                    value: meta.audioSummary
                )
            }

            HStack(spacing: 6) {
                Image(systemName: use10Bit ? "sparkles" : "bolt.fill")
                    .font(.caption)
                    .foregroundStyle(use10Bit ? (meta.isHDR ? .orange : .indigo) : .secondary)
                Text(
                    use10Bit
                        ? (meta.isHDR
                            ? "已啟用 10-bit HDR 管線（FP16 運算 + HEVC Main10，完整保留 \(meta.colorInfo.summaryLabel)）"
                            : "已啟用 10-bit FP16 管線（HEVC Main10 輸出，降低暗部色階斷層）")
                        : "目前使用 8-bit SDR 零拷貝管線處理"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(use10Bit ? .primary : .secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                use10Bit
                    ? (meta.isHDR ? Color.orange.opacity(0.12) : Color.indigo.opacity(0.10))
                    : Color(.tertiarySystemFill)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func formatMetricCell(
        icon: String,
        label: String,
        value: String,
        highlight: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(highlight ? Color.orange : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(.tertiarySystemFill).opacity(0.65))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func formatPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16))
            .foregroundStyle(tint)
            .clipShape(Capsule())
    }

    // MARK: - 2. 10-bit HDR Color Pipeline Selector

    private var colorPipelineSection: some View {
        let activeLabel = viewModel.options.activeColorPipelineLabel(for: viewModel.sourceMetadata)
        let is10BitActive = viewModel.options.shouldUse10BitPipeline(for: viewModel.sourceMetadata)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("10-bit HDR 色彩管線", systemImage: "sun.max.fill")
                    .font(.headline)
                Spacer()
                Text(is10BitActive ? "10-bit" : "8-bit")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(is10BitActive ? Color.orange.opacity(0.18) : Color(.tertiarySystemFill))
                    .foregroundStyle(is10BitActive ? .orange : .secondary)
                    .clipShape(Capsule())
            }

            HStack(spacing: 8) {
                ForEach(ColorPipelineMode.allCases) { mode in
                    let isSelected = viewModel.options.colorPipelineMode == mode
                    Button {
                        viewModel.options.colorPipelineMode = mode
                    } label: {
                        Text(mode.title)
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(isSelected ? Color.accentColor : Color(.tertiarySystemFill))
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isProcessing)
                }
            }

            Text(viewModel.options.colorPipelineMode.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            if viewModel.sourceMetadata != nil {
                Text("輸出色彩模式：\(activeLabel)")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(is10BitActive ? .orange : .secondary)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 3. Independent RIFE Frame Interpolation Card (Max 120 FPS)

    private var rifeControlSection: some View {
        let validMults = viewModel.availableRifeMultipliers
        let sourceExceedsCap = (viewModel.sourceMetadata != nil && validMults.isEmpty)

        return VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $viewModel.options.enableRife) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("RIFE AI 補幀", systemImage: "sparkles.tv")
                        .font(.headline)
                    Text("RIFE v4.7 光流模型（最高支援 120 FPS）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(viewModel.isProcessing || sourceExceedsCap)

            if sourceExceedsCap, let fps = viewModel.sourceMetadata?.nominalFPS {
                Text(String(format: "原影片已達 %.1f FPS，2x 補幀將超過 120 FPS 上限。", fps))
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if viewModel.options.enableRife {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("補幀倍率")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        if let meta = viewModel.sourceMetadata {
                            let targetFPS = viewModel.options.outputFPS(for: meta.nominalFPS)
                            Text(String(format: "輸出：%.0f FPS", targetFPS))
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.15))
                                .foregroundStyle(Color.accentColor)
                                .clipShape(Capsule())
                        }
                    }

                    HStack(spacing: 8) {
                        ForEach(validMults, id: \.self) { mult in
                            let isSelected = viewModel.options.effectiveRifeMultiplier(for: viewModel.sourceMetadata?.nominalFPS) == mult
                            Button {
                                viewModel.options.rifeMultiplier = mult
                            } label: {
                                VStack(spacing: 2) {
                                    Text("\(mult)x")
                                        .font(.subheadline.weight(.bold))
                                    if let meta = viewModel.sourceMetadata {
                                        let outFPS = min(120.0, meta.nominalFPS * Double(mult))
                                        Text(String(format: "%.0f FPS", outFPS))
                                            .font(.caption2)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(isSelected ? Color.accentColor : Color(.tertiarySystemFill))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                            .disabled(viewModel.isProcessing)
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 4. Independent Super-Resolution Card (Selectable AMD FSR 1.0 or Apple MetalFX)

    private var fsrControlSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $viewModel.options.enableFsr) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("空間超分放大", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.headline)
                    Text("可自選 AMD FSR 1.0 或 Apple 原生 MetalFX 演算法")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(viewModel.isProcessing)

            if viewModel.options.enableFsr {
                Divider()

                // Algorithm Selector: AMD FSR 1.0 vs Apple MetalFX
                VStack(alignment: .leading, spacing: 8) {
                    Text("超分演算法")
                        .font(.subheadline.weight(.medium))

                    HStack(spacing: 10) {
                        ForEach(UpscaleAlgorithm.allCases) { algo in
                            let isSelected = viewModel.options.upscaleAlgorithm == algo
                            let unsupported = (algo == .appleMetalFX && !viewModel.isMetalFXSupported)

                            Button {
                                viewModel.options.upscaleAlgorithm = algo
                            } label: {
                                VStack(spacing: 3) {
                                    Text(algo.title)
                                        .font(.subheadline.weight(.bold))
                                    Text(unsupported ? "此裝置不支援" : algo.subtitle)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .padding(.horizontal, 6)
                                .background(isSelected ? Color.accentColor : Color(.tertiarySystemFill))
                                .foregroundStyle(isSelected ? Color.white : (unsupported ? Color.secondary : Color.primary))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                            .disabled(viewModel.isProcessing || unsupported)
                        }
                    }
                }

                // Scale Multiplier Selector: 1.5x / 2.0x
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("超分倍率")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        if let meta = viewModel.sourceMetadata {
                            let outDisp = viewModel.options.outputDisplayDimensions(
                                displayWidth: meta.displayWidth,
                                displayHeight: meta.displayHeight
                            )
                            Text("輸出：\(outDisp.width) × \(outDisp.height)")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.green.opacity(0.16))
                                .foregroundStyle(.green)
                                .clipShape(Capsule())
                        }
                    }

                    HStack(spacing: 10) {
                        ForEach(FsrScaleOption.allCases) { scaleOpt in
                            let isSelected = viewModel.options.fsrScale == scaleOpt
                            Button {
                                viewModel.options.fsrScale = scaleOpt
                            } label: {
                                VStack(spacing: 2) {
                                    Text(scaleOpt.title)
                                        .font(.subheadline.weight(.bold))
                                    if let meta = viewModel.sourceMetadata {
                                        let w = max(2, Int((Double(meta.displayWidth) * scaleOpt.rawValue).rounded()) & ~1)
                                        let h = max(2, Int((Double(meta.displayHeight) * scaleOpt.rawValue).rounded()) & ~1)
                                        Text("\(w)×\(h)")
                                            .font(.caption2)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(isSelected ? Color.accentColor : Color(.tertiarySystemFill))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                            .disabled(viewModel.isProcessing)
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 5. Output Bitrate Control Card

    private var bitrateControlSection: some View {
        let currentTargetMbps = viewModel.options.targetBitrateMbps(for: viewModel.sourceMetadata)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("輸出碼率", systemImage: "slider.horizontal.3")
                    .font(.headline)
                Spacer()
                Text(EnhancementOptions.formatBitrateMbps(currentTargetMbps))
                    .font(.caption.monospacedDigit().weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.15))
                    .foregroundStyle(Color.accentColor)
                    .clipShape(Capsule())
            }

            HStack(spacing: 8) {
                ForEach(BitratePreset.allCases) { preset in
                    let isSelected = viewModel.options.bitratePreset == preset
                    let presetMbps = viewModel.options.recommendedBitrateMbps(
                        for: preset,
                        metadata: viewModel.sourceMetadata
                    )
                    Button {
                        if preset != .custom {
                            isBitrateFieldFocused = false
                        }
                        viewModel.selectBitratePreset(preset)
                    } label: {
                        VStack(spacing: 2) {
                            Text(preset.title)
                                .font(.subheadline.weight(.bold))
                            Text(EnhancementOptions.formatShortBitrateMbps(presetMbps))
                                .font(.caption2.monospacedDigit())
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(isSelected ? Color.accentColor : Color(.tertiarySystemFill))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isProcessing)
                }
            }

            if viewModel.options.bitratePreset == .custom {
                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自訂目標碼率")
                                .font(.subheadline.weight(.medium))
                            Text("範圍 1–300 Mbps")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        TextField("Mbps", text: $viewModel.customBitrateText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 82)
                            .focused($isBitrateFieldFocused)
                            .disabled(viewModel.isProcessing)
                            .onChange(of: viewModel.customBitrateText) { newText in
                                if isBitrateFieldFocused {
                                    viewModel.updateCustomBitrateFromTextTyping(newText)
                                }
                            }
                            .onChange(of: isBitrateFieldFocused) { focused in
                                if !focused {
                                    viewModel.commitCustomBitrateText()
                                }
                            }

                        Text("Mbps")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 4) {
                        Slider(
                            value: Binding(
                                get: { viewModel.options.customBitrateMbps },
                                set: { newValue in
                                    isBitrateFieldFocused = false
                                    viewModel.updateCustomBitrateFromSlider(newValue)
                                }
                            ),
                            in: EnhancementOptions.minCustomBitrateMbps...EnhancementOptions.maxCustomBitrateMbps,
                            step: 1.0
                        )
                        .disabled(viewModel.isProcessing)

                        HStack {
                            Text("1 Mbps")
                            Spacer()
                            Text("150 Mbps")
                            Spacer()
                            Text("300 Mbps")
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }

                    if viewModel.options.customBitrateMbps >= 150.0 {
                        Text("高碼率可保留極致細節，成品檔案體積會明顯增大")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(viewModel.options.bitratePreset.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let meta = viewModel.sourceMetadata,
                   let estMB = viewModel.options.estimatedOutputSizeMB(for: meta) {
                    Text("預估輸出大小：約 \(EnhancementOptions.formatEstimatedSizeMB(estMB))（原片 \(meta.formattedBitrate) · \(meta.formattedFileSize)）")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 6. Active Pipeline Summary Banner

    private var pipelineOverviewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: viewModel.options.isAnyEnabled ? "bolt.horizontal.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(viewModel.options.isAnyEnabled ? Color.accentColor : Color.orange)

                VStack(alignment: .leading, spacing: 3) {
                    Text("目前執行流程")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(viewModel.options.pipelineSummary(for: viewModel.sourceMetadata))
                        .font(.footnote.weight(.semibold))
                }
                Spacer()
            }

            if let meta = viewModel.sourceMetadata, viewModel.options.isAnyEnabled {
                let outDisp = viewModel.options.outputDisplayDimensions(
                    displayWidth: meta.displayWidth,
                    displayHeight: meta.displayHeight
                )
                let outFPS = viewModel.options.outputFPS(for: meta.nominalFPS)
                let is10Bit = viewModel.options.shouldUse10BitPipeline(for: meta)
                let targetMbps = viewModel.options.targetBitrateMbps(for: meta)

                Divider()
                HStack(spacing: 8) {
                    Text("預計輸出：\(outDisp.width)×\(outDisp.height) · \(String(format: "%.0f FPS", outFPS)) · \(is10Bit ? (meta.isHDR ? "10-bit HDR" : "10-bit") : "8-bit SDR") · \(EnhancementOptions.formatBitrateMbps(targetMbps))")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 6. Start / Cancel Button & Live Progress

    private var actionAndProgressSection: some View {
        VStack(spacing: 12) {
            if let err = viewModel.errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.footnote)
                        .foregroundStyle(.red)
                    Spacer()
                }
                .padding(12)
                .background(Color.red.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            if let banner = viewModel.statusBanner {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(banner)
                        .font(.footnote.weight(.medium))
                    Spacer()
                }
                .padding(12)
                .background(Color.green.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            if viewModel.isProcessing, let prog = viewModel.progress {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("處理進度")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(String(format: "%.1f%%", prog.fractionCompleted * 100.0))
                            .font(.subheadline.monospacedDigit().weight(.bold))
                    }

                    ProgressView(value: prog.fractionCompleted)
                        .tint(.accentColor)

                    HStack {
                        Text("已輸出 \(prog.processedOutputFrames) / 約 \(prog.estimatedTotalOutputFrames) 幀")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if prog.currentProcessingFPS > 0 {
                            Text(String(format: "%.1f FPS", prog.currentProcessingFPS))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text("請保持 App 於畫面前景以維持 Metal GPU 加速")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Button(role: .destructive) {
                        viewModel.cancelEnhancement()
                    } label: {
                        Label("取消處理", systemImage: "stop.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            } else {
                Button {
                    viewModel.startEnhancement()
                } label: {
                    HStack {
                        Image(systemName: "wand.and.stars")
                        Text("開始處理影片")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(viewModel.canStartProcessing ? Color.accentColor : Color.gray.opacity(0.35))
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .disabled(!viewModel.canStartProcessing)
            }
        }
    }

    // MARK: - 7. Output Preview & Export Card

    private func resultSection(_ res: EnhancementResult) -> some View {
        let sizeMB = Double(res.fileSizeBytes) / (1024.0 * 1024.0)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("輸出成果預覽", systemImage: "checkmark.seal.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                Spacer()
                formatPill(
                    res.outputBitDepth >= 10 ? "\(res.outputBitDepth)-bit" : "8-bit",
                    tint: res.outputBitDepth >= 10 ? .orange : .secondary
                )
                Text(String(format: "%.1f MB", sizeMB))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            if let player = viewModel.previewPlayer {
                VideoPlayer(player: player)
                    .frame(height: 230)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            HStack {
                Text("解析度：\(res.outputDisplayWidth) × \(res.outputDisplayHeight)")
                Spacer()
                Text(String(format: "幀率：%.0f FPS（共 %d 幀）", res.outputFPS, res.totalFramesWritten))
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Text("色彩管線：\(res.outputColorLabel)")
                Spacer()
                Text("平均碼率：\(EnhancementOptions.formatBitrateMbps(res.outputBitrateMbps))")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)

            Text(String(format: "總耗時：%.1f 秒", res.elapsedSeconds))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    Task { await viewModel.saveResultToPhotoLibrary() }
                } label: {
                    Label("儲存至相簿", systemImage: "square.and.arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.accentColor)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                ShareLink(item: res.outputURL) {
                    Label("分享 / 存檔", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color(.tertiarySystemFill))
                        .foregroundStyle(.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}
