import Foundation
@preconcurrency import Metal
@preconcurrency import CoreImage
@preconcurrency import CoreVideo

public struct AGCapturedRAWFrame: Sendable {
    public let frameIndex: Int
    public let dngData: Data
    public let isGenuineBayerDNG: Bool
    public let bayerPixelBufferBox: AGUncheckedSendableBox<CVPixelBuffer>?
    public let exposureDurationSeconds: Double
    public let iso: Float
    public let exposureBiasEV: Float
    public let pixelFormat: OSType
    public let motionStamp: AGMotionStamp
    public let timestampSeconds: Double

    public init(
        frameIndex: Int,
        dngData: Data,
        isGenuineBayerDNG: Bool = true,
        bayerPixelBuffer: CVPixelBuffer? = nil,
        exposureDurationSeconds: Double,
        iso: Float,
        exposureBiasEV: Float,
        pixelFormat: OSType,
        motionStamp: AGMotionStamp,
        timestampSeconds: Double
    ) {
        self.frameIndex = frameIndex
        self.dngData = dngData
        self.isGenuineBayerDNG = isGenuineBayerDNG
        self.bayerPixelBufferBox = bayerPixelBuffer.map { AGUncheckedSendableBox($0) }
        self.exposureDurationSeconds = exposureDurationSeconds
        self.iso = iso
        self.exposureBiasEV = exposureBiasEV
        self.pixelFormat = pixelFormat
        self.motionStamp = motionStamp
        self.timestampSeconds = timestampSeconds
    }

    public var bayerPixelBuffer: CVPixelBuffer? {
        bayerPixelBufferBox?.value
    }
}

public struct AGFusionResult: @unchecked Sendable {
    public let mergedLinearTexture: MTLTexture
    public let referenceFrameIndex: Int
    public let mergedFrameCount: Int
    public let pipelinePath: AGFusionPipelinePath
    public let frameTelemetry: [AGFrameExposureInfo]
}

public final class AGHDRFusionEngine: @unchecked Sendable {
    private let renderer: AGMetalRenderer
    private let rawEngine: AGRAWEngine

    private struct TileAlignParams {
        var tileSize: UInt32
        var searchRadius: UInt32
        var priorShiftX: Float
        var priorShiftY: Float
        var gridWidth: UInt32
        var gridHeight: UInt32
        var prevScaleFactor: Float
        var pad0: UInt32 = 0
    }

    private struct TemporalMergeParams {
        var tileSize: UInt32
        var gridWidth: UInt32
        var gridHeight: UInt32
        var exposureScale: Float
        var noiseVarianceBase: Float
        var noiseVarianceSlope: Float
        var ghostSensitivity: Float
        var frameWeightBase: Float
    }

    private struct ExposureFuseParams {
        var exposureRatio: Float
        var highlightThreshold: Float
        var shadowThreshold: Float
        var ghostThreshold: Float
    }

    public init(renderer: AGMetalRenderer = .shared, rawEngine: AGRAWEngine = AGRAWEngine()) {
        self.renderer = renderer
        self.rawEngine = rawEngine
    }

    public func selectReferenceFrameIndex(
        frames: [AGCapturedRAWFrame],
        preferNeutralEV: Bool
    ) -> (index: Int, scores: [Double]) {
        guard !frames.isEmpty else { return (0, []) }
        var scores: [Double] = []
        var bestIdx = 0
        var bestScore = -Double.infinity

        for (i, frame) in frames.enumerated() {
            let stabilityScore = 1.0 / (0.05 + frame.motionStamp.angularVelocityRadPerSec * 12.0)
            let evPenalty = preferNeutralEV ? abs(Double(frame.exposureBiasEV)) * 2.5 : 0.0
            let centerPrior = 1.0 - abs(Double(i) - Double(frames.count - 1) * 0.5) * 0.08
            let total = stabilityScore * centerPrior - evPenalty
            scores.append(total)
            if total > bestScore {
                bestScore = total
                bestIdx = i
            }
        }
        return (bestIdx, scores)
    }

