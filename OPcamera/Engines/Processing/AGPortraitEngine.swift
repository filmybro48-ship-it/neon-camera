import Foundation
import ImageIO
import CoreGraphics
@preconcurrency import CoreVideo
@preconcurrency import AVFoundation
@preconcurrency import CoreImage
@preconcurrency import Metal

public struct AGCapturedDepthPayload: Sendable, Equatable {
    public let normalizedDisparityFloats: [Float]
    public let width: Int
    public let height: Int
    public let portraitEffectsMattePixels: [UInt8]?
    public let matteWidth: Int
    public let matteHeight: Int
    public let calibrationSummaryJSON: Data?
    public let timestampSeconds: Double
    public let alignedToReference: Bool

    public init(
        normalizedDisparityFloats: [Float],
        width: Int,
        height: Int,
        portraitEffectsMattePixels: [UInt8]? = nil,
        matteWidth: Int = 0,
        matteHeight: Int = 0,
        calibrationSummaryJSON: Data? = nil,
        timestampSeconds: Double = 0,
        alignedToReference: Bool = true
    ) {
        self.normalizedDisparityFloats = normalizedDisparityFloats
        self.width = width
        self.height = height
        self.portraitEffectsMattePixels = portraitEffectsMattePixels
        self.matteWidth = matteWidth
        self.matteHeight = matteHeight
        self.calibrationSummaryJSON = calibrationSummaryJSON
        self.timestampSeconds = timestampSeconds
        self.alignedToReference = alignedToReference
    }
}

public final class AGPortraitEngine: @unchecked Sendable {
    private let renderer: AGMetalRenderer

    private struct DepthBokehParams {
        var focusDisparity: Float
        var maxBlurRadiusPx: Float
        var backgroundSeparation: Float
        var edgeRefinement: Float
        var subjectProtection: Float
        var hasPortraitMatte: Float
        var pad0: Float = 0
        var pad1: Float = 0
    }

    public init(renderer: AGMetalRenderer = .shared) {
        self.renderer = renderer
    }

    public func extractDepthPayload(
        from depthData: AVDepthData,
        portraitMatte: AVPortraitEffectsMatte?,
        timestampSeconds: Double,
        orientation: CGImagePropertyOrientation = .right
    ) -> AGCapturedDepthPayload? {
        let disparityData = depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
        let pb = disparityData.depthDataMap

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0, let base = CVPixelBufferGetBaseAddress(pb) else { return nil }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let floatsPerRow = bytesPerRow / MemoryLayout<Float>.stride
        let ptr = base.assumingMemoryBound(to: Float.self)

        var rawValues = [Float](repeating: 0, count: w * h)
        var minVal: Float = .greatestFiniteMagnitude
        var maxVal: Float = -.greatestFiniteMagnitude

        for y in 0..<h {
            for x in 0..<w {
                let v = ptr[y * floatsPerRow + x]
                if v.isFinite && v > 0 {
                    rawValues[y * w + x] = v
                    if v < minVal { minVal = v }
                    if v > maxVal { maxVal = v }
                }
            }
        }

        let range = max(1e-5, maxVal - minVal)
        var normalized = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            if rawValues[i] > 0 {
                normalized[i] = max(0.0, min(1.0, (rawValues[i] - minVal) / range))
            }
        }

        // Only rotate 90 deg CW when sensor depth buffer is landscape (w > h) for portrait capture
        let effectiveOrient: CGImagePropertyOrientation = (orientation == .right && w > h) ? .right : .up
        let (rotDisp, rotW, rotH) = rotateFloatBuffer(normalized, width: w, height: h, orientation: effectiveOrient)

