import AVFoundation
import Foundation
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Disk-backed `Transferable` movie wrapper so `PhotosPicker` streams large videos to disk instead of loading into RAM.
struct PickedVideoFile: Transferable {
    let url: URL
    let originalName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let destURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("Picked_\(UUID().uuidString).\(ext)")
            try? FileManager.default.removeItem(at: destURL)
            try FileManager.default.copyItem(at: received.file, to: destURL)
            return Self(url: destURL, originalName: received.file.lastPathComponent)
        }
    }
}

@MainActor
final class EnhancerViewModel: ObservableObject {
    @Published var selectedPhotoItem: PhotosPickerItem? {
        didSet {
            if let item = selectedPhotoItem {
                Task { await loadFromPhotosPicker(item) }
            }
        }
    }

    @Published var sourceMetadata: VideoMetadata?
    @Published var options = EnhancementOptions()
    @Published var customBitrateText: String = "35"

    @Published var isLoadingSource: Bool = false
    @Published var isProcessing: Bool = false
    @Published var progress: ProcessingProgress?
    @Published var result: EnhancementResult?
    @Published var previewPlayer: AVPlayer?

    @Published var errorMessage: String?
    @Published var statusBanner: String?

    private var cancelToken: PipelineCancelToken?
    private var importedTempURL: URL?
    private var hasUserEditedCustomBitrate: Bool = false

    let isMetalFXSupported: Bool = MetalEnhancerContext.isMetalFXSupportedOnDevice

    var availableRifeMultipliers: [Int] {
        EnhancementOptions.validMultipliers(for: sourceMetadata?.nominalFPS)
    }

    var canStartProcessing: Bool {
        guard let meta = sourceMetadata, !isProcessing, !isLoadingSource else {
            return false
        }
        guard options.isAnyEnabled else {
            return false
        }
        if options.enableRife && EnhancementOptions.validMultipliers(for: meta.nominalFPS).isEmpty {
            return false
        }
        if options.enableFsr && options.upscaleAlgorithm == .appleMetalFX && !isMetalFXSupported {
            return false
        }
        return true
    }

    func selectBitratePreset(_ preset: BitratePreset) {
        if preset == .custom && !hasUserEditedCustomBitrate {
            let basePreset: BitratePreset = (options.bitratePreset == .custom) ? .medium : options.bitratePreset
            let seeded = options.recommendedBitrateMbps(for: basePreset, metadata: sourceMetadata)
            options.customBitrateMbps = seeded
            customBitrateText = EnhancementOptions.formatEditableBitrateMbps(seeded)
        }
        options.bitratePreset = preset
    }

    func updateCustomBitrateFromSlider(_ newValue: Double) {
        hasUserEditedCustomBitrate = true
        let clamped = EnhancementOptions.clampBitrateMbps(newValue)
        options.customBitrateMbps = clamped
        customBitrateText = EnhancementOptions.formatEditableBitrateMbps(clamped)
    }

    func updateCustomBitrateFromTextTyping(_ text: String) {
        let normalized = text
            .replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Double(normalized), parsed.isFinite, parsed > 0 {
            hasUserEditedCustomBitrate = true
            options.customBitrateMbps = EnhancementOptions.clampBitrateMbps(parsed)
        }
    }

    func commitCustomBitrateText() {
        let normalized = customBitrateText
            .replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Double(normalized), parsed.isFinite, parsed > 0 {
            hasUserEditedCustomBitrate = true
            options.customBitrateMbps = EnhancementOptions.clampBitrateMbps(parsed)
        }
        customBitrateText = EnhancementOptions.formatEditableBitrateMbps(options.customBitrateMbps)
    }

    func loadFromPhotosPicker(_ item: PhotosPickerItem) async {
        isLoadingSource = true
        errorMessage = nil
        statusBanner = nil

        do {
            guard let picked = try await item.loadTransferable(type: PickedVideoFile.self) else {
                throw EnhancementError.noVideoTrack
            }
            await applyImportedVideo(url: picked.url, displayName: picked.originalName, isTemporaryCopy: true)
        } catch {
            errorMessage = "載入相簿影片失敗：\(error.localizedDescription)"
        }

        isLoadingSource = false
    }

