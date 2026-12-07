import AVKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var viewModel = EnhancerViewModel()
    @State private var showFileImporter = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    sourceSelectionSection
                    rifeControlSection
                    fsrControlSection
                    pipelineOverviewCard
                    actionAndProgressSection

                    if let res = viewModel.result {
                        resultSection(res)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("RIFE + FSR / MetalFX 增強")
            .navigationBarTitleDisplayMode(.inline)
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

    // MARK: - 1. Source Video Picker & Metadata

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
                            .frame(width: 84, height: 84)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    } else {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.secondary.opacity(0.2))
                            .frame(width: 84, height: 84)
                            .overlay(Image(systemName: "video.fill").foregroundStyle(.secondary))
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text("\(meta.displayWidth) × \(meta.displayHeight)")
                            .font(.subheadline.weight(.semibold))
                        Text(String(format: "原始幀率：%.2f FPS", meta.nominalFPS))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(String(format: "影片長度：%.1f 秒（約 %d 幀）", meta.durationSeconds, meta.estimatedFrameCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(meta.hasAudio ? "音訊軌道：保留原音軌" : "音訊軌道：無音軌")
                            .font(.caption2)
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

    // MARK: - 2. Independent RIFE Frame Interpolation Card (Max 120 FPS)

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

    // MARK: - 3. Independent Super-Resolution Card (Selectable AMD FSR 1.0 or Apple MetalFX)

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

    // MARK: - 4. Active Pipeline Summary Banner

    private var pipelineOverviewCard: some View {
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
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 5. Start / Cancel Button & Live Progress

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

    // MARK: - 6. Output Preview & Export Card

    private func resultSection(_ res: EnhancementResult) -> some View {
        let sizeMB = Double(res.fileSizeBytes) / (1024.0 * 1024.0)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("輸出成果預覽", systemImage: "checkmark.seal.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                Spacer()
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

            Text(String(format: "總耗時：%.1f 秒", res.elapsedSeconds))
                .font(.caption2)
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