        var matteBytes: [UInt8]? = nil
        var mw = 0
        var mh = 0
        if let matte = portraitMatte {
            let mpb = matte.mattingImage
            CVPixelBufferLockBaseAddress(mpb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(mpb, .readOnly) }
            let rawMW = CVPixelBufferGetWidth(mpb)
            let rawMH = CVPixelBufferGetHeight(mpb)
            if rawMW > 0, rawMH > 0, let mBase = CVPixelBufferGetBaseAddress(mpb) {
                let mRow = CVPixelBufferGetBytesPerRow(mpb)
                let mPtr = mBase.assumingMemoryBound(to: UInt8.self)
                var flat = [UInt8](repeating: 0, count: rawMW * rawMH)
                for y in 0..<rawMH {
                    for x in 0..<rawMW {
                        flat[y * rawMW + x] = mPtr[y * mRow + x]
                    }
                }
                let mOrient: CGImagePropertyOrientation = (orientation == .right && rawMW > rawMH) ? .right : .up
                let (rotM, rmw, rmh) = rotateByteBuffer(flat, width: rawMW, height: rawMH, orientation: mOrient)
                matteBytes = rotM
                mw = rmw
                mh = rmh
            }
        }

        var calJSON: Data? = nil
        if let cal = disparityData.cameraCalibrationData {
            let dict: [String: Any] = [
                "intrinsicMatrixReferenceDimensionsWidth": cal.intrinsicMatrixReferenceDimensions.width,
                "intrinsicMatrixReferenceDimensionsHeight": cal.intrinsicMatrixReferenceDimensions.height,
                "pixelSizeMM": cal.pixelSize,
                "fx": cal.intrinsicMatrix.columns.0.x,
                "fy": cal.intrinsicMatrix.columns.1.y,
                "cx": cal.intrinsicMatrix.columns.2.x,
                "cy": cal.intrinsicMatrix.columns.2.y,
                "depthDataQuality": depthData.depthDataQuality == .high ? "high" : "low",
                "depthDataAccuracy": depthData.depthDataAccuracy == .absolute ? "absolute" : "relative"
            ]
            calJSON = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
        }

