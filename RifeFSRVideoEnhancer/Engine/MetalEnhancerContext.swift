import CoreVideo
import Foundation
import Metal
import MetalFX

/// Matches `FsrEasuUniforms` in `VideoEnhancerShaders.metal`
struct FsrEasuUniforms {
    var con0_x: Float
    var con0_y: Float
    var con0_z: Float
    var con0_w: Float
}

/// Matches `RifeFlowBufferLayout` in `VideoEnhancerShaders.metal`
struct RifeFlowBufferLayout {
    var flowWidth: UInt32
    var flowHeight: UInt32
    var strideC: UInt32
    var strideY: UInt32
    var strideX: UInt32
    var isFloat16: UInt32
}

final class MetalEnhancerContext {
    static var isMetalFXSupportedOnDevice: Bool {
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXSpatialScalerDescriptor.supportsDevice(dev)
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache

    let resizePipeline: MTLComputePipelineState
    let rifeWarpBlendPipeline: MTLComputePipelineState
    let fsrEasuPipeline: MTLComputePipelineState
    let fsrRcasPipeline: MTLComputePipelineState

    /// Default balanced RCAS sharpness in stops (0.0 = sharpest, 0.25 = recommended clean video default)
    private let defaultRcasSharpnessStops: Float = 0.25

    init() throws {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            throw EnhancementError.metalUnavailable
        }
        self.device = dev
        self.commandQueue = queue

        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        guard status == kCVReturnSuccess, let unwrappedCache = cache else {
            throw EnhancementError.metalUnavailable
        }
        self.textureCache = unwrappedCache

        guard let library = dev.makeDefaultLibrary() else {
            throw EnhancementError.metalShaderMissing("default.metallib")
        }

        func buildPipeline(_ fnName: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: fnName) else {
                throw EnhancementError.metalShaderMissing(fnName)
            }
            return try dev.makeComputePipelineState(function: fn)
        }