    public func fuseRAWBurst(
        frames: [AGCapturedRAWFrame],
        isHDREnhanced: Bool,
        thermalState: ProcessInfo.ThermalState,
        ghostSensitivity: Float = 1.15,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws -> AGFusionResult {
        guard !frames.isEmpty else {
            throw AGRAWError.invalidDNGData
        }

        let (refIdx, sharpnessScores) = selectReferenceFrameIndex(frames: frames, preferNeutralEV: isHDREnhanced)
        let refFrame = frames[refIdx]
        let maxDim = renderer.adaptiveMaxFusionDimension(thermalState: thermalState, requestedFrames: frames.count)

        let canUseDirectBayerPlanes: Bool = {
            guard refFrame.isGenuineBayerDNG, let refPB = refFrame.bayerPixelBuffer else { return false }
            let refW = CVPixelBufferGetWidth(refPB)
            let refH = CVPixelBufferGetHeight(refPB)
            return frames.allSatisfy { f in
                guard f.isGenuineBayerDNG, let pb = f.bayerPixelBuffer else { return false }
                let fmt = CVPixelBufferGetPixelFormatType(pb)
                return AGRAWEngine.isValidBayerRAWFormat(fmt) &&
                       CVPixelBufferGetWidth(pb) == refW &&
                       CVPixelBufferGetHeight(pb) == refH &&
                       CVPixelBufferGetBytesPerRow(pb) >= refW * 2
            }
        }()

        let pipelinePath: AGFusionPipelinePath
        let refTex: MTLTexture
        let refInfo = rawEngine.inspectDNG(refFrame.dngData)

        if canUseDirectBayerPlanes, let refPB = refFrame.bayerPixelBuffer {
            pipelinePath = .bayerRawDomain
            refTex = try uploadBayerPixelBufferAs4Plane(refPB, info: refInfo)
        } else {
            pipelinePath = .linearRGBA16FloatFallback
            refTex = try decodeFrameToLinearTexture(refFrame, maxDimension: maxDim)
        }

        if frames.count == 1 {
            let t = AGFrameExposureInfo(
                frameIndex: refFrame.frameIndex,
                filename: refFrame.isGenuineBayerDNG ? String(format: "frame_%02d.dng", refFrame.frameIndex) : "linear_frame_00",
                exposureDurationSeconds: refFrame.exposureDurationSeconds,
                iso: refFrame.iso,
                exposureBiasEV: refFrame.exposureBiasEV,
                pixelFormatFourCC: agFourCCString(refFrame.pixelFormat),
                width: refInfo.width > 0 ? refInfo.width : refTex.width,
                height: refInfo.height > 0 ? refInfo.height : refTex.height,
                sharpnessScore: sharpnessScores.first ?? 1.0,
                gyroAngularVelocityRadPerSec: refFrame.motionStamp.angularVelocityRadPerSec,
                includedInMerge: true,
                timestampSeconds: refFrame.timestampSeconds
            )
            return AGFusionResult(
                mergedLinearTexture: refTex,
                referenceFrameIndex: 0,
                mergedFrameCount: 1,
                pipelinePath: pipelinePath,
                frameTelemetry: [t]
            )
        }

        onProgress?("Building luminance alignment pyramid")
        let refPyramid = try buildLumaPyramid(from: refTex)

        var accumColorA = try makeInitializedAccumulatorColor(from: refTex)
        var accumColorB = try renderer.makeTexture(width: refTex.width, height: refTex.height, pixelFormat: .rgba16Float)
        var accumWeightA = try makeInitializedAccumulatorWeight(width: refTex.width, height: refTex.height, initialWeight: 1.0)
        var accumWeightB = try renderer.makeTexture(width: refTex.width, height: refTex.height, pixelFormat: .r32Float)

        let refExposureProduct = max(1e-7, refFrame.exposureDurationSeconds * Double(refFrame.iso))
        let focalPx = Float(max(refTex.width, refTex.height)) * 0.85

        var telemetry: [AGFrameExposureInfo] = []
        var mergedCount = 1

        for (idx, frame) in frames.enumerated() {
            let info = rawEngine.inspectDNG(frame.dngData)
            let fname = frame.isGenuineBayerDNG ? String(format: "frame_%02d.dng", frame.frameIndex) : String(format: "linear_frame_%02d", frame.frameIndex)
            if idx == refIdx {
                telemetry.append(AGFrameExposureInfo(
                    frameIndex: frame.frameIndex,
                    filename: fname,
                    exposureDurationSeconds: frame.exposureDurationSeconds,
                    iso: frame.iso,
                    exposureBiasEV: frame.exposureBiasEV,
                    pixelFormatFourCC: agFourCCString(frame.pixelFormat),
                    width: info.width > 0 ? info.width : refTex.width,
                    height: info.height > 0 ? info.height : refTex.height,
                    sharpnessScore: sharpnessScores[idx],
                    gyroAngularVelocityRadPerSec: frame.motionStamp.angularVelocityRadPerSec,
                    alignmentShiftX: 0,
                    alignmentShiftY: 0,
                    ghostRejectedFraction: 0,
                    includedInMerge: true,
                    timestampSeconds: frame.timestampSeconds
                ))
                continue
            }

            onProgress?("Aligning & merging frame \(idx + 1) of \(frames.count)")

            let altTex: MTLTexture
            if pipelinePath == .bayerRawDomain, let pb = frame.bayerPixelBuffer {
                altTex = try uploadBayerPixelBufferAs4Plane(pb, info: info)
            } else {
                altTex = try decodeFrameToLinearTexture(frame, maxDimension: maxDim)
            }

            guard altTex.width == refTex.width && altTex.height == refTex.height else {
                telemetry.append(AGFrameExposureInfo(
                    frameIndex: frame.frameIndex,
                    filename: fname,
                    exposureDurationSeconds: frame.exposureDurationSeconds,
                    iso: frame.iso,
                    exposureBiasEV: frame.exposureBiasEV,
                    pixelFormatFourCC: agFourCCString(frame.pixelFormat),
                    width: altTex.width,
                    height: altTex.height,
                    sharpnessScore: sharpnessScores[idx],
                    gyroAngularVelocityRadPerSec: frame.motionStamp.angularVelocityRadPerSec,
                    includedInMerge: false,
                    timestampSeconds: frame.timestampSeconds
                ))
                continue
            }

            let gyroPrior = AGMotionAnalyzer.estimatedPixelShiftPrior(
                reference: refFrame.motionStamp,
                frame: frame.motionStamp,
                focalLengthPixels: focalPx
            )

            let altPyramid = try buildLumaPyramid(from: altTex)
            let alignmentTex = try computeCoarseToFineAlignment(
                refPyramid: refPyramid,
                altPyramid: altPyramid,
                gyroPrior: gyroPrior
            )

            let frameExposureProduct = max(1e-7, frame.exposureDurationSeconds * Double(frame.iso))
            let exposureRatio = Float(frameExposureProduct / refExposureProduct)
            let noiseBase = Float(0.00015 * Double(max(1.0, frame.iso / 100.0)))
            let noiseSlope = Float(0.0008 * Double(max(1.0, frame.iso / 100.0)))

            if isHDREnhanced && abs(exposureRatio - 1.0) > 0.15 {
                try encodeHDREnhancedFuse(
                    refTex: refTex,
                    bracketTex: altTex,
                    alignmentTex: alignmentTex,
                    accumColorIn: accumColorA,
                    accumWeightIn: accumWeightA,
                    accumColorOut: accumColorB,
                    accumWeightOut: accumWeightB,
                    exposureRatio: exposureRatio
                )
            } else {
                try encodeRobustTemporalMerge(
                    refTex: refTex,
                    altTex: altTex,
                    alignmentTex: alignmentTex,
                    accumColorIn: accumColorA,
                    accumWeightIn: accumWeightA,
                    accumColorOut: accumColorB,
                    accumWeightOut: accumWeightB,
                    exposureScale: 1.0 / max(0.05, exposureRatio),
                    noiseBase: noiseBase,
                    noiseSlope: noiseSlope,
                    ghostSensitivity: ghostSensitivity
                )
            }

            swap(&accumColorA, &accumColorB)
            swap(&accumWeightA, &accumWeightB)
            mergedCount += 1

            let centerShift = sampleCenterAlignment(alignmentTex)
            telemetry.append(AGFrameExposureInfo(
                frameIndex: frame.frameIndex,
                filename: fname,
                exposureDurationSeconds: frame.exposureDurationSeconds,
                iso: frame.iso,
                exposureBiasEV: frame.exposureBiasEV,
                pixelFormatFourCC: agFourCCString(frame.pixelFormat),
                width: altTex.width,
                height: altTex.height,
                sharpnessScore: sharpnessScores[idx],
                gyroAngularVelocityRadPerSec: frame.motionStamp.angularVelocityRadPerSec,
                alignmentShiftX: centerShift.x,
                alignmentShiftY: centerShift.y,
                ghostRejectedFraction: min(1.0, max(0.0, centerShift.z * 2.0)),
                includedInMerge: true,
                timestampSeconds: frame.timestampSeconds
            ))
        }

        let normalizedTex = try normalizeAccumulator(colorTex: accumColorA, weightTex: accumWeightA)
        let finalLinearTex: MTLTexture
        if pipelinePath == .bayerRawDomain {
            finalLinearTex = try reinterleaveBayer4PlaneToLinearRGB(normalizedTex, wbGains: refInfo.whiteBalanceGains)
        } else {
            finalLinearTex = normalizedTex
        }

        return AGFusionResult(
            mergedLinearTexture: finalLinearTex,
            referenceFrameIndex: refIdx,
            mergedFrameCount: mergedCount,
            pipelinePath: pipelinePath,
            frameTelemetry: telemetry
        )
    }

    public func fuseLinearTexturesForTesting(
        textures: [MTLTexture],
        ghostSensitivity: Float = 1.15
    ) throws -> MTLTexture {
        guard let refTex = textures.first else {
            throw AGMetalError.textureAllocationFailed(0, 0)
        }
        if textures.count == 1 { return refTex }

        let refPyramid = try buildLumaPyramid(from: refTex)
        var accumColorA = try makeInitializedAccumulatorColor(from: refTex)
        var accumColorB = try renderer.makeTexture(width: refTex.width, height: refTex.height, pixelFormat: .rgba16Float)
        var accumWeightA = try makeInitializedAccumulatorWeight(width: refTex.width, height: refTex.height, initialWeight: 1.0)
        var accumWeightB = try renderer.makeTexture(width: refTex.width, height: refTex.height, pixelFormat: .r32Float)

        for altTex in textures.dropFirst() {
            let altPyramid = try buildLumaPyramid(from: altTex)
            let alignmentTex = try computeCoarseToFineAlignment(
                refPyramid: refPyramid,
                altPyramid: altPyramid,
                gyroPrior: .zero
            )
            try encodeRobustTemporalMerge(
                refTex: refTex,
                altTex: altTex,
                alignmentTex: alignmentTex,
                accumColorIn: accumColorA,
                accumWeightIn: accumWeightA,
                accumColorOut: accumColorB,
                accumWeightOut: accumWeightB,
                exposureScale: 1.0,
                noiseBase: 0.0005,
                noiseSlope: 0.002,
                ghostSensitivity: ghostSensitivity
            )
            swap(&accumColorA, &accumColorB)
            swap(&accumWeightA, &accumWeightB)
        }
        return try normalizeAccumulator(colorTex: accumColorA, weightTex: accumWeightA)
    }

    private func decodeFrameToLinearTexture(_ frame: AGCapturedRAWFrame, maxDimension: Int) throws -> MTLTexture {
        if frame.isGenuineBayerDNG {
            let (developed, _) = try rawEngine.developDNGToLinearTexture(frame.dngData, maxDimension: maxDimension)
            return developed
        }
        guard let ci = CIImage(data: frame.dngData, options: [.applyOrientationProperty: true]) else {
            throw AGRAWError.developmentFailed
        }
        let maxSide = max(ci.extent.width, ci.extent.height)
        if maxSide > CGFloat(maxDimension) {
            let s = CGFloat(maxDimension) / maxSide
            let scaled = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
            return try renderer.renderCIImageToTexture(scaled, pixelFormat: .rgba16Float)
        }
        return try renderer.renderCIImageToTexture(ci, pixelFormat: .rgba16Float)
    }

    private func uploadBayerPixelBufferAs4Plane(_ pb: CVPixelBuffer, info: AGRAWInspectionResult) throws -> MTLTexture {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else {
            throw AGRAWError.metalTextureConversionFailed
        }
        return try rawEngine.extractBayer4PlaneTexture(
            bayer16BitPixels: base,
            width: CVPixelBufferGetWidth(pb),
            height: CVPixelBufferGetHeight(pb),
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            blackLevel: info.blackLevel,
            whiteLevel: info.whiteLevel,
            cfaPattern: info.cfaPatternIndex
        )
    }

    private func buildLumaPyramid(from tex: MTLTexture) throws -> [MTLTexture] {
        let downPipe = try renderer.computePipeline(named: "pyramid_luma_downsample_2x")
        var levels: [MTLTexture] = []
        var current: MTLTexture = tex

        for _ in 0..<3 {
            let nextW = max(16, current.width / 2)
            let nextH = max(16, current.height / 2)
            let nextTex = try renderer.makeTexture(width: nextW, height: nextH, pixelFormat: .r16Float)

            guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
                  let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw AGMetalError.commandEncodingFailed
            }
            enc.setComputePipelineState(downPipe)
            enc.setTexture(current, index: 0)
            enc.setTexture(nextTex, index: 1)
            renderer.dispatch2D(pipeline: downPipe, width: nextW, height: nextH, encoder: enc)
            enc.endEncoding()
            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()

            levels.append(nextTex)
            current = nextTex
        }
        return levels
    }

