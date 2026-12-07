import AVFoundation
import CoreGraphics
import Foundation
import UIKit

enum UpscaleAlgorithm: String, CaseIterable, Identifiable {
    case amdFsr1 = "amd_fsr1"
    case appleMetalFX = "apple_metalfx"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .amdFsr1: return "AMD FSR 1.0"
        case .appleMetalFX: return "Apple MetalFX"
        }
    }

    var subtitle: String {
        switch self {
        case .amdFsr1: return "EASU 邊緣放大 + RCAS 去噪銳化"
        case .appleMetalFX: return "iOS 原生硬體空間超分"
        }
    }
}

enum FsrScaleOption: Double, CaseIterable, Identifiable {
    case x1_5 = 1.5
    case x2_0 = 2.0

    var id: Double { rawValue }

    var title: String {
        switch self {
        case .x1_5: return "1.5x"
        case .x2_0: return "2.0x"
        }
    }
}

struct VideoMetadata {
    let url: URL
    let rawWidth: Int
    let rawHeight: Int
    let displayWidth: Int
    let displayHeight: Int
    let nominalFPS: Double
    let durationSeconds: Double
    let estimatedFrameCount: Int
    let preferredTransform: CGAffineTransform
    let hasAudio: Bool
    let thumbnail: UIImage?

    static func load(from url: URL) async throws -> VideoMetadata {
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw EnhancementError.noVideoTrack
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalRate = try await videoTrack.load(.nominalFrameRate)
        let durationTime = try await asset.load(.duration)
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []

        let rawW = max(2, Int(abs(naturalSize.width).rounded()))
        let rawH = max(2, Int(abs(naturalSize.height).rounded()))

        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let dispW = max(2, Int(abs(transformedRect.width).rounded()))
        let dispH = max(2, Int(abs(transformedRect.height).rounded()))

        let fps = nominalRate > 0 ? Double(nominalRate) : 30.0
        let durationSec = max(0.01, CMTimeGetSeconds(durationTime))
        let estFrames = max(1, Int((durationSec * fps).rounded()))

        let thumbnail = Self.generateThumbnail(for: asset)

        return VideoMetadata(
            url: url,
            rawWidth: rawW,
            rawHeight: rawH,
            displayWidth: dispW,
            displayHeight: dispH,
            nominalFPS: fps,
            durationSeconds: durationSec,
            estimatedFrameCount: estFrames,
            preferredTransform: preferredTransform,
            hasAudio: !audioTracks.isEmpty,
            thumbnail: thumbnail
        )
    }

    private static func generateThumbnail(for asset: AVAsset) -> UIImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let sampleTime = CMTime(seconds: 0.1, preferredTimescale: 600)
        if let cgImage = try? generator.copyCGImage(at: sampleTime, actualTime: nil) {
            return UIImage(cgImage: cgImage)
        }
        if let cgImage = try? generator.copyCGImage(at: .zero, actualTime: nil) {
            return UIImage(cgImage: cgImage)
        }
        return nil
    }
}

struct EnhancementOptions {
    static let maxSupportedFPS: Double = 120.0
    static let candidateMultipliers: [Int] = [2, 3, 4, 5, 6, 8]

    var enableRife: Bool = true
    var rifeMultiplier: Int = 2
    var enableFsr: Bool = true
    var upscaleAlgorithm: UpscaleAlgorithm = .amdFsr1
    var fsrScale: FsrScaleOption = .x2_0

    var isAnyEnabled: Bool {
        enableRife || enableFsr
    }

    /// Returns integer interpolation multipliers that keep output FPS <= 120 FPS (with +0.5 tolerance for 29.97/59.94).
    static func validMultipliers(for sourceFPS: Double?) -> [Int] {
        guard let fps = sourceFPS, fps > 0 else {
            return [2, 3, 4]
        }
        return candidateMultipliers.filter { mult in
            fps * Double(mult) <= (maxSupportedFPS + 0.5)
        }
    }

    func effectiveRifeMultiplier(for sourceFPS: Double?) -> Int {
        guard enableRife else { return 1 }
        let valid = Self.validMultipliers(for: sourceFPS)
        if valid.contains(rifeMultiplier) {
            return rifeMultiplier
        }
        return valid.last ?? 1
    }

    func outputFPS(for sourceFPS: Double) -> Double {
        let mult = effectiveRifeMultiplier(for: sourceFPS)
        return min(Self.maxSupportedFPS, sourceFPS * Double(mult))
    }

    func outputDimensions(rawWidth: Int, rawHeight: Int) -> (width: Int, height: Int) {
        guard enableFsr else {
            return (max(2, rawWidth & ~1), max(2, rawHeight & ~1))
        }
        let scale = fsrScale.rawValue
        let outW = max(2, Int((Double(rawWidth) * scale).rounded()) & ~1)
        let outH = max(2, Int((Double(rawHeight) * scale).rounded()) & ~1)
        return (outW, outH)
    }

