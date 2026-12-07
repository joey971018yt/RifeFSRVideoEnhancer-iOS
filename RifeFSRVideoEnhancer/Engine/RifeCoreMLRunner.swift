import CoreML
import CoreVideo
import Foundation
import Metal

final class RifeCoreMLRunner {
    static let gridSize: Int = 512

    private let model: MLModel
    private let device: MTLDevice
    private let timestepArray: MLMultiArray
    private var reusableFlowBuffer: MTLBuffer?

    init(device: MTLDevice) throws {
        self.device = device
        self.timestepArray = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float32)

        let compiledURL: URL
        if let precompiled = Bundle.main.url(forResource: "RifeFlowNet", withExtension: "mlmodelc") {
            compiledURL = precompiled
        } else if let packageURL = Bundle.main.url(forResource: "RifeFlowNet", withExtension: "mlpackage") {
            compiledURL = try MLModel.compileModel(at: packageURL)
        } else {
            throw EnhancementError.coreMLModelMissing
        }

        let allConfig = MLModelConfiguration()
        allConfig.computeUnits = .all
        if let loaded = try? MLModel(contentsOf: compiledURL, configuration: allConfig) {
            self.model = loaded
        } else {
            let fallbackConfig = MLModelConfiguration()
            fallbackConfig.computeUnits = .cpuAndGPU
            self.model = try MLModel(contentsOf: compiledURL, configuration: fallbackConfig)
        }
    }

    /// Runs RIFE v4.7 optical flow + occlusion mask inference for `timestep` in `(0, 1)`
    /// and copies the strided output tensor into a shared `MTLBuffer` ready for full-res Metal backward warping.
    func predictFlow(
        img0Buffer: CVPixelBuffer,
        img1Buffer: CVPixelBuffer,
        timestep: Float
    ) throws -> (buffer: MTLBuffer, layout: RifeFlowBufferLayout) {
        timestepArray[0] = NSNumber(value: timestep)

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "img0": MLFeatureValue(pixelBuffer: img0Buffer),
            "img1": MLFeatureValue(pixelBuffer: img1Buffer),
            "timestep": MLFeatureValue(multiArray: timestepArray)
        ])

        let prediction = try model.prediction(from: provider)
        guard let flowMask = prediction.featureValue(for: "flow_mask")?.multiArrayValue else {
            throw EnhancementError.encodingFailed("RIFE Core ML 未回傳 flow_mask 張量")
        }

        let strides = flowMask.strides
        guard strides.count >= 4 else {
            throw EnhancementError.encodingFailed("RIFE flow_mask 維度異常：\(flowMask.shape)")
        }

        let layout = RifeFlowBufferLayout(
            flowWidth: UInt32(Self.gridSize),
            flowHeight: UInt32(Self.gridSize),
            strideC: UInt32(max(1, strides[1].intValue)),
            strideY: UInt32(max(1, strides[2].intValue)),
            strideX: UInt32(max(1, strides[3].intValue)),
            isFloat16: (flowMask.dataType == .float16) ? 1 : 0
        )

        let outBuffer: MTLBuffer = try flowMask.withUnsafeBytes { rawBytes in
            let byteCount = max(16, rawBytes.count)
            let targetBuf: MTLBuffer
            if let existing = self.reusableFlowBuffer, existing.length >= byteCount {
                targetBuf = existing
            } else {
                let allocSize = max(byteCount, 5 * Self.gridSize * Self.gridSize * MemoryLayout<Float>.stride)
                guard let created = self.device.makeBuffer(length: allocSize, options: .storageModeShared) else {
                    throw EnhancementError.pixelBufferAllocationFailed
                }
                self.reusableFlowBuffer = created
                targetBuf = created
            }

            if let srcBase = rawBytes.baseAddress, rawBytes.count > 0 {
                memcpy(targetBuf.contents(), srcBase, rawBytes.count)
            }
            return targetBuf
        }

        return (outBuffer, layout)
    }

    /// Fast 32x32 grid scene-cut detector on the two 512x512 BGRA buffers (~2 microseconds on CPU).
    /// Prevents optical-flow morphing artifacts across hard camera cuts.
    static func isSceneCut(
        buf0: CVPixelBuffer,
        buf1: CVPixelBuffer,
        threshold: Float = 0.30
    ) -> Bool {
        CVPixelBufferLockBaseAddress(buf0, .readOnly)
        CVPixelBufferLockBaseAddress(buf1, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(buf1, .readOnly)
            CVPixelBufferUnlockBaseAddress(buf0, .readOnly)
        }

        guard let base0 = CVPixelBufferGetBaseAddress(buf0),
              let base1 = CVPixelBufferGetBaseAddress(buf1) else {
            return false
        }

        let width = min(CVPixelBufferGetWidth(buf0), CVPixelBufferGetWidth(buf1))
        let height = min(CVPixelBufferGetHeight(buf0), CVPixelBufferGetHeight(buf1))
        let bpr0 = CVPixelBufferGetBytesPerRow(buf0)
        let bpr1 = CVPixelBufferGetBytesPerRow(buf1)
        let ptr0 = base0.assumingMemoryBound(to: UInt8.self)
        let ptr1 = base1.assumingMemoryBound(to: UInt8.self)

        let step = 16
        var diffAccum: Int = 0
        var sampleCount: Int = 0

        var y = 8
        while y < height {
            let row0 = ptr0 + y * bpr0
            let row1 = ptr1 + y * bpr1
            var x = 8
            while x < width {
                let off = x * 4
                let db = abs(Int(row0[off]) - Int(row1[off]))
                let dg = abs(Int(row0[off + 1]) - Int(row1[off + 1]))
                let dr = abs(Int(row0[off + 2]) - Int(row1[off + 2]))
                diffAccum += (dr + dg + db)
                sampleCount += 1
                x += step
            }
            y += step
        }

        guard sampleCount > 0 else { return false }
        let normalizedDiff = Float(diffAccum) / Float(sampleCount * 3 * 255)
        return normalizedDiff > threshold
    }
}
