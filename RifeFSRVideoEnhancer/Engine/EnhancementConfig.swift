import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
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

enum ColorPipelineMode: String, CaseIterable, Identifiable {
    case auto = "auto"
    case force10Bit = "force_10bit"
    case force8Bit = "force_8bit"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自動偵測"
        case .force10Bit: return "強制 10-bit"
        case .force8Bit: return "8-bit SDR"
        }
    }

    var subtitle: String {
        switch self {
        case .auto: return "HDR / 10-bit 來源自動啟用 10-bit HDR 管線"
        case .force10Bit: return "全程 FP16 運算並輸出 10-bit HEVC Main10"
        case .force8Bit: return "標準 8-bit SDR 輸出，相容性最高"
        }
    }
}

enum BitratePreset: String, CaseIterable, Identifiable {
    case low = "low"
    case medium = "medium"
    case high = "high"
    case custom = "custom"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        case .custom: return "自訂"
        }
    }

    var subtitle: String {
        switch self {
        case .low: return "推薦低碼率：節省空間、適合社群分享"
        case .medium: return "推薦中碼率：畫質與檔案大小均衡（預設）"
        case .high: return "推薦高碼率：高細節保留、接近母帶畫質"
        case .custom: return "自由拉動拉桿或鍵盤輸入精確目標碼率（1–300 Mbps）"
        }
    }
}

enum VideoDynamicRange: String {
    case dolbyVision = "Dolby Vision"
    case hdr10PQ = "HDR10 (PQ)"
    case hlg = "HDR (HLG)"
    case sdr10Bit = "10-bit SDR"
    case sdr8Bit = "8-bit SDR"

    var isHDR: Bool {
        switch self {
        case .dolbyVision, .hdr10PQ, .hlg: return true
        case .sdr10Bit, .sdr8Bit: return false
        }
    }

    var is10BitOrHigher: Bool {
        switch self {
        case .dolbyVision, .hdr10PQ, .hlg, .sdr10Bit: return true
        case .sdr8Bit: return false
        }
    }

    var badgeText: String {
        switch self {
        case .dolbyVision: return "Dolby Vision HDR"
        case .hdr10PQ: return "HDR10 · PQ"
        case .hlg: return "HDR · HLG"
        case .sdr10Bit: return "10-bit SDR"
        case .sdr8Bit: return "8-bit SDR"
        }
    }
}

struct VideoColorInfo {
    let primariesLabel: String
    let transferLabel: String
    let matrixLabel: String
    let avPrimaries: String
    let avTransferFunction: String
    let avYCbCrMatrix: String
    let cvPrimaries: CFString
    let cvTransferFunction: CFString
    let cvYCbCrMatrix: CFString
    let isBT2020: Bool
    let isFullRange: Bool

    var summaryLabel: String {
        if primariesLabel == transferLabel {
            return primariesLabel
        }
        return "\(primariesLabel) / \(transferLabel)"
    }

    var avVideoColorProperties: [String: Any] {
        [
            AVVideoColorPrimariesKey: avPrimaries,
            AVVideoTransferFunctionKey: avTransferFunction,
            AVVideoYCbCrMatrixKey: avYCbCrMatrix
        ]
    }

    static let sdrBT709 = VideoColorInfo(
        primariesLabel: "BT.709",
        transferLabel: "BT.709",
        matrixLabel: "BT.709",
        avPrimaries: AVVideoColorPrimaries_ITU_R_709_2,
        avTransferFunction: AVVideoTransferFunction_ITU_R_709_2,
        avYCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_709_2,
        cvPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
        cvTransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
        cvYCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        isBT2020: false,
        isFullRange: false
    )

    static let hdrHLGBT2020 = VideoColorInfo(
        primariesLabel: "BT.2020",
        transferLabel: "HLG",
        matrixLabel: "BT.2020",
        avPrimaries: AVVideoColorPrimaries_ITU_R_2020,
        avTransferFunction: AVVideoTransferFunction_ITU_R_2100_HLG,
        avYCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_2020,
        cvPrimaries: kCVImageBufferColorPrimaries_ITU_R_2020,
        cvTransferFunction: kCVImageBufferTransferFunction_ITU_R_2100_HLG,
        cvYCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020,
        isBT2020: true,
        isFullRange: false
    )
}

