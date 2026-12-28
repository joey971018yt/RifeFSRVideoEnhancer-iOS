import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Metal
import MetalFX
import VideoToolbox

final class PipelineCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var _isCancelled: Bool = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCancelled
    }

    func cancel() {
        lock.lock()
        _isCancelled = true
        lock.unlock()
    }
}

final class VideoEnhancementPipeline {
    private static let workingTimescale: CMTimeScale = 60000

    static func processVideo(
        metadata: VideoMetadata,
        options: EnhancementOptions,
        cancelToken: PipelineCancelToken,
        onProgress: @escaping @Sendable (ProcessingProgress) -> Void
    ) async throws -> EnhancementResult {
        guard options.isAnyEnabled else {
            throw EnhancementError.noEnhancementSelected
        }

        if options.enableFsr && options.upscaleAlgorithm == .appleMetalFX && !MetalEnhancerContext.isMetalFXSupportedOnDevice {
            throw EnhancementError.metalFXUnsupported
        }

        if options.enableRife && EnhancementOptions.validMultipliers(for: metadata.nominalFPS).isEmpty {
            throw EnhancementError.sourceAlreadyAtMaxFPS(metadata.nominalFPS)
        }

        let asset = AVURLAsset(url: metadata.url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw EnhancementError.noVideoTrack
        }
        let audioTrack = (try? await asset.loadTracks(withMediaType: .audio))?.first
        let audioFormatHint: CMFormatDescription?
        if let aTrack = audioTrack {
            audioFormatHint = (try? await aTrack.load(.formatDescriptions))?.first
        } else {
            audioFormatHint = nil
        }

        // Run synchronous GPU/CoreML/AVAssetWriter pipeline on a dedicated high-priority worker thread
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try Self.runSynchronousPipeline(
                        asset: asset,
                        videoTrack: videoTrack,
                        audioTrack: audioTrack,
                        audioFormatHint: audioFormatHint,
                        metadata: metadata,
                        options: options,
                        cancelToken: cancelToken,
                        onProgress: onProgress
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func runSynchronousPipeline(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        audioTrack: AVAssetTrack?,
        audioFormatHint: CMFormatDescription?,
        metadata: VideoMetadata,
        options: EnhancementOptions,
        cancelToken: PipelineCancelToken,
        onProgress: @escaping @Sendable (ProcessingProgress) -> Void
    ) throws -> EnhancementResult {
        let startTime = CFAbsoluteTimeGetCurrent()

        let metalCtx = try MetalEnhancerContext()
        let rifeRunner: RifeCoreMLRunner? = options.enableRife ? try RifeCoreMLRunner(device: metalCtx.device) : nil
        let rifeMult = options.effectiveRifeMultiplier(for: metadata.nominalFPS)
        let runRife = options.enableRife && rifeMult >= 2
        let runFsr = options.enableFsr

        let use10Bit = options.shouldUse10BitPipeline(for: metadata)
        let isHDR = use10Bit && metadata.isHDR
        let outputColorInfo = metadata.colorInfo
        let outputBT2020 = outputColorInfo.isBT2020

        // 1. Setup AVAssetReader
        let assetReader: AVAssetReader
        do {
            assetReader = try AVAssetReader(asset: asset)
        } catch {
            throw EnhancementError.readerSetupFailed(error.localizedDescription)
        }

        let readerPixelFormat: OSType = use10Bit
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_32BGRA

        let readerOutputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: readerPixelFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        let videoReaderOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: readerOutputSettings)
        videoReaderOutput.alwaysCopiesSampleData = false
        guard assetReader.canAdd(videoReaderOutput) else {
            throw EnhancementError.readerSetupFailed("無法加入視訊解碼輸出軌")
        }
        assetReader.add(videoReaderOutput)

        var audioReaderOutput: AVAssetReaderTrackOutput?
        if let aTrack = audioTrack {
            let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
            aOut.alwaysCopiesSampleData = false
            if assetReader.canAdd(aOut) {
                assetReader.add(aOut)
                audioReaderOutput = aOut
            }
        }

        guard assetReader.startReading() else {
            let msg = assetReader.error?.localizedDescription ?? "未知讀取錯誤"
            throw EnhancementError.readerSetupFailed(msg)
        }

        // Pull first video frame to determine exact decoded CVPixelBuffer dimensions, format & start PTS
        guard let firstSample = videoReaderOutput.copyNextSampleBuffer(),
              let firstPB = CMSampleBufferGetImageBuffer(firstSample) else {
            assetReader.cancelReading()
            throw EnhancementError.readerSetupFailed("無法解碼第一幀視訊畫面")
        }

        let inW = CVPixelBufferGetWidth(firstPB)
        let inH = CVPixelBufferGetHeight(firstPB)
        let firstPTS = CMSampleBufferGetPresentationTimeStamp(firstSample)

        let decodedPixFmt = CVPixelBufferGetPixelFormatType(firstPB)
        let inputIs10BitYuv = (
            decodedPixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
            decodedPixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        )
        let inputIsFullRange = (decodedPixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        let inputIsBT2020: Bool
        if let matrixAttachment = CVBufferCopyAttachment(firstPB, kCVImageBufferYCbCrMatrixKey, nil) as? String {
            if matrixAttachment == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
                inputIsBT2020 = true
            } else if matrixAttachment == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
                inputIsBT2020 = false
            } else {
                inputIsBT2020 = metadata.colorInfo.isBT2020
            }
        } else {
            inputIsBT2020 = metadata.colorInfo.isBT2020
        }

        let outRawDims = options.outputDimensions(rawWidth: inW, rawHeight: inH)
        let outW = outRawDims.width
        let outH = outRawDims.height
        let outFPS = options.outputFPS(for: metadata.nominalFPS)

        // 2. Setup Output File & AVAssetWriter
        let outputFileName = "Enhanced_\(Int(Date().timeIntervalSince1970)).mp4"
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(outputFileName)
        try? FileManager.default.removeItem(at: outputURL)

        let assetWriter: AVAssetWriter
        do {
            assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            assetReader.cancelReading()
            throw EnhancementError.writerSetupFailed(error.localizedDescription)
        }

        let targetBitrate = options.targetBitrateBps(
            outputWidth: outW,
            outputHeight: outH,
            outputFPS: outFPS,
            use10Bit: use10Bit
        )

        func make8BitVideoSettings(codec: AVVideoCodecType) -> [String: Any] {
            return [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: outW,
                AVVideoHeightKey: outH,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: targetBitrate,
                    AVVideoExpectedSourceFrameRateKey: Int(outFPS.rounded())
                ]
            ]
        }