    func handleFileImport(_ result: Result<[URL], Error>) async {
        isLoadingSource = true
        errorMessage = nil
        statusBanner = nil

        do {
            let urls = try result.get()
            guard let pickedURL = urls.first else {
                isLoadingSource = false
                return
            }
            let accessed = pickedURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { pickedURL.stopAccessingSecurityScopedResource() }
            }

            let ext = pickedURL.pathExtension.isEmpty ? "mp4" : pickedURL.pathExtension
            let localCopy = FileManager.default.temporaryDirectory
                .appendingPathComponent("FileImport_\(UUID().uuidString).\(ext)")
            try? FileManager.default.removeItem(at: localCopy)
            try FileManager.default.copyItem(at: pickedURL, to: localCopy)

            await applyImportedVideo(url: localCopy, displayName: pickedURL.lastPathComponent, isTemporaryCopy: true)
        } catch {
            errorMessage = "匯入檔案失敗：\(error.localizedDescription)"
        }

        isLoadingSource = false
    }

    private func applyImportedVideo(url: URL, displayName: String, isTemporaryCopy: Bool) async {
        do {
            let meta = try await VideoMetadata.load(from: url, displayName: displayName)

            // Clean up previous temporary source & result files
            if let oldSource = importedTempURL, oldSource != url {
                try? FileManager.default.removeItem(at: oldSource)
            }
            if let oldResult = result?.outputURL {
                try? FileManager.default.removeItem(at: oldResult)
            }

            if isTemporaryCopy {
                importedTempURL = url
            }
            sourceMetadata = meta
            previewPlayer?.pause()
            previewPlayer = nil
            result = nil
            progress = nil
            hasUserEditedCustomBitrate = false

            // Adjust RIFE multiplier so output stays within 120 FPS limit
            let validMults = EnhancementOptions.validMultipliers(for: meta.nominalFPS)
            if validMults.isEmpty {
                options.enableRife = false
            } else if !validMults.contains(options.rifeMultiplier) {
                options.rifeMultiplier = validMults.last ?? 2
            }

            let seededBitrate = options.recommendedBitrateMbps(for: .medium, metadata: meta)
            options.customBitrateMbps = seededBitrate
            customBitrateText = EnhancementOptions.formatEditableBitrateMbps(seededBitrate)
        } catch {
            if isTemporaryCopy {
                try? FileManager.default.removeItem(at: url)
            }
            errorMessage = error.localizedDescription
        }
    }

    func startEnhancement() {
        guard let meta = sourceMetadata, !isProcessing else { return }

        commitCustomBitrateText()

        errorMessage = nil
        statusBanner = nil
        previewPlayer?.pause()
        previewPlayer = nil
        if let oldResult = result?.outputURL {
            try? FileManager.default.removeItem(at: oldResult)
        }
        result = nil

        let token = PipelineCancelToken()
        self.cancelToken = token
        self.isProcessing = true
        self.progress = ProcessingProgress(
            fractionCompleted: 0.0,
            processedOutputFrames: 0,
            estimatedTotalOutputFrames: meta.estimatedFrameCount,
            currentProcessingFPS: 0.0,
            stageDescription: "正在初始化 Metal 與 RIFE Core ML 引擎..."
        )

        UIApplication.shared.isIdleTimerDisabled = true
        let currentOptions = self.options

        Task {
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                self.isProcessing = false
                self.cancelToken = nil
            }

            do {
                let enhanced = try await VideoEnhancementPipeline.processVideo(
                    metadata: meta,
                    options: currentOptions,
                    cancelToken: token
                ) { prog in
                    Task { @MainActor [weak self] in
                        guard let self = self, self.isProcessing else { return }
                        self.progress = prog
                    }
                }
                self.result = enhanced
                self.previewPlayer = AVPlayer(url: enhanced.outputURL)
                self.statusBanner = "影片處理完成！"
            } catch EnhancementError.cancelled {
                self.progress = nil
                self.statusBanner = "已取消處理。"
            } catch {
                self.progress = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelEnhancement() {
        cancelToken?.cancel()
    }

    func saveResultToPhotoLibrary() async {
        guard let outputURL = result?.outputURL else { return }
        errorMessage = nil
        statusBanner = nil

        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            errorMessage = "無相簿寫入權限，請至「設定」允許存取相簿，或使用右側「分享/存檔」按鈕。"
            return
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: outputURL)
            }
            statusBanner = "已成功儲存至 iPhone 相簿！"
        } catch {
            errorMessage = "儲存至相簿失敗：\(error.localizedDescription)"
        }
    }
}