struct VideoMetadata {
    let url: URL
    let fileName: String
    let containerFormat: String
    let codecName: String
    let codecShortName: String
    let bitDepth: Int
    let dynamicRange: VideoDynamicRange
    let colorInfo: VideoColorInfo
    let videoBitrateMbps: Double
    let fileSizeBytes: Int64
    let rawWidth: Int
    let rawHeight: Int
    let displayWidth: Int
    let displayHeight: Int
    let nominalFPS: Double
    let durationSeconds: Double
    let estimatedFrameCount: Int
    let preferredTransform: CGAffineTransform
    let hasAudio: Bool
    let audioSummary: String
    let thumbnail: UIImage?

    var isHDR: Bool {
        dynamicRange.isHDR
    }

    var resolutionTierTag: String? {
        let longEdge = max(displayWidth, displayHeight)
        let shortEdge = min(displayWidth, displayHeight)
        if longEdge >= 7680 || shortEdge >= 4320 { return "8K" }
        if longEdge >= 3840 || shortEdge >= 2160 { return "4K" }
        if longEdge >= 2560 || shortEdge >= 1440 { return "2K" }
        if longEdge >= 1920 || shortEdge >= 1080 { return "1080p" }
        if longEdge >= 1280 || shortEdge >= 720 { return "720p" }
        return nil
    }

    var formattedFileSize: String {
        let mb = Double(fileSizeBytes) / (1024.0 * 1024.0)
        if mb >= 1024.0 {
            return String(format: "%.2f GB", mb / 1024.0)
        }
        return String(format: "%.1f MB", mb)
    }

    var formattedBitrate: String {
        if videoBitrateMbps >= 100.0 {
            return String(format: "%.0f Mbps", videoBitrateMbps)
        } else if videoBitrateMbps >= 1.0 {
            return String(format: "%.1f Mbps", videoBitrateMbps)
        } else if videoBitrateMbps > 0.0 {
            return String(format: "%.0f kbps", videoBitrateMbps * 1000.0)
        }
        return "未知"
    }

    var formattedDuration: String {
        let total = Int(durationSeconds.rounded())
        let mins = total / 60
        let secs = total % 60
        if mins > 0 {
            return String(format: "%d:%02d", mins, secs)
        }
        return String(format: "%.1f 秒", durationSeconds)
    }

    static func load(from url: URL, displayName: String? = nil) async throws -> VideoMetadata {
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw EnhancementError.noVideoTrack
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalRate = try await videoTrack.load(.nominalFrameRate)
        let estimatedDataRate = (try? await videoTrack.load(.estimatedDataRate)) ?? 0
        let formatDescriptions = (try? await videoTrack.load(.formatDescriptions)) ?? []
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

        let fileSizeBytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let bitrateMbps: Double
        if estimatedDataRate > 0 {
            bitrateMbps = Double(estimatedDataRate) / 1_000_000.0
        } else if fileSizeBytes > 0 {
            bitrateMbps = (Double(fileSizeBytes) * 8.0 / durationSec) / 1_000_000.0
        } else {
            bitrateMbps = 0
        }

        let trackHasHDR = videoTrack.hasMediaCharacteristic(.containsHDRVideo)
        let videoFormatInfo = Self.parseVideoFormatInfo(
            formatDescription: formatDescriptions.first,
            trackHasHDR: trackHasHDR
        )

        let audioSummary: String
        if let firstAudio = audioTracks.first {
            let audioDescs = (try? await firstAudio.load(.formatDescriptions)) ?? []
            audioSummary = Self.parseAudioSummary(formatDescription: audioDescs.first)
        } else {
            audioSummary = "無音軌"
        }

        let containerExt = url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        let containerFormat = containerExt.isEmpty ? "MP4" : containerExt.uppercased()
        let resolvedName = displayName ?? url.lastPathComponent
        let thumbnail = Self.generateThumbnail(for: asset)

        return VideoMetadata(
            url: url,
            fileName: resolvedName,
            containerFormat: containerFormat,
            codecName: videoFormatInfo.codecName,
            codecShortName: videoFormatInfo.codecShortName,
            bitDepth: videoFormatInfo.bitDepth,
            dynamicRange: videoFormatInfo.dynamicRange,
            colorInfo: videoFormatInfo.colorInfo,
            videoBitrateMbps: bitrateMbps,
            fileSizeBytes: fileSizeBytes,
            rawWidth: rawW,
            rawHeight: rawH,
            displayWidth: dispW,
            displayHeight: dispH,
            nominalFPS: fps,
            durationSeconds: durationSec,
            estimatedFrameCount: estFrames,
            preferredTransform: preferredTransform,
            hasAudio: !audioTracks.isEmpty,
            audioSummary: audioSummary,
            thumbnail: thumbnail
        )
    }