        func make10BitVideoSettings(includeHDRMetadataInsertion: Bool) -> [String: Any] {
            var compressionProps: [String: Any] = [
                AVVideoAverageBitRateKey: targetBitrate,
                AVVideoExpectedSourceFrameRateKey: Int(outFPS.rounded()),
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String
            ]
            if includeHDRMetadataInsertion && isHDR {
                compressionProps[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] = kVTHDRMetadataInsertionMode_Auto as String
            }
            return [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: outW,
                AVVideoHeightKey: outH,
                AVVideoCompressionPropertiesKey: compressionProps,
                AVVideoColorPropertiesKey: outputColorInfo.avVideoColorProperties
            ]
        }

        let videoSettings: [String: Any]
        if use10Bit {
            let primary10Bit = make10BitVideoSettings(includeHDRMetadataInsertion: true)
            if assetWriter.canApply(outputSettings: primary10Bit, forMediaType: .video) {
                videoSettings = primary10Bit
            } else {
                let fallback10Bit = make10BitVideoSettings(includeHDRMetadataInsertion: false)
                if assetWriter.canApply(outputSettings: fallback10Bit, forMediaType: .video) {
                    videoSettings = fallback10Bit
                } else {
                    assetReader.cancelReading()
                    throw EnhancementError.outputResolutionUnsupported(outW, outH)
                }
            }
        } else {
            let hevcSettings = make8BitVideoSettings(codec: .hevc)
            if assetWriter.canApply(outputSettings: hevcSettings, forMediaType: .video) {
                videoSettings = hevcSettings
            } else {
                let h264Settings = make8BitVideoSettings(codec: .h264)
                if assetWriter.canApply(outputSettings: h264Settings, forMediaType: .video) {
                    videoSettings = h264Settings
                } else {
                    assetReader.cancelReading()
                    throw EnhancementError.outputResolutionUnsupported(outW, outH)
                }
            }
        }

        let videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoWriterInput.expectsMediaDataInRealTime = false
        videoWriterInput.transform = EnhancementOptions.scaledTransform(
            original: metadata.preferredTransform,
            outputRawWidth: outW,
            outputRawHeight: outH
        )

        let writerPixelFormat: OSType = use10Bit
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_32BGRA