    private func computeCoarseToFineAlignment(
        refPyramid: [MTLTexture],
        altPyramid: [MTLTexture],
        gyroPrior: SIMD2<Float>
    ) throws -> MTLTexture {
        let alignPipe = try renderer.computePipeline(named: "tile_align_l1_subpixel")
        let tileSize: UInt32 = 16
        var prevAlignTex: MTLTexture = try renderer.makeTexture(width: 1, height: 1, pixelFormat: .rgba16Float)

        for level in stride(from: refPyramid.count - 1, through: 0, by: -1) {
            let refL = refPyramid[level]
            let altL = altPyramid[level]
            let gridW = max(1, (refL.width + Int(tileSize) - 1) / Int(tileSize))
            let gridH = max(1, (refL.height + Int(tileSize) - 1) / Int(tileSize))
            let outAlign = try renderer.makeTexture(width: gridW, height: gridH, pixelFormat: .rgba16Float)

            let scaleDiv = Float(1 << (level + 1))
            let isCoarsest = (level == refPyramid.count - 1)
            var params = TileAlignParams(
                tileSize: tileSize,
                searchRadius: isCoarsest ? 5 : 2,
                priorShiftX: isCoarsest ? (gyroPrior.x / scaleDiv) : 0,
                priorShiftY: isCoarsest ? (gyroPrior.y / scaleDiv) : 0,
                gridWidth: UInt32(gridW),
                gridHeight: UInt32(gridH),
                prevScaleFactor: isCoarsest ? 0.0 : 2.0
            )

            guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
                  let enc = cmdBuf.makeComputeCommandEncoder() else {
                throw AGMetalError.commandEncodingFailed
            }
            enc.setComputePipelineState(alignPipe)
            enc.setTexture(refL, index: 0)
            enc.setTexture(altL, index: 1)
            enc.setTexture(prevAlignTex, index: 2)
            enc.setTexture(outAlign, index: 3)
            enc.setBytes(&params, length: MemoryLayout<TileAlignParams>.stride, index: 0)
            renderer.dispatch2D(pipeline: alignPipe, width: gridW, height: gridH, encoder: enc)
            enc.endEncoding()
            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()

            prevAlignTex = outAlign
        }
        return prevAlignTex
    }