    private struct ParsedVideoFormat {
        let codecName: String
        let codecShortName: String
        let bitDepth: Int
        let dynamicRange: VideoDynamicRange
        let colorInfo: VideoColorInfo
    }

    private static func parseVideoFormatInfo(
        formatDescription: CMFormatDescription?,
        trackHasHDR: Bool
    ) -> ParsedVideoFormat {
        guard let desc = formatDescription else {
            let dr: VideoDynamicRange = trackHasHDR ? .hlg : .sdr8Bit
            return ParsedVideoFormat(
                codecName: "未知編碼",
                codecShortName: "VIDEO",
                bitDepth: trackHasHDR ? 10 : 8,
                dynamicRange: dr,
                colorInfo: trackHasHDR ? .hdrHLGBT2020 : .sdrBT709
            )
        }

        let subType = CMFormatDescriptionGetMediaSubType(desc)
        let fourCC = Self.fourCharCodeString(subType)
        let extensions = (CMFormatDescriptionGetExtensions(desc) as? [String: Any]) ?? [:]
        let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any]

        // 1. Codec Identification
        let isDolbyVisionSubType = (fourCC == "dvh1" || fourCC == "dvhe" || fourCC == "dvav" || fourCC == "dva1")
        let hasDolbyVisionAtom = (atoms?["dvcC"] != nil || atoms?["dvvC"] != nil || atoms?["dvwC"] != nil)
        let isDolbyVision = isDolbyVisionSubType || hasDolbyVisionAtom

        let codecName: String
        let codecShortName: String
        switch fourCC {
        case "hvc1", "hev1":
            codecName = isDolbyVision ? "HEVC (Dolby Vision)" : "HEVC (H.265)"
            codecShortName = "HEVC"
        case "dvh1", "dvhe":
            codecName = "HEVC (Dolby Vision)"
            codecShortName = "DV HEVC"
        case "avc1", "avc3":
            codecName = "H.264 (AVC)"
            codecShortName = "H.264"
        case "apch", "apcn", "apcs", "apco":
            codecName = "Apple ProRes 422"
            codecShortName = "ProRes"
        case "ap4h", "ap4x":
            codecName = "Apple ProRes 4444"
            codecShortName = "ProRes 4444"
        case "av01":
            codecName = "AV1"
            codecShortName = "AV1"
        case "vp09":
            codecName = "VP9"
            codecShortName = "VP9"
        default:
            codecName = fourCC.isEmpty ? "未知編碼" : fourCC.uppercased()
            codecShortName = fourCC.isEmpty ? "VIDEO" : fourCC.uppercased()
        }