        self.resizePipeline = try buildPipeline("resizeBilinearKernel")
        self.rifeWarpBlendPipeline = try buildPipeline("rifeWarpBlendKernel")
        self.fsrEasuPipeline = try buildPipeline("fsr1EasuKernel")
        self.fsrRcasPipeline = try buildPipeline("fsr1RcasKernel")
    }

    func flushTextureCache() {
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    /// Creates a zero-copy `MTLTexture` view backed directly by an IOSurface `CVPixelBuffer`
    /// with `.shaderRead`, `.shaderWrite`, and `.renderTarget` usage so both Compute Shaders (FSR 1.0)
    /// and Render-Pass Spatial Scalers (Apple MetalFX) can read/write directly.
    func makeTexture(from pixelBuffer: CVPixelBuffer) throws -> (cvTexture: CVMetalTexture, texture: MTLTexture) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        let usageFlags = MTLTextureUsage([.shaderRead, .shaderWrite, .renderTarget]).rawValue
        let texAttrs: [String: Any] = [
            kCVMetalTextureUsage as String: usageFlags
        ]

        var cvTexOut: CVMetalTexture?
        var status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            texAttrs as CFDictionary,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTexOut
        )

        if status != kCVReturnSuccess || cvTexOut == nil {
            status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                textureCache,
                pixelBuffer,
                nil,
                .bgra8Unorm,
                width,
                height,
                0,
                &cvTexOut
            )
        }

        guard status == kCVReturnSuccess,
              let cvTex = cvTexOut,
              let mtlTex = CVMetalTextureGetTexture(cvTex) else {
            throw EnhancementError.pixelBufferAllocationFailed
        }
        return (cvTex, mtlTex)
    }

    /// Allocates a GPU-private intermediate texture (zero CPU RAM footprint) supporting both Compute & RenderTarget usage.
    func makePrivateTexture(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat = .rgba16Float
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw EnhancementError.pixelBufferAllocationFailed
        }
        return tex
    }

    /// Creates an Apple native `MTLFXSpatialScaler` instance for the specified input/output formats and dimensions.
    func makeMetalFXSpatialScaler(
        inputWidth: Int,
        inputHeight: Int,
        inputFormat: MTLPixelFormat,
        outputWidth: Int,
        outputHeight: Int,
        outputFormat: MTLPixelFormat = .bgra8Unorm
    ) -> MTLFXSpatialScaler? {
        guard MTLFXSpatialScalerDescriptor.supportsDevice(device) else {
            return nil
        }
        let desc = MTLFXSpatialScalerDescriptor()
        desc.inputWidth = inputWidth
        desc.inputHeight = inputHeight
        desc.colorTextureFormat = inputFormat
        desc.outputWidth = outputWidth
        desc.outputHeight = outputHeight
        desc.outputTextureFormat = outputFormat
        desc.colorProcessingMode = .perceptual
        return desc.makeSpatialScaler(device: device)
    }

    /// Allocates an IOSurface-backed `kCVPixelFormatType_32BGRA` pixel buffer shared zero-copy between Metal and Core ML.
    func makeIOSurfacePixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pbOut
        )
        guard status == kCVReturnSuccess, let pb = pbOut else {
            throw EnhancementError.pixelBufferAllocationFailed
        }
        return pb
    }

    // MARK: - Compute & MetalFX Pass Encoders

    func encodeResize(
        commandBuffer: MTLCommandBuffer,
        source: MTLTexture,
        destination: MTLTexture
    ) {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        encoder.setComputePipelineState(resizePipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        dispatch2D(encoder: encoder, pipeline: resizePipeline, width: destination.width, height: destination.height)
        encoder.endEncoding()
    }

    func encodeRifeWarpBlend(
        commandBuffer: MTLCommandBuffer,
        frame0: MTLTexture,
        frame1: MTLTexture,
        flowMaskBuffer: MTLBuffer,
        layout: RifeFlowBufferLayout,
        destination: MTLTexture
    ) {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        var layoutCopy = layout
        encoder.setComputePipelineState(rifeWarpBlendPipeline)
        encoder.setTexture(frame0, index: 0)
        encoder.setTexture(frame1, index: 1)
        encoder.setTexture(destination, index: 2)
        encoder.setBuffer(flowMaskBuffer, offset: 0, index: 0)
        encoder.setBytes(&layoutCopy, length: MemoryLayout<RifeFlowBufferLayout>.stride, index: 1)
        dispatch2D(encoder: encoder, pipeline: rifeWarpBlendPipeline, width: destination.width, height: destination.height)
        encoder.endEncoding()
    }

    func encodeFsr1Upscale(
        commandBuffer: MTLCommandBuffer,
        source: MTLTexture,
        easuScratch: MTLTexture,
        destination: MTLTexture
    ) {
        let inW = Float(source.width)
        let inH = Float(source.height)
        let outW = Float(destination.width)
        let outH = Float(destination.height)

        var easuParams = FsrEasuUniforms(
            con0_x: inW / outW,
            con0_y: inH / outH,
            con0_z: 0.5 * (inW / outW) - 0.5,
            con0_w: 0.5 * (inH / outH) - 0.5
        )

        // Pass 1: AMD FSR 1.0 EASU (Edge Adaptive Spatial Upsampling)
        if let easuEncoder = commandBuffer.makeComputeCommandEncoder() {
            easuEncoder.setComputePipelineState(fsrEasuPipeline)
            easuEncoder.setTexture(source, index: 0)
            easuEncoder.setTexture(easuScratch, index: 1)
            easuEncoder.setBytes(&easuParams, length: MemoryLayout<FsrEasuUniforms>.stride, index: 0)
            dispatch2D(encoder: easuEncoder, pipeline: fsrEasuPipeline, width: easuScratch.width, height: easuScratch.height)
            easuEncoder.endEncoding()
        }

        // Pass 2: AMD FSR 1.0 RCAS (Robust Contrast Adaptive Sharpening with Denoise)
        var sharpnessLinear: Float = exp2(-defaultRcasSharpnessStops)
        if let rcasEncoder = commandBuffer.makeComputeCommandEncoder() {
            rcasEncoder.setComputePipelineState(fsrRcasPipeline)
            rcasEncoder.setTexture(easuScratch, index: 0)
            rcasEncoder.setTexture(destination, index: 1)
            rcasEncoder.setBytes(&sharpnessLinear, length: MemoryLayout<Float>.stride, index: 0)
            dispatch2D(encoder: rcasEncoder, pipeline: fsrRcasPipeline, width: destination.width, height: destination.height)
            rcasEncoder.endEncoding()
        }
    }

    func encodeMetalFXUpscale(
        commandBuffer: MTLCommandBuffer,
        scaler: MTLFXSpatialScaler,
        source: MTLTexture,
        destination: MTLTexture
    ) {
        scaler.colorTexture = source
        scaler.inputContentWidth = source.width
        scaler.inputContentHeight = source.height
        scaler.outputTexture = destination
        scaler.encode(commandBuffer: commandBuffer)
    }

    private func dispatch2D(
        encoder: MTLComputeCommandEncoder,
        pipeline: MTLComputePipelineState,
        width: Int,
        height: Int
    ) {
        let threadW = min(16, max(1, pipeline.threadExecutionWidth))
        let threadH = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / threadW))
        let threadsPerGroup = MTLSize(width: threadW, height: threadH, depth: 1)
        let groupCount = MTLSize(
            width: (width + threadW - 1) / threadW,
            height: (height + threadH - 1) / threadH,
            depth: 1
        )
        encoder.dispatchThreadgroups(groupCount, threadsPerThreadgroup: threadsPerGroup)
    }
}