    private func makeInitializedAccumulatorColor(from refTex: MTLTexture) throws -> MTLTexture {
        let tex = try renderer.makeTexture(width: refTex.width, height: refTex.height, pixelFormat: .rgba16Float)
        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let blit = cmdBuf.makeBlitCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }
        blit.copy(from: refTex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: refTex.width, height: refTex.height, depth: 1),
                  to: tex, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return tex
    }

    private func makeInitializedAccumulatorWeight(width: Int, height: Int, initialWeight: Float) throws -> MTLTexture {
        let tex = try renderer.makeTexture(width: width, height: height, pixelFormat: .r32Float)
        let row = [Float](repeating: initialWeight, count: width)
        row.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            let rowBytes = width * MemoryLayout<Float>.stride
            for y in 0..<height {
                tex.replace(region: MTLRegionMake2D(0, y, width, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: rowBytes)
            }
        }
        return tex
    }

    private func encodeRobustTemporalMerge(
        refTex: MTLTexture,
        altTex: MTLTexture,
        alignmentTex: MTLTexture,
        accumColorIn: MTLTexture,
        accumWeightIn: MTLTexture,
        accumColorOut: MTLTexture,
        accumWeightOut: MTLTexture,
        exposureScale: Float,
        noiseBase: Float,
        noiseSlope: Float,
        ghostSensitivity: Float
    ) throws {
        let pipe = try renderer.computePipeline(named: "hdr_robust_temporal_merge")
        var params = TemporalMergeParams(
            tileSize: 32,
            gridWidth: UInt32(alignmentTex.width),
            gridHeight: UInt32(alignmentTex.height),
            exposureScale: exposureScale,
            noiseVarianceBase: noiseBase,
            noiseVarianceSlope: noiseSlope,
            ghostSensitivity: ghostSensitivity,
            frameWeightBase: 1.0
        )

        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }
        enc.setComputePipelineState(pipe)
        enc.setTexture(refTex, index: 0)
        enc.setTexture(altTex, index: 1)
        enc.setTexture(alignmentTex, index: 2)
        enc.setTexture(accumColorIn, index: 3)
        enc.setTexture(accumWeightIn, index: 4)
        enc.setTexture(accumColorOut, index: 5)
        enc.setTexture(accumWeightOut, index: 6)
        enc.setBytes(&params, length: MemoryLayout<TemporalMergeParams>.stride, index: 0)
        renderer.dispatch2D(pipeline: pipe, width: refTex.width, height: refTex.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
    }

    private func encodeHDREnhancedFuse(
        refTex: MTLTexture,
        bracketTex: MTLTexture,
        alignmentTex: MTLTexture,
        accumColorIn: MTLTexture,
        accumWeightIn: MTLTexture,
        accumColorOut: MTLTexture,
        accumWeightOut: MTLTexture,
        exposureRatio: Float
    ) throws {
        let pipe = try renderer.computePipeline(named: "hdr_enhanced_radiance_fuse")
        var params = ExposureFuseParams(
            exposureRatio: exposureRatio,
            highlightThreshold: 0.82,
            shadowThreshold: 0.08,
            ghostThreshold: 0.45
        )
        var tileSize: UInt32 = 32

        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }
        enc.setComputePipelineState(pipe)
        enc.setTexture(refTex, index: 0)
        enc.setTexture(bracketTex, index: 1)
        enc.setTexture(alignmentTex, index: 2)
        enc.setTexture(accumColorIn, index: 3)
        enc.setTexture(accumWeightIn, index: 4)
        enc.setTexture(accumColorOut, index: 5)
        enc.setTexture(accumWeightOut, index: 6)
        enc.setBytes(&params, length: MemoryLayout<ExposureFuseParams>.stride, index: 0)
        enc.setBytes(&tileSize, length: MemoryLayout<UInt32>.stride, index: 1)
        renderer.dispatch2D(pipeline: pipe, width: refTex.width, height: refTex.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
    }

    private func normalizeAccumulator(colorTex: MTLTexture, weightTex: MTLTexture) throws -> MTLTexture {
        let pipe = try renderer.computePipeline(named: "normalize_accumulator")
        let outTex = try renderer.makeTexture(width: colorTex.width, height: colorTex.height, pixelFormat: .rgba16Float)

        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }
        enc.setComputePipelineState(pipe)
        enc.setTexture(colorTex, index: 0)
        enc.setTexture(weightTex, index: 1)
        enc.setTexture(outTex, index: 2)
        renderer.dispatch2D(pipeline: pipe, width: outTex.width, height: outTex.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return outTex
    }

    private func reinterleaveBayer4PlaneToLinearRGB(_ bayer4Plane: MTLTexture, wbGains: SIMD3<Float>) throws -> MTLTexture {
        let pipe = try renderer.computePipeline(named: "bayer_4plane_to_linear_rgb")
        let outTex = try renderer.makeTexture(
            width: bayer4Plane.width * 2,
            height: bayer4Plane.height * 2,
            pixelFormat: .rgba16Float
        )
        var gainsVec = SIMD4<Float>(wbGains.x, wbGains.y, wbGains.z, 1.0)

        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }
        enc.setComputePipelineState(pipe)
        enc.setTexture(bayer4Plane, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&gainsVec, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        renderer.dispatch2D(pipeline: pipe, width: outTex.width, height: outTex.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return outTex
    }

    private func sampleCenterAlignment(_ alignTex: MTLTexture) -> SIMD3<Float> {
        let cx = max(0, alignTex.width / 2)
        let cy = max(0, alignTex.height / 2)
        var pixel = [UInt16](repeating: 0, count: 4)
        alignTex.getBytes(&pixel, bytesPerRow: 8, from: MTLRegionMake2D(cx, cy, 1, 1), mipmapLevel: 0)
        let x = AGHalfFloat.toFloat(pixel[0]) * 2.0
        let y = AGHalfFloat.toFloat(pixel[1]) * 2.0
        let cost = AGHalfFloat.toFloat(pixel[2])
        return SIMD3<Float>(x, y, cost)
    }
}