        let sourcePixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: writerPixelFormat,
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        let pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoWriterInput,
            sourcePixelBufferAttributes: sourcePixelBufferAttributes
        )

        guard assetWriter.canAdd(videoWriterInput) else {
            assetReader.cancelReading()
            throw EnhancementError.writerSetupFailed("無法加入視訊編碼輸入軌")
        }
        assetWriter.add(videoWriterInput)

        var audioWriterInput: AVAssetWriterInput?
        if audioTrack != nil, audioReaderOutput != nil {
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormatHint)
            aIn.expectsMediaDataInRealTime = false
            if assetWriter.canAdd(aIn) {
                assetWriter.add(aIn)
                audioWriterInput = aIn
            }
        }

        guard assetWriter.startWriting() else {
            assetReader.cancelReading()
            let msg = assetWriter.error?.localizedDescription ?? "未知寫入錯誤"
            throw EnhancementError.writerSetupFailed(msg)
        }

        let sessionStartPTS = CMTimeCompare(firstPTS, .zero) < 0 ? firstPTS : .zero
        assetWriter.startSession(atSourceTime: sessionStartPTS)

        // 3. Start Concurrent Audio Passthrough (if audio exists)
        let audioGroup = DispatchGroup()
        let audioQueue = DispatchQueue(label: "com.rifefsr.audio.passthrough", qos: .userInitiated)
        let audioStateLock = NSLock()
        var audioFinished = false
        func completeAudioIfNeeded(_ input: AVAssetWriterInput, markInput: Bool) {
            audioStateLock.lock()
            let shouldComplete = !audioFinished
            audioFinished = true
            audioStateLock.unlock()
            if shouldComplete {
                if markInput {
                    input.markAsFinished()
                }
                audioGroup.leave()
            }
        }

        if let aWriterIn = audioWriterInput, let aReaderOut = audioReaderOutput {
            audioGroup.enter()
            aWriterIn.requestMediaDataWhenReady(on: audioQueue) {
                while aWriterIn.isReadyForMoreMediaData {
                    if cancelToken.isCancelled || assetWriter.status != .writing {
                        completeAudioIfNeeded(aWriterIn, markInput: false)
                        return
                    }
                    if let audioSample = aReaderOut.copyNextSampleBuffer() {
                        if !aWriterIn.append(audioSample) {
                            completeAudioIfNeeded(aWriterIn, markInput: false)
                            return
                        }
                    } else {
                        completeAudioIfNeeded(aWriterIn, markInput: true)
                        return
                    }
                }
            }
        }

        // 4. Pre-allocate Reusable Intermediate GPU Textures, MetalFX Scalers & 512x512 RIFE IOSurface Buffers
        let useMetalFX = runFsr && (options.upscaleAlgorithm == .appleMetalFX)
        let useAmdFsr = runFsr && (options.upscaleAlgorithm == .amdFsr1)

        func abortSetupAndCleanup() {
            cancelToken.cancel()
            audioQueue.sync {
                if let aWriterIn = audioWriterInput {
                    completeAudioIfNeeded(aWriterIn, markInput: false)
                }
                assetReader.cancelReading()
                assetWriter.cancelWriting()
            }
            try? FileManager.default.removeItem(at: outputURL)
        }

        var primaryMetalFXScaler: MTLFXSpatialScaler?
        var rifeMetalFXScaler: MTLFXSpatialScaler?
        var warpedNativeIsFP16 = false
        let warpedNativeTex: MTLTexture?

        if use10Bit {
            if useMetalFX {
                guard let fp16Scaler = metalCtx.makeMetalFXSpatialScaler(
                    inputWidth: inW,
                    inputHeight: inH,
                    inputFormat: .rgba16Float,
                    outputWidth: outW,
                    outputHeight: outH,
                    outputFormat: .rgba16Float
                ) else {
                    abortSetupAndCleanup()
                    throw EnhancementError.metalFXUnsupported
                }
                primaryMetalFXScaler = fp16Scaler
                rifeMetalFXScaler = fp16Scaler
            }
            if runRife && runFsr {
                warpedNativeIsFP16 = true
                warpedNativeTex = try metalCtx.makePrivateTexture(width: inW, height: inH, pixelFormat: .rgba16Float)
            } else {
                warpedNativeTex = nil
            }
        } else if useMetalFX {
            guard let bgraScaler = metalCtx.makeMetalFXSpatialScaler(
                inputWidth: inW,
                inputHeight: inH,
                inputFormat: .bgra8Unorm,
                outputWidth: outW,
                outputHeight: outH,
                outputFormat: .bgra8Unorm
            ) else {
                abortSetupAndCleanup()
                throw EnhancementError.metalFXUnsupported
            }
            primaryMetalFXScaler = bgraScaler

            if runRife {
                if let fp16Scaler = metalCtx.makeMetalFXSpatialScaler(
                    inputWidth: inW,
                    inputHeight: inH,
                    inputFormat: .rgba16Float,
                    outputWidth: outW,
                    outputHeight: outH,
                    outputFormat: .bgra8Unorm
                ) {
                    rifeMetalFXScaler = fp16Scaler
                    warpedNativeIsFP16 = true
                    warpedNativeTex = try metalCtx.makePrivateTexture(width: inW, height: inH, pixelFormat: .rgba16Float)
                } else {
                    rifeMetalFXScaler = bgraScaler
                    warpedNativeIsFP16 = false
                    warpedNativeTex = try metalCtx.makePrivateTexture(width: inW, height: inH, pixelFormat: .bgra8Unorm)
                }
            } else {
                warpedNativeTex = nil
            }
        } else if useAmdFsr {
            if runRife {
                warpedNativeIsFP16 = true
                warpedNativeTex = try metalCtx.makePrivateTexture(width: inW, height: inH, pixelFormat: .rgba16Float)
            } else {
                warpedNativeTex = nil
            }
        } else {
            warpedNativeTex = nil
        }

        let easuScratchTex: MTLTexture? = useAmdFsr
            ? try metalCtx.makePrivateTexture(width: outW, height: outH, pixelFormat: .rgba16Float)
            : nil

        // 10-bit HDR FP16 working textures (allocated only when 10-bit pipeline is active)
        let nativeRgbTex0: MTLTexture? = use10Bit
            ? try metalCtx.makePrivateTexture(width: inW, height: inH, pixelFormat: .rgba16Float)
            : nil
        let nativeRgbTex1: MTLTexture? = (use10Bit && runRife)
            ? try metalCtx.makePrivateTexture(width: inW, height: inH, pixelFormat: .rgba16Float)
            : nil
        let outRgbTex10: MTLTexture? = (use10Bit && (runFsr || runRife))
            ? try metalCtx.makePrivateTexture(width: outW, height: outH, pixelFormat: .rgba16Float)
            : nil

        var metalFXInBounceTex: MTLTexture?
        var metalFXOutBounceTex: MTLTexture?

        var rifeBuf0: CVPixelBuffer? = runRife ? try metalCtx.makeIOSurfacePixelBuffer(width: RifeCoreMLRunner.gridSize, height: RifeCoreMLRunner.gridSize) : nil
        var rifeBuf1: CVPixelBuffer? = runRife ? try metalCtx.makeIOSurfacePixelBuffer(width: RifeCoreMLRunner.gridSize, height: RifeCoreMLRunner.gridSize) : nil

        let estTotalOutFrames: Int = runRife
            ? max(1, (metadata.estimatedFrameCount - 1) * rifeMult + 1)
            : max(1, metadata.estimatedFrameCount)

        let stageText = options.pipelineSummary(for: metadata)
        var writtenFrames = 0
        var lastAppendedPTS: CMTime?

        // Helper to wait for AVAssetWriter video input readiness with cancellation support
        func waitUntilWriterReady() throws {
            while !videoWriterInput.isReadyForMoreMediaData {
                if cancelToken.isCancelled {
                    throw EnhancementError.cancelled
                }
                if assetWriter.status == .failed {
                    let msg = assetWriter.error?.localizedDescription ?? "編碼寫入中斷"
                    throw EnhancementError.encodingFailed(msg)
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }

        func allocateOutputPixelBuffer() throws -> CVPixelBuffer {
            guard let pool = pixelBufferAdaptor.pixelBufferPool else {
                throw EnhancementError.pixelBufferAllocationFailed
            }
            var outPB: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outPB)
            guard status == kCVReturnSuccess, let unwrapped = outPB else {
                throw EnhancementError.pixelBufferAllocationFailed
            }
            if use10Bit {
                CVBufferSetAttachment(unwrapped, kCVImageBufferColorPrimariesKey, outputColorInfo.cvPrimaries, .shouldPropagate)
                CVBufferSetAttachment(unwrapped, kCVImageBufferTransferFunctionKey, outputColorInfo.cvTransferFunction, .shouldPropagate)
                CVBufferSetAttachment(unwrapped, kCVImageBufferYCbCrMatrixKey, outputColorInfo.cvYCbCrMatrix, .shouldPropagate)
            }
            return unwrapped
        }

        func appendFrame(_ pixelBuffer: CVPixelBuffer, desiredPTS: CMTime) throws {
            try waitUntilWriterReady()
            var pts = CMTimeConvertScale(desiredPTS, timescale: Self.workingTimescale, method: .roundHalfAwayFromZero)
            if let last = lastAppendedPTS, CMTimeCompare(pts, last) <= 0 {
                pts = CMTimeAdd(last, CMTime(value: 1, timescale: Self.workingTimescale))
            }
            guard pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: pts) else {
                let msg = assetWriter.error?.localizedDescription ?? "附加視訊幀失敗"
                throw EnhancementError.encodingFailed(msg)
            }
            lastAppendedPTS = pts
            writtenFrames += 1

            if writtenFrames == 1 || writtenFrames % 3 == 0 || writtenFrames >= estTotalOutFrames {
                let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - startTime)
                let speed = Double(writtenFrames) / elapsed
                let frac = min(0.99, Double(writtenFrames) / Double(max(1, estTotalOutFrames)))
                onProgress(
                    ProcessingProgress(
                        fractionCompleted: frac,
                        processedOutputFrames: writtenFrames,
                        estimatedTotalOutputFrames: estTotalOutFrames,
                        currentProcessingFPS: speed,
                        stageDescription: stageText
                    )
                )
            }
        }

        /// Encodes either Apple MetalFX Spatial Upscaling or AMD FSR 1.0 (EASU + RCAS) into `commandBuffer`.
        func encodeSelectedUpscaler(
            commandBuffer: MTLCommandBuffer,
            source: MTLTexture,
            destination: MTLTexture,
            fromRifeIntermediate: Bool
        ) throws {
            if useMetalFX {
                let activeScaler = (fromRifeIntermediate ? rifeMetalFXScaler : primaryMetalFXScaler) ?? primaryMetalFXScaler
                guard let scaler = activeScaler else {
                    throw EnhancementError.metalFXUnsupported
                }

                let effectiveSrc: MTLTexture
                if source.usage.contains(scaler.colorTextureUsage) {
                    effectiveSrc = source
                } else {
                    let bounceFormat: MTLPixelFormat = (use10Bit || (fromRifeIntermediate && warpedNativeIsFP16)) ? .rgba16Float : .bgra8Unorm
                    if metalFXInBounceTex == nil || metalFXInBounceTex?.pixelFormat != bounceFormat {
                        metalFXInBounceTex = try metalCtx.makePrivateTexture(width: inW, height: inH, pixelFormat: bounceFormat)
                    }
                    let bounceIn = metalFXInBounceTex!
                    metalCtx.encodeResize(commandBuffer: commandBuffer, source: source, destination: bounceIn)
                    effectiveSrc = bounceIn
                }

                if destination.usage.contains(scaler.outputTextureUsage) {
                    metalCtx.encodeMetalFXUpscale(
                        commandBuffer: commandBuffer,
                        scaler: scaler,
                        source: effectiveSrc,
                        destination: destination
                    )
                } else {
                    let outBounceFormat: MTLPixelFormat = use10Bit ? .rgba16Float : .bgra8Unorm
                    if metalFXOutBounceTex == nil || metalFXOutBounceTex?.pixelFormat != outBounceFormat {
                        metalFXOutBounceTex = try metalCtx.makePrivateTexture(width: outW, height: outH, pixelFormat: outBounceFormat)
                    }
                    let bounceOut = metalFXOutBounceTex!
                    metalCtx.encodeMetalFXUpscale(
                        commandBuffer: commandBuffer,
                        scaler: scaler,
                        source: effectiveSrc,
                        destination: bounceOut
                    )
                    metalCtx.encodeResize(commandBuffer: commandBuffer, source: bounceOut, destination: destination)
                }
            } else if let easuScratch = easuScratchTex {
                metalCtx.encodeFsr1Upscale(
                    commandBuffer: commandBuffer,
                    source: source,
                    easuScratch: easuScratch,
                    destination: destination
                )
            }
        }

        // MARK: - 8-bit SDR Frame Helpers

        /// Processes a single non-interpolated 8-bit frame (FSR 1.0 / MetalFX upscale or direct copy) and appends it.
        func emitDirectOrUpscaledFrame8Bit(sourcePB: CVPixelBuffer, pts: CMTime) throws {
            try autoreleasepool {
                let outPB = try allocateOutputPixelBuffer()
                let srcWrapped = try metalCtx.makeTexture(from: sourcePB)
                let outWrapped = try metalCtx.makeTexture(from: outPB)

                guard let cmdBuf = metalCtx.commandQueue.makeCommandBuffer() else {
                    throw EnhancementError.metalUnavailable
                }

                if runFsr {
                    try encodeSelectedUpscaler(
                        commandBuffer: cmdBuf,
                        source: srcWrapped.texture,
                        destination: outWrapped.texture,
                        fromRifeIntermediate: false
                    )
                } else {
                    metalCtx.encodeResize(
                        commandBuffer: cmdBuf,
                        source: srcWrapped.texture,
                        destination: outWrapped.texture
                    )
                }

                cmdBuf.commit()
                cmdBuf.waitUntilCompleted()
                _ = (srcWrapped.cvTexture, outWrapped.cvTexture)
                metalCtx.flushTextureCache()

                try appendFrame(outPB, desiredPTS: pts)
            }
        }

        func downsampleTo512From8Bit(sourcePB: CVPixelBuffer, dest512PB: CVPixelBuffer) throws {
            try autoreleasepool {
                let srcWrapped = try metalCtx.makeTexture(from: sourcePB)
                let dstWrapped = try metalCtx.makeTexture(from: dest512PB)
                guard let cmdBuf = metalCtx.commandQueue.makeCommandBuffer() else {
                    throw EnhancementError.metalUnavailable
                }
                metalCtx.encodeResize(
                    commandBuffer: cmdBuf,
                    source: srcWrapped.texture,
                    destination: dstWrapped.texture
                )
                cmdBuf.commit()
                cmdBuf.waitUntilCompleted()
                _ = (srcWrapped.cvTexture, dstWrapped.cvTexture)
            }
        }

        // MARK: - 10-bit HDR FP16 Frame Helpers

        /// Decodes a 10-bit YUV (or fallback BGRA) source frame into FP16 perceptual RGB (`destRgbTex`),
        /// optionally downsampling to a 512x512 Core ML buffer in the same GPU command buffer.
        func decodeSourceToRgb10(
            sourcePB: CVPixelBuffer,
            destRgbTex: MTLTexture,
            downsampleTo512 dest512PB: CVPixelBuffer?
        ) throws {
            try autoreleasepool {
                guard let cmdBuf = metalCtx.commandQueue.makeCommandBuffer() else {
                    throw EnhancementError.metalUnavailable
                }

                var yuvRetainer: WrappedYuv10Textures?
                var bgraRetainer: CVMetalTexture?
                var dst512Retainer: CVMetalTexture?

                if inputIs10BitYuv {
                    let wrapped = try metalCtx.makeYuv10Textures(from: sourcePB)
                    yuvRetainer = wrapped
                    metalCtx.encodeYuv10ToRgb(
                        commandBuffer: cmdBuf,
                        yTexture: wrapped.yTexture,
                        uvTexture: wrapped.uvTexture,
                        destination: destRgbTex,
                        isBT2020: inputIsBT2020,
                        isFullRange: inputIsFullRange
                    )
                } else {
                    let wrapped = try metalCtx.makeTexture(from: sourcePB)
                    bgraRetainer = wrapped.cvTexture
                    metalCtx.encodeResize(
                        commandBuffer: cmdBuf,
                        source: wrapped.texture,
                        destination: destRgbTex
                    )
                }

                if let d512 = dest512PB {
                    let dst512Wrapped = try metalCtx.makeTexture(from: d512)
                    dst512Retainer = dst512Wrapped.cvTexture
                    metalCtx.encodeResize(
                        commandBuffer: cmdBuf,
                        source: destRgbTex,
                        destination: dst512Wrapped.texture
                    )
                }

                cmdBuf.commit()
                cmdBuf.waitUntilCompleted()
                _ = (yuvRetainer, bgraRetainer, dst512Retainer)
            }
        }

        /// Processes an FP16 perceptual RGB native frame (upscaling via FSR 1.0 / MetalFX if enabled),
        /// encodes back to 10-bit bi-planar `x420`, and appends to `AVAssetWriter`.
        func emitFrameFromRgb10(rgbTex: MTLTexture, pts: CMTime) throws {
            try autoreleasepool {
                let outPB = try allocateOutputPixelBuffer()
                let outYuv = try metalCtx.makeYuv10Textures(from: outPB)

                guard let cmdBuf = metalCtx.commandQueue.makeCommandBuffer() else {
                    throw EnhancementError.metalUnavailable
                }

                if runFsr, let outRgb = outRgbTex10 {
                    try encodeSelectedUpscaler(
                        commandBuffer: cmdBuf,
                        source: rgbTex,
                        destination: outRgb,
                        fromRifeIntermediate: false
                    )
                    metalCtx.encodeRgbToYuv10(
                        commandBuffer: cmdBuf,
                        source: outRgb,
                        yDestination: outYuv.yTexture,
                        uvDestination: outYuv.uvTexture,
                        isBT2020: outputBT2020,
                        isFullRange: false
                    )
                } else {
                    metalCtx.encodeRgbToYuv10(
                        commandBuffer: cmdBuf,
                        source: rgbTex,
                        yDestination: outYuv.yTexture,
                        uvDestination: outYuv.uvTexture,
                        isBT2020: outputBT2020,
                        isFullRange: false
                    )
                }

                cmdBuf.commit()
                cmdBuf.waitUntilCompleted()
                _ = outYuv
                metalCtx.flushTextureCache()

                try appendFrame(outPB, desiredPTS: pts)
            }
        }

        // 5. Main Streaming Video Loop
        var pipelineError: Error?

        do {
            if use10Bit {
                // =========================================================================
                // 10-BIT HDR / FP16 PIPELINE (x420 <-> rgba16Float <-> x420 + HEVC Main10)
                // =========================================================================
                guard var prevRgbTex = nativeRgbTex0 else {
                    throw EnhancementError.pixelBufferAllocationFailed
                }

                if !runRife {
                    // Mode A (10-bit): Super-Resolution Only
                    try decodeSourceToRgb10(sourcePB: firstPB, destRgbTex: prevRgbTex, downsampleTo512: nil)
                    try emitFrameFromRgb10(rgbTex: prevRgbTex, pts: firstPTS)

                    while true {
                        if cancelToken.isCancelled { throw EnhancementError.cancelled }
                        var shouldBreak = false
                        try autoreleasepool {
                            guard let sample = videoReaderOutput.copyNextSampleBuffer() else {
                                shouldBreak = true
                                return
                            }
                            if let pb = CMSampleBufferGetImageBuffer(sample) {
                                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                                try decodeSourceToRgb10(sourcePB: pb, destRgbTex: prevRgbTex, downsampleTo512: nil)
                                try emitFrameFromRgb10(rgbTex: prevRgbTex, pts: pts)
                            }
                        }
                        if shouldBreak { break }
                    }
                } else {
                    // Mode B/C (10-bit): RIFE Interpolation First -> Optional AMD FSR 1.0 / Apple MetalFX Second
                    guard let runner = rifeRunner,
                          var currRgbTex = nativeRgbTex1,
                          let outRgb = outRgbTex10,
                          var buf512Prev = rifeBuf0,
                          var buf512Curr = rifeBuf1 else {
                        throw EnhancementError.coreMLModelMissing
                    }

                    var prevPTS: CMTime = firstPTS
                    try decodeSourceToRgb10(sourcePB: firstPB, destRgbTex: prevRgbTex, downsampleTo512: buf512Prev)

                    while true {
                        if cancelToken.isCancelled { throw EnhancementError.cancelled }

                        var nextFramePair: (pb: CVPixelBuffer, pts: CMTime)?
                        autoreleasepool {
                            if let nextSample = videoReaderOutput.copyNextSampleBuffer(),
                               let pb = CMSampleBufferGetImageBuffer(nextSample) {
                                let pts = CMSampleBufferGetPresentationTimeStamp(nextSample)
                                nextFramePair = (pb, pts)
                            }
                        }

                        guard let curr = nextFramePair else {
                            break
                        }

                        let currPB = curr.pb
                        let currPTS = curr.pts

                        let prev60k = CMTimeConvertScale(prevPTS, timescale: Self.workingTimescale, method: .roundHalfAwayFromZero)
                        let curr60k = CMTimeConvertScale(currPTS, timescale: Self.workingTimescale, method: .roundHalfAwayFromZero)
                        let deltaTicks = curr60k.value - prev60k.value

                        if deltaTicks <= 0 {
                            continue
                        }

                        // Sub-frame k = 0: Emit original frame `prevRgbTex`
                        try emitFrameFromRgb10(rgbTex: prevRgbTex, pts: prev60k)

                        // Decode `currPB` ONCE to FP16 RGB + 512x512 RIFE preview
                        try decodeSourceToRgb10(sourcePB: currPB, destRgbTex: currRgbTex, downsampleTo512: buf512Curr)
                        let isHardSceneCut = RifeCoreMLRunner.isSceneCut(buf0: buf512Prev, buf1: buf512Curr)

                        // Sub-frames k = 1 ..< rifeMult
                        for k in 1..<rifeMult {
                            if cancelToken.isCancelled { throw EnhancementError.cancelled }

                            let offsetTicks = Int64((Double(deltaTicks) * Double(k) / Double(rifeMult)).rounded())
                            let subPTS = CMTime(value: prev60k.value + offsetTicks, timescale: Self.workingTimescale)
                            if subPTS.value <= prev60k.value || subPTS.value >= curr60k.value {
                                continue
                            }

                            let t = Float(k) / Float(rifeMult)

                            if isHardSceneCut {
                                let chosenTex = (t < 0.5) ? prevRgbTex : currRgbTex
                                try emitFrameFromRgb10(rgbTex: chosenTex, pts: subPTS)
                            } else {
                                try autoreleasepool {
                                    let (flowBuf, flowLayout) = try runner.predictFlow(
                                        img0Buffer: buf512Prev,
                                        img1Buffer: buf512Curr,
                                        timestep: t
                                    )

                                    let outPB = try allocateOutputPixelBuffer()
                                    let outYuv = try metalCtx.makeYuv10Textures(from: outPB)

                                    guard let cmdBuf = metalCtx.commandQueue.makeCommandBuffer() else {
                                        throw EnhancementError.metalUnavailable
                                    }

                                    if runFsr, let nativeWarpTex = warpedNativeTex {
                                        // Step 1: Full-resolution FP16 RIFE warp & blend at native resolution
                                        metalCtx.encodeRifeWarpBlend(
                                            commandBuffer: cmdBuf,
                                            frame0: prevRgbTex,
                                            frame1: currRgbTex,
                                            flowMaskBuffer: flowBuf,
                                            layout: flowLayout,
                                            destination: nativeWarpTex
                                        )
                                        // Step 2: FP16 Super-Resolution (AMD FSR 1.0 or Apple MetalFX)
                                        try encodeSelectedUpscaler(
                                            commandBuffer: cmdBuf,
                                            source: nativeWarpTex,
                                            destination: outRgb,
                                            fromRifeIntermediate: true
                                        )
                                    } else {
                                        // RIFE-only in FP16
                                        metalCtx.encodeRifeWarpBlend(
                                            commandBuffer: cmdBuf,
                                            frame0: prevRgbTex,
                                            frame1: currRgbTex,
                                            flowMaskBuffer: flowBuf,
                                            layout: flowLayout,
                                            destination: outRgb
                                        )
                                    }

                                    // Step 3: Encode FP16 perceptual RGB -> 10-bit bi-planar x420
                                    metalCtx.encodeRgbToYuv10(
                                        commandBuffer: cmdBuf,
                                        source: outRgb,
                                        yDestination: outYuv.yTexture,
                                        uvDestination: outYuv.uvTexture,
                                        isBT2020: outputBT2020,
                                        isFullRange: false
                                    )

                                    cmdBuf.commit()
                                    cmdBuf.waitUntilCompleted()
                                    _ = outYuv
                                    metalCtx.flushTextureCache()

                                    try appendFrame(outPB, desiredPTS: subPTS)
                                }
                            }
                        }

                        // Advance sliding window & ping-pong both FP16 RGB textures and 512x512 RIFE buffers
                        prevPTS = currPTS
                        swap(&prevRgbTex, &currRgbTex)
                        swap(&buf512Prev, &buf512Curr)
                    }

                    // Emit the final source frame
                    if !cancelToken.isCancelled {
                        try emitFrameFromRgb10(rgbTex: prevRgbTex, pts: prevPTS)
                    }
                    rifeBuf0 = buf512Prev
                    rifeBuf1 = buf512Curr
                }
            } else {
                // =========================================================================
                // 8-BIT SDR ZERO-COPY BGRA8 PIPELINE
                // =========================================================================
                if !runRife {
                    // Mode A (8-bit): Super-Resolution Only (AMD FSR 1.0 or Apple MetalFX)
                    try emitDirectOrUpscaledFrame8Bit(sourcePB: firstPB, pts: firstPTS)

                    while true {
                        if cancelToken.isCancelled { throw EnhancementError.cancelled }
                        var shouldBreak = false
                        try autoreleasepool {
                            guard let sample = videoReaderOutput.copyNextSampleBuffer() else {
                                shouldBreak = true
                                return
                            }
                            if let pb = CMSampleBufferGetImageBuffer(sample) {
                                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                                try emitDirectOrUpscaledFrame8Bit(sourcePB: pb, pts: pts)
                            }
                        }
                        if shouldBreak { break }
                    }
                } else {
                    // Mode B (RIFE Only) & Mode C (RIFE Interpolation First -> AMD FSR 1.0 / Apple MetalFX Second)
                    guard let runner = rifeRunner,
                          var buf512Prev = rifeBuf0,
                          var buf512Curr = rifeBuf1 else {
                        throw EnhancementError.coreMLModelMissing
                    }

                    var prevPB: CVPixelBuffer = firstPB
                    var prevPTS: CMTime = firstPTS
                    try downsampleTo512From8Bit(sourcePB: prevPB, dest512PB: buf512Prev)

                    while true {
                        if cancelToken.isCancelled { throw EnhancementError.cancelled }

                        var nextFramePair: (pb: CVPixelBuffer, pts: CMTime)?
                        autoreleasepool {
                            if let nextSample = videoReaderOutput.copyNextSampleBuffer(),
                               let pb = CMSampleBufferGetImageBuffer(nextSample) {
                                let pts = CMSampleBufferGetPresentationTimeStamp(nextSample)
                                nextFramePair = (pb, pts)
                            }
                        }

                        guard let curr = nextFramePair else {
                            break
                        }

                        let currPB = curr.pb
                        let currPTS = curr.pts

                        let prev60k = CMTimeConvertScale(prevPTS, timescale: Self.workingTimescale, method: .roundHalfAwayFromZero)
                        let curr60k = CMTimeConvertScale(currPTS, timescale: Self.workingTimescale, method: .roundHalfAwayFromZero)
                        let deltaTicks = curr60k.value - prev60k.value

                        // Skip corrupt non-advancing source timestamps gracefully
                        if deltaTicks <= 0 {
                            continue
                        }

                        // Sub-frame k = 0: Emit original frame `prevPB`
                        try emitDirectOrUpscaledFrame8Bit(sourcePB: prevPB, pts: prev60k)

                        // Downsample `currPB` once to 512x512 for all intermediate timesteps in this pair
                        try downsampleTo512From8Bit(sourcePB: currPB, dest512PB: buf512Curr)
                        let isHardSceneCut = RifeCoreMLRunner.isSceneCut(buf0: buf512Prev, buf1: buf512Curr)

                        // Sub-frames k = 1 ..< rifeMult
                        for k in 1..<rifeMult {
                            if cancelToken.isCancelled { throw EnhancementError.cancelled }

                            let offsetTicks = Int64((Double(deltaTicks) * Double(k) / Double(rifeMult)).rounded())
                            let subPTS = CMTime(value: prev60k.value + offsetTicks, timescale: Self.workingTimescale)
                            if subPTS.value <= prev60k.value || subPTS.value >= curr60k.value {
                                continue
                            }

                            let t = Float(k) / Float(rifeMult)

                            if isHardSceneCut {
                                let chosenPB = (t < 0.5) ? prevPB : currPB
                                try emitDirectOrUpscaledFrame8Bit(sourcePB: chosenPB, pts: subPTS)
                            } else {
                                try autoreleasepool {
                                    let (flowBuf, flowLayout) = try runner.predictFlow(
                                        img0Buffer: buf512Prev,
                                        img1Buffer: buf512Curr,
                                        timestep: t
                                    )

                                    let outPB = try allocateOutputPixelBuffer()
                                    let prevWrapped = try metalCtx.makeTexture(from: prevPB)
                                    let currWrapped = try metalCtx.makeTexture(from: currPB)
                                    let outWrapped = try metalCtx.makeTexture(from: outPB)

                                    guard let cmdBuf = metalCtx.commandQueue.makeCommandBuffer() else {
                                        throw EnhancementError.metalUnavailable
                                    }

                                    if runFsr, let nativeWarpTex = warpedNativeTex {
                                        // Step 1: Full-resolution RIFE backward warp & blend at native resolution
                                        metalCtx.encodeRifeWarpBlend(
                                            commandBuffer: cmdBuf,
                                            frame0: prevWrapped.texture,
                                            frame1: currWrapped.texture,
                                            flowMaskBuffer: flowBuf,
                                            layout: flowLayout,
                                            destination: nativeWarpTex
                                        )
                                        // Step 2: Selected Super-Resolution (AMD FSR 1.0 or Apple MetalFX) on interpolated frame
                                        try encodeSelectedUpscaler(
                                            commandBuffer: cmdBuf,
                                            source: nativeWarpTex,
                                            destination: outWrapped.texture,
                                            fromRifeIntermediate: true
                                        )
                                    } else {
                                        // RIFE-only: warp & blend directly into output CVPixelBuffer
                                        metalCtx.encodeRifeWarpBlend(
                                            commandBuffer: cmdBuf,
                                            frame0: prevWrapped.texture,
                                            frame1: currWrapped.texture,
                                            flowMaskBuffer: flowBuf,
                                            layout: flowLayout,
                                            destination: outWrapped.texture
                                        )
                                    }

                                    cmdBuf.commit()
                                    cmdBuf.waitUntilCompleted()
                                    _ = (prevWrapped.cvTexture, currWrapped.cvTexture, outWrapped.cvTexture)
                                    metalCtx.flushTextureCache()

                                    try appendFrame(outPB, desiredPTS: subPTS)
                                }
                            }
                        }

                        // Advance sliding window & ping-pong 512x512 buffers
                        prevPB = currPB
                        prevPTS = currPTS
                        swap(&buf512Prev, &buf512Curr)
                    }

                    // Emit the final source frame
                    if !cancelToken.isCancelled {
                        try emitDirectOrUpscaledFrame8Bit(sourcePB: prevPB, pts: prevPTS)
                    }
                    rifeBuf0 = buf512Prev
                    rifeBuf1 = buf512Curr
                }
            }
        } catch {
            pipelineError = error
        }

        // Release intermediate references promptly
        _ = (rifeBuf0, rifeBuf1)

        if let err = pipelineError {
            cancelToken.cancel()
            audioQueue.sync {
                if let aWriterIn = audioWriterInput {
                    completeAudioIfNeeded(aWriterIn, markInput: false)
                }
                assetReader.cancelReading()
                assetWriter.cancelWriting()
            }
            try? FileManager.default.removeItem(at: outputURL)
            throw err
        }

        if assetReader.status == .failed {
            let msg = assetReader.error?.localizedDescription ?? "視訊讀取中斷"
            cancelToken.cancel()
            audioQueue.sync {
                if let aWriterIn = audioWriterInput {
                    completeAudioIfNeeded(aWriterIn, markInput: false)
                }
                assetWriter.cancelWriting()
            }
            try? FileManager.default.removeItem(at: outputURL)
            throw EnhancementError.readerSetupFailed(msg)
        }

        videoWriterInput.markAsFinished()
        audioGroup.wait()

        let finishSema = DispatchSemaphore(value: 0)
        assetWriter.finishWriting {
            finishSema.signal()
        }
        finishSema.wait()

        guard assetWriter.status == .completed else {
            let msg = assetWriter.error?.localizedDescription ?? "封裝 MP4 失敗"
            try? FileManager.default.removeItem(at: outputURL)
            throw EnhancementError.encodingFailed(msg)
        }

        let totalElapsed = max(0.01, CFAbsoluteTimeGetCurrent() - startTime)
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? 0
        let dispOut = options.outputDisplayDimensions(
            displayWidth: metadata.displayWidth,
            displayHeight: metadata.displayHeight
        )

        onProgress(
            ProcessingProgress(
                fractionCompleted: 1.0,
                processedOutputFrames: writtenFrames,
                estimatedTotalOutputFrames: writtenFrames,
                currentProcessingFPS: Double(writtenFrames) / totalElapsed,
                stageDescription: "處理完成"
            )
        )

        let actualBitrateMbps: Double
        if fileSize > 0 && metadata.durationSeconds > 0 {
            actualBitrateMbps = (Double(fileSize) * 8.0 / metadata.durationSeconds) / 1_000_000.0
        } else {
            actualBitrateMbps = Double(targetBitrate) / 1_000_000.0
        }

        return EnhancementResult(
            outputURL: outputURL,
            outputDisplayWidth: dispOut.width,
            outputDisplayHeight: dispOut.height,
            outputFPS: outFPS,
            outputBitDepth: use10Bit ? 10 : 8,
            outputColorLabel: options.activeColorPipelineLabel(for: metadata),
            outputBitrateMbps: actualBitrateMbps,
            totalFramesWritten: writtenFrames,
            elapsedSeconds: totalElapsed,
            fileSizeBytes: fileSize
        )
    }
}