        // 2. Color Primaries, Transfer Function & YCbCr Matrix
        let primariesExt = extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let transferExt = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let matrixExt = extensions[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
        let fullRangeExt = (extensions[kCMFormatDescriptionExtension_FullRangeVideo as String] as? Bool)
            ?? ((extensions[kCMFormatDescriptionExtension_FullRangeVideo as String] as? NSNumber)?.boolValue ?? false)

        let isHLG = (transferExt == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String))
        let isPQ = (transferExt == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String))
        let isBT2020Primaries = (primariesExt == (kCVImageBufferColorPrimaries_ITU_R_2020 as String))
        let isP3Primaries = (primariesExt == (kCVImageBufferColorPrimaries_P3_D65 as String))
        let isBT2020Matrix = (matrixExt == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String))

        let inferredHDR = trackHasHDR || isHLG || isPQ || isDolbyVision

        let primariesLabel: String
        let avPrimaries: String
        let cvPrimaries: CFString
        if isBT2020Primaries || (inferredHDR && primariesExt == nil) {
            primariesLabel = "BT.2020"
            avPrimaries = AVVideoColorPrimaries_ITU_R_2020
            cvPrimaries = kCVImageBufferColorPrimaries_ITU_R_2020
        } else if isP3Primaries {
            primariesLabel = "Display P3"
            avPrimaries = AVVideoColorPrimaries_P3_D65
            cvPrimaries = kCVImageBufferColorPrimaries_P3_D65
        } else {
            primariesLabel = "BT.709"
            avPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            cvPrimaries = kCVImageBufferColorPrimaries_ITU_R_709_2
        }

        let transferLabel: String
        let avTransfer: String
        let cvTransfer: CFString
        if isPQ {
            transferLabel = "PQ"
            avTransfer = AVVideoTransferFunction_SMPTE_ST_2084_PQ
            cvTransfer = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        } else if isHLG || (inferredHDR && transferExt == nil) {
            transferLabel = "HLG"
            avTransfer = AVVideoTransferFunction_ITU_R_2100_HLG
            cvTransfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        } else {
            transferLabel = "BT.709"
            avTransfer = AVVideoTransferFunction_ITU_R_709_2
            cvTransfer = kCVImageBufferTransferFunction_ITU_R_709_2
        }

        let useBT2020Matrix = isBT2020Matrix || isBT2020Primaries || inferredHDR
        let matrixLabel = useBT2020Matrix ? "BT.2020" : "BT.709"
        let avMatrix = useBT2020Matrix ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2
        let cvMatrix = useBT2020Matrix ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2

        let colorInfo = VideoColorInfo(
            primariesLabel: primariesLabel,
            transferLabel: transferLabel,
            matrixLabel: matrixLabel,
            avPrimaries: avPrimaries,
            avTransferFunction: avTransfer,
            avYCbCrMatrix: avMatrix,
            cvPrimaries: cvPrimaries,
            cvTransferFunction: cvTransfer,
            cvYCbCrMatrix: cvMatrix,
            isBT2020: useBT2020Matrix,
            isFullRange: fullRangeExt
        )

        // 3. Bit Depth Detection (BitsPerComponent extension, HEVC hvcC box, ProRes FourCC, HDR characteristics)
        var detectedBitDepth = 8
        if let bpcNum = extensions[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber {
            let bpc = bpcNum.intValue
            if bpc >= 8 && bpc <= 16 {
                detectedBitDepth = bpc
            }
        }
        // Inspect ISO/IEC 14496-15 HEVCDecoderConfigurationRecord (hvcC) for HEVC Main10 / 10-bit SDR
        if let hvccData = atoms?["hvcC"] as? Data, hvccData.count >= 18 {
            let profileIDC = hvccData[1] & 0x1F
            let bitDepthLuma = Int(hvccData[17] & 0x07) + 8
            if bitDepthLuma >= 10 && bitDepthLuma <= 12 {
                detectedBitDepth = max(detectedBitDepth, bitDepthLuma)
            } else if profileIDC == 2 {
                detectedBitDepth = max(detectedBitDepth, 10)
            }
        }
        if fourCC == "ap4x" {
            detectedBitDepth = max(detectedBitDepth, 12)
        } else if fourCC == "apch" || fourCC == "apcn" || fourCC == "apcs" || fourCC == "apco" || fourCC == "ap4h" || fourCC == "v210" {
            detectedBitDepth = max(detectedBitDepth, 10)
        }
        if inferredHDR {
            detectedBitDepth = max(detectedBitDepth, 10)
        }

        // 4. Dynamic Range Classification
        let dynamicRange: VideoDynamicRange
        if isDolbyVision {
            dynamicRange = .dolbyVision
        } else if isPQ {
            dynamicRange = .hdr10PQ
        } else if isHLG || trackHasHDR {
            dynamicRange = .hlg
        } else if detectedBitDepth >= 10 {
            dynamicRange = .sdr10Bit
        } else {
            dynamicRange = .sdr8Bit
        }

        return ParsedVideoFormat(
            codecName: codecName,
            codecShortName: codecShortName,
            bitDepth: detectedBitDepth,
            dynamicRange: dynamicRange,
            colorInfo: colorInfo
        )
    }

    private static func parseAudioSummary(formatDescription: CMFormatDescription?) -> String {
        guard let desc = formatDescription,
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else {
            return "保留原音軌"
        }
        let asbd = asbdPtr.pointee
        let codec: String
        switch asbd.mFormatID {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD:
            codec = "AAC"
        case kAudioFormatLinearPCM:
            codec = "PCM"
        case kAudioFormatAppleLossless:
            codec = "ALAC"
        case kAudioFormatFLAC:
            codec = "FLAC"
        case kAudioFormatOpus:
            codec = "Opus"
        case kAudioFormatAC3:
            codec = "AC-3"
        case kAudioFormatEnhancedAC3:
            codec = "EAC-3"
        case kAudioFormatMPEGLayer3:
            codec = "MP3"
        default:
            let fcc = Self.fourCharCodeString(asbd.mFormatID)
            codec = fcc.isEmpty ? "音訊" : fcc.uppercased()
        }

        var parts: [String] = [codec]
        if asbd.mSampleRate > 0 {
            let khz = asbd.mSampleRate / 1000.0
            if abs(khz.rounded() - khz) < 0.05 {
                parts.append(String(format: "%.0fkHz", khz))
            } else {
                parts.append(String(format: "%.1fkHz", khz))
            }
        }
        if asbd.mChannelsPerFrame > 0 {
            parts.append("\(asbd.mChannelsPerFrame)ch")
        }
        return parts.joined(separator: " · ")
    }

    private static func fourCharCodeString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        let chars = bytes.compactMap { b -> Character? in
            (b >= 32 && b <= 126) ? Character(UnicodeScalar(b)) : nil
        }
        return String(chars).trimmingCharacters(in: .whitespaces)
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
    static let minCustomBitrateMbps: Double = 1.0
    static let maxCustomBitrateMbps: Double = 300.0

    var enableRife: Bool = true
    var rifeMultiplier: Int = 2
    var enableFsr: Bool = true
    var upscaleAlgorithm: UpscaleAlgorithm = .amdFsr1
    var fsrScale: FsrScaleOption = .x2_0
    var colorPipelineMode: ColorPipelineMode = .auto
    var bitratePreset: BitratePreset = .medium
    var customBitrateMbps: Double = 35.0

    var isAnyEnabled: Bool {
        enableRife || enableFsr
    }

    static func clampBitrateMbps(_ mbps: Double) -> Double {
        min(max(mbps, minCustomBitrateMbps), maxCustomBitrateMbps)
    }

    static func formatBitrateMbps(_ mbps: Double) -> String {
        if mbps >= 10.0 {
            return String(format: "%.0f Mbps", mbps)
        }
        return String(format: "%.1f Mbps", mbps)
    }

    static func formatShortBitrateMbps(_ mbps: Double) -> String {
        if mbps >= 10.0 || abs(mbps.rounded() - mbps) < 0.05 {
            return "\(Int(mbps.rounded()))M"
        }
        return String(format: "%.1fM", mbps)
    }

    static func formatEditableBitrateMbps(_ mbps: Double) -> String {
        if abs(mbps.rounded() - mbps) < 0.05 {
            return String(format: "%.0f", mbps.rounded())
        }
        return String(format: "%.1f", mbps)
    }

    static func formatEstimatedSizeMB(_ mb: Double) -> String {
        if mb >= 1024.0 {
            return String(format: "%.2f GB", mb / 1024.0)
        }
        return String(format: "%.1f MB", mb)
    }

    /// Computes dynamic recommended video bitrate (Mbps) from output resolution, FPS, and 10-bit/8-bit color depth.
    func recommendedBitrateMbps(
        for preset: BitratePreset,
        outputWidth: Int,
        outputHeight: Int,
        outputFPS: Double,
        use10Bit: Bool
    ) -> Double {
        let clampedFPS = min(max(outputFPS, 15.0), Self.maxSupportedFPS)
        let colorMultiplier = use10Bit ? 1.30 : 1.00
        let bppFactor: Double
        let floorMbps: Double
        switch preset {
        case .low:
            bppFactor = 0.06
            floorMbps = use10Bit ? 4.0 : 2.5
        case .medium:
            bppFactor = 0.10
            floorMbps = use10Bit ? 8.0 : 5.0
        case .high:
            bppFactor = 0.16
            floorMbps = use10Bit ? 14.0 : 10.0
        case .custom:
            return Self.clampBitrateMbps(customBitrateMbps)
        }

        let rawMbps = (Double(outputWidth * outputHeight) * clampedFPS * bppFactor * colorMultiplier) / 1_000_000.0
        let clamped = min(max(rawMbps, floorMbps), Self.maxCustomBitrateMbps)
        if clamped >= 10.0 {
            return clamped.rounded()
        }
        return (clamped * 2.0).rounded() / 2.0
    }

    func recommendedBitrateMbps(for preset: BitratePreset, metadata: VideoMetadata?) -> Double {
        guard let meta = metadata else {
            switch preset {
            case .low: return 10.0
            case .medium: return 20.0
            case .high: return 35.0
            case .custom: return Self.clampBitrateMbps(customBitrateMbps)
            }
        }
        let dims = outputDimensions(rawWidth: meta.rawWidth, rawHeight: meta.rawHeight)
        let outFPS = outputFPS(for: meta.nominalFPS)
        let use10Bit = shouldUse10BitPipeline(for: meta)
        return recommendedBitrateMbps(
            for: preset,
            outputWidth: dims.width,
            outputHeight: dims.height,
            outputFPS: outFPS,
            use10Bit: use10Bit
        )
    }

    func targetBitrateMbps(
        outputWidth: Int,
        outputHeight: Int,
        outputFPS: Double,
        use10Bit: Bool
    ) -> Double {
        recommendedBitrateMbps(
            for: bitratePreset,
            outputWidth: outputWidth,
            outputHeight: outputHeight,
            outputFPS: outputFPS,
            use10Bit: use10Bit
        )
    }

    func targetBitrateMbps(for metadata: VideoMetadata?) -> Double {
        recommendedBitrateMbps(for: bitratePreset, metadata: metadata)
    }

    func targetBitrateBps(
        outputWidth: Int,
        outputHeight: Int,
        outputFPS: Double,
        use10Bit: Bool
    ) -> Int {
        let mbps = targetBitrateMbps(
            outputWidth: outputWidth,
            outputHeight: outputHeight,
            outputFPS: outputFPS,
            use10Bit: use10Bit
        )
        return Int((mbps * 1_000_000.0).rounded())
    }

    func estimatedOutputSizeMB(for metadata: VideoMetadata?) -> Double? {
        guard let meta = metadata else { return nil }
        let videoMbps = targetBitrateMbps(for: meta)
        let audioMbps = meta.hasAudio ? 0.192 : 0.0
        let totalBytes = ((videoMbps + audioMbps) * 1_000_000.0 / 8.0) * meta.durationSeconds
        return max(0.1, totalBytes / (1024.0 * 1024.0))
    }

    /// Whether the processing pipeline should run in 10-bit FP16 + HEVC Main10 mode.
    func shouldUse10BitPipeline(for metadata: VideoMetadata?) -> Bool {
        switch colorPipelineMode {
        case .auto:
            guard let meta = metadata else { return false }
            return meta.isHDR || meta.bitDepth >= 10
        case .force10Bit:
            return true
        case .force8Bit:
            return false
        }
    }

    /// Human-readable label for the active output color pipeline.
    func activeColorPipelineLabel(for metadata: VideoMetadata?) -> String {
        let use10Bit = shouldUse10BitPipeline(for: metadata)
        if use10Bit {
            if let meta = metadata, meta.isHDR {
                return "10-bit HDR · \(meta.colorInfo.transferLabel) (HEVC Main10)"
            }
            return "10-bit SDR · \(metadata?.colorInfo.primariesLabel ?? "BT.709") (HEVC Main10)"
        }
        return "8-bit SDR"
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
        let colorSuffix = shouldUse10BitPipeline(for: metadata)
            ? (metadata?.isHDR == true ? " · 10-bit HDR 管線" : " · 10-bit FP16 管線")
            : ""
        switch (enableRife, enableFsr) {
        case (true, true):
            let mult = effectiveRifeMultiplier(for: metadata?.nominalFPS)
            return "先 RIFE \(mult)x 補幀（原解析度） → 後 \(upscaleAlgorithm.title) \(fsrScale.title) 超分\(colorSuffix)"
        case (true, false):
            let mult = effectiveRifeMultiplier(for: metadata?.nominalFPS)
            return "僅執行 RIFE \(mult)x AI 補幀\(colorSuffix)"
        case (false, true):
            return "僅執行 \(upscaleAlgorithm.title) \(fsrScale.title) 超分\(colorSuffix)"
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
    let outputBitDepth: Int
    let outputColorLabel: String
    let outputBitrateMbps: Double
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