        return AGCapturedDepthPayload(
            normalizedDisparityFloats: rotDisp,
            width: rotW,
            height: rotH,
            portraitEffectsMattePixels: matteBytes,
            matteWidth: mw,
            matteHeight: mh,
            calibrationSummaryJSON: calJSON,
            timestampSeconds: timestampSeconds,
            alignedToReference: true
        )
    }

    public func alignCompanionDepthToReference(
        payload: AGCapturedDepthPayload,
        depthMotionStamp: AGMotionStamp,
        referenceMotionStamp: AGMotionStamp
    ) -> AGCapturedDepthPayload {
        let focalPx = Float(max(payload.width, payload.height)) * 0.85
        let shift = AGMotionAnalyzer.estimatedPixelShiftPrior(
            reference: referenceMotionStamp,
            frame: depthMotionStamp,
            focalLengthPixels: focalPx
        )
        let dx = Int(round(shift.x))
        let dy = Int(round(shift.y))
        if dx == 0 && dy == 0 { return payload }

        var shifted = [Float](repeating: 0, count: payload.width * payload.height)
        for y in 0..<payload.height {
            let sy = min(max(y + dy, 0), payload.height - 1)
            for x in 0..<payload.width {
                let sx = min(max(x + dx, 0), payload.width - 1)
                shifted[y * payload.width + x] = payload.normalizedDisparityFloats[sy * payload.width + sx]
            }
        }

        return AGCapturedDepthPayload(
            normalizedDisparityFloats: shifted,
            width: payload.width,
            height: payload.height,
            portraitEffectsMattePixels: payload.portraitEffectsMattePixels,
            matteWidth: payload.matteWidth,
            matteHeight: payload.matteHeight,
            calibrationSummaryJSON: payload.calibrationSummaryJSON,
            timestampSeconds: payload.timestampSeconds,
            alignedToReference: true
        )
    }

    public func applyDepthAwareBokeh(
        sourceTexture: MTLTexture,
        depthPayload: AGCapturedDepthPayload,
        recipe: AGEditRecipeV4
    ) throws -> MTLTexture {
        guard recipe.portraitBlurEnabled && recipe.portraitBlurStrength > 0.005 else {
            return sourceTexture
        }

        let depthTex = try renderer.makeTexture(
            width: depthPayload.width,
            height: depthPayload.height,
            pixelFormat: .r32Float,
            usage: [.shaderRead]
        )
        depthPayload.normalizedDisparityFloats.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                depthTex.replace(
                    region: MTLRegionMake2D(0, 0, depthPayload.width, depthPayload.height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: depthPayload.width * MemoryLayout<Float>.stride
                )
            }
        }

        let matteTex: MTLTexture
        let hasMatte: Float
        if let mattePixels = depthPayload.portraitEffectsMattePixels,
           depthPayload.matteWidth > 0, depthPayload.matteHeight > 0 {
            matteTex = try renderer.makeTexture(
                width: depthPayload.matteWidth,
                height: depthPayload.matteHeight,
                pixelFormat: .r8Unorm,
                usage: [.shaderRead]
            )
            mattePixels.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    matteTex.replace(
                        region: MTLRegionMake2D(0, 0, depthPayload.matteWidth, depthPayload.matteHeight),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: depthPayload.matteWidth
                    )
                }
            }
            hasMatte = 1.0
        } else {
            matteTex = try renderer.makeFlatMaskTexture(value: 0.0)
            hasMatte = 0.0
        }

        let fx = min(max(Int(recipe.focusPointX * Float(depthPayload.width)), 0), depthPayload.width - 1)
        let fy = min(max(Int(recipe.focusPointY * Float(depthPayload.height)), 0), depthPayload.height - 1)
        let focusDisparity = depthPayload.normalizedDisparityFloats[fy * depthPayload.width + fx]

        let clampedFStop = max(1.4, min(16.0, recipe.simulatedApertureFStop))
        let apertureFactor = 1.4 / clampedFStop
        let resolutionScale = Float(max(sourceTexture.width, sourceTexture.height)) / 2048.0
        let maxRadiusPx = apertureFactor * recipe.portraitBlurStrength * 34.0 * max(0.5, resolutionScale)

        let outTex = try renderer.makeTexture(width: sourceTexture.width, height: sourceTexture.height, pixelFormat: .rgba16Float)
        let pipe = try renderer.computePipeline(named: "depth_aware_bokeh_shader")

        var params = DepthBokehParams(
            focusDisparity: focusDisparity,
            maxBlurRadiusPx: maxRadiusPx,
            backgroundSeparation: recipe.backgroundSeparation,
            edgeRefinement: recipe.portraitEdgeRefinement,
            subjectProtection: recipe.subjectProtection,
            hasPortraitMatte: hasMatte
        )

        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }
        enc.setComputePipelineState(pipe)
        enc.setTexture(sourceTexture, index: 0)
        enc.setTexture(depthTex, index: 1)
        enc.setTexture(matteTex, index: 2)
        enc.setTexture(outTex, index: 3)
        enc.setBytes(&params, length: MemoryLayout<DepthBokehParams>.stride, index: 0)
        renderer.dispatch2D(pipeline: pipe, width: sourceTexture.width, height: sourceTexture.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return outTex
    }

    private func rotateFloatBuffer(_ src: [Float], width: Int, height: Int, orientation: CGImagePropertyOrientation) -> ([Float], Int, Int) {
        switch orientation {
        case .right:
            var dst = [Float](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    let nx = height - 1 - y
                    let ny = x
                    dst[ny * height + nx] = src[y * width + x]
                }
            }
            return (dst, height, width)
        default:
            return (src, width, height)
        }
    }

    private func rotateByteBuffer(_ src: [UInt8], width: Int, height: Int, orientation: CGImagePropertyOrientation) -> ([UInt8], Int, Int) {
        switch orientation {
        case .right:
            var dst = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    let nx = height - 1 - y
                    let ny = x
                    dst[ny * height + nx] = src[y * width + x]
                }
            }
            return (dst, height, width)
        default:
            return (src, width, height)
        }
    }
}