    func outputDisplayDimensions(displayWidth: Int, displayHeight: Int) -> (width: Int, height: Int) {
        guard enableFsr else {
            return (max(2, displayWidth & ~1), max(2, displayHeight & ~1))
        }
        let scale = fsrScale.rawValue
        let outW = max(2, Int((Double(displayWidth) * scale).rounded()) & ~1)
        let outH = max(2, Int((Double(displayHeight) * scale).rounded()) & ~1)
        return (outW, outH)
    }

    func pipelineSummary(for metadata: VideoMetadata?) -> String {
        switch (enableRife, enableFsr) {
        case (true, true):
            let mult = effectiveRifeMultiplier(for: metadata?.nominalFPS)
            return "先 RIFE \(mult)x 補幀（原解析度） → 後 \(upscaleAlgorithm.title) \(fsrScale.title) 超分"
        case (true, false):
            let mult = effectiveRifeMultiplier(for: metadata?.nominalFPS)
            return "僅執行 RIFE \(mult)x AI 補幀"
        case (false, true):
            return "僅執行 \(upscaleAlgorithm.title) \(fsrScale.title) 超分"
        case (false, false):
            return "請至少開啟「補幀」或「超分」其中一項"
        }
    }

    /// Recomputes preferredTransform translation (tx, ty) for scaled raw buffer dimensions so portrait/rotated videos stay centered.
    static func scaledTransform(
        original: CGAffineTransform,
        outputRawWidth: Int,
        outputRawHeight: Int
    ) -> CGAffineTransform {
        let w = CGFloat(outputRawWidth)
        let h = CGFloat(outputRawHeight)
        let linear = CGAffineTransform(a: original.a, b: original.b, c: original.c, d: original.d, tx: 0, ty: 0)
        let corners = [
            CGPoint(x: 0, y: 0).applying(linear),
            CGPoint(x: w, y: 0).applying(linear),
            CGPoint(x: 0, y: h).applying(linear),
            CGPoint(x: w, y: h).applying(linear)
        ]
        let minX = corners.map(\.x).min() ?? 0
        let minY = corners.map(\.y).min() ?? 0
        return CGAffineTransform(
            a: original.a,
            b: original.b,
            c: original.c,
            d: original.d,
            tx: -minX,
            ty: -minY
        )
    }
}

struct ProcessingProgress {
    let fractionCompleted: Double
    let processedOutputFrames: Int
    let estimatedTotalOutputFrames: Int
    let currentProcessingFPS: Double
    let stageDescription: String
}

struct EnhancementResult {
    let outputURL: URL
    let outputDisplayWidth: Int
    let outputDisplayHeight: Int
    let outputFPS: Double
    let totalFramesWritten: Int
    let elapsedSeconds: Double
    let fileSizeBytes: Int64
}

enum EnhancementError: LocalizedError {
    case noVideoTrack
    case noEnhancementSelected
    case sourceAlreadyAtMaxFPS(Double)
    case metalUnavailable
    case metalFXUnsupported
    case metalShaderMissing(String)
    case coreMLModelMissing
    case readerSetupFailed(String)
    case writerSetupFailed(String)
    case outputResolutionUnsupported(Int, Int)
    case pixelBufferAllocationFailed
    case cancelled
    case encodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack:
            return "找不到影片視訊軌道，請選擇有效的影片檔。"
        case .noEnhancementSelected:
            return "請至少開啟「RIFE 補幀」或「超分放大」。"
        case .sourceAlreadyAtMaxFPS(let fps):
            return String(format: "原影片幀率已達 %.1f FPS，2x 補幀將超過 120 FPS 上限。可單獨開啟超分處理。", fps)
        case .metalUnavailable:
            return "此裝置無法初始化 Metal GPU 加速器。"
        case .metalFXUnsupported:
            return "此裝置的 GPU 不支援 Apple MetalFX 原生超分，請切換為 AMD FSR 1.0。"
        case .metalShaderMissing(let name):
            return "找不到 Metal Compute Shader：\(name)"
        case .coreMLModelMissing:
            return "找不到內建 RIFE Core ML 模型 (RifeFlowNet)。"
        case .readerSetupFailed(let msg):
            return "影片解碼器初始化失敗：\(msg)"
        case .writerSetupFailed(let msg):
            return "影片編碼器初始化失敗：\(msg)"
        case .outputResolutionUnsupported(let w, let h):
            return "目標輸出解析度 (\(w)×\(h)) 超出此裝置硬體編碼器上限，請改選 1.5x 或關閉超分。"
        case .pixelBufferAllocationFailed:
            return "影像緩衝區 (CVPixelBuffer) 配置失敗。"
        case .cancelled:
            return "已取消影片處理。"
        case .encodingFailed(let msg):
            return "影片處理失敗：\(msg)"
        }
    }
}
