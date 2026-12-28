import Foundation
@preconcurrency import CoreVideo
@preconcurrency import Vision
@preconcurrency import CoreImage
import CoreGraphics
@preconcurrency import Metal
@preconcurrency import AVFoundation

public struct AGSemanticMatteBundle: @unchecked Sendable {
    public var skinMatteImage: CIImage?
    public var hairMatteImage: CIImage?
    public var teethMatteImage: CIImage?
    public var glassesMatteImage: CIImage?
    public var portraitMatteImage: CIImage?

    public init(
        skinMatteImage: CIImage? = nil,
        hairMatteImage: CIImage? = nil,
        teethMatteImage: CIImage? = nil,
        glassesMatteImage: CIImage? = nil,
        portraitMatteImage: CIImage? = nil
    ) {
        self.skinMatteImage = skinMatteImage
        self.hairMatteImage = hairMatteImage
        self.teethMatteImage = teethMatteImage
        self.glassesMatteImage = glassesMatteImage
        self.portraitMatteImage = portraitMatteImage
    }
}

public struct AGSkinProtectionMasks: @unchecked Sendable {
    public let skinMaskTexture: MTLTexture
    public let protectMaskTexture: MTLTexture
    public let detectedFaceCount: Int
    public let usedAppleSemanticSkinMatte: Bool
}

/// Generates top-left origin GPU masks matching `AGMetalRenderer`'s top-left `MTLTexture` invariant:
/// - In `CGBitmapContext`, drawing at `(x, ny * height)` places Vision bottom-left `ny=1` (top of head)
///   at memory row 0 (top of buffer) — zero upside-down inversion!
/// - Apple `CIImage` semantic mattes are rasterized via `renderer.renderCIImageToTopLeftL8Bytes` so
///   memory row 0 is also top-of-image!
public final class AGSkinSegmentationEngine: @unchecked Sendable {
    private let renderer: AGMetalRenderer

    public init(renderer: AGMetalRenderer = .shared) {
        self.renderer = renderer
    }

    public func buildMasks(
        for sourceImage: CIImage,
        semanticMattes: AGSemanticMatteBundle?
    ) throws -> AGSkinProtectionMasks {
        let extent = sourceImage.extent.integral
        let maskWidth = min(512, max(64, Int(extent.width / 4)))
        let maskHeight = min(512, max(64, Int(extent.height / 4)))

        guard let cgImage = renderer.ciContext.createCGImage(sourceImage, from: extent) else {
            return AGSkinProtectionMasks(
                skinMaskTexture: try renderer.makeFlatMaskTexture(value: 0.0),
                protectMaskTexture: try renderer.makeFlatMaskTexture(value: 1.0),
                detectedFaceCount: 0,
                usedAppleSemanticSkinMatte: false
            )
        }

        let landmarksRequest = VNDetectFaceLandmarksRequest()
        let personSegRequest = VNGeneratePersonSegmentationRequest()
        personSegRequest.qualityLevel = .accurate
        personSegRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        try? handler.perform([landmarksRequest, personSegRequest])

        let faces = landmarksRequest.results ?? []

        var protectBuffer = renderFeatureProtectionMask(faces: faces, width: maskWidth, height: maskHeight)

        if let hairImg = semanticMattes?.hairMatteImage {
            mergeCIImageIntoTopLeftBuffer(hairImg, into: &protectBuffer, width: maskWidth, height: maskHeight, mode: .maxCombine)
        }
        if let teethImg = semanticMattes?.teethMatteImage {
            mergeCIImageIntoTopLeftBuffer(teethImg, into: &protectBuffer, width: maskWidth, height: maskHeight, mode: .maxCombine)
        }
        if let glassesImg = semanticMattes?.glassesMatteImage {
            mergeCIImageIntoTopLeftBuffer(glassesImg, into: &protectBuffer, width: maskWidth, height: maskHeight, mode: .maxCombine)
        }

        var skinBuffer = [Float](repeating: 0.0, count: maskWidth * maskHeight)
        var usedAppleSkinMatte = false

        if let appleSkin = semanticMattes?.skinMatteImage {
            usedAppleSkinMatte = true
            mergeCIImageIntoTopLeftBuffer(appleSkin, into: &skinBuffer, width: maskWidth, height: maskHeight, mode: .replace)
        } else if !faces.isEmpty {
            let faceInterior = renderFaceSkinInteriorMask(faces: faces, width: maskWidth, height: maskHeight)
            let ycbcrSkin = computeAdaptiveSkinProbabilityMap(
                cgImage: cgImage,
                faces: faces,
                width: maskWidth,
                height: maskHeight
            )

            var personMask = [Float](repeating: 1.0, count: maskWidth * maskHeight)
            if let personObservation = personSegRequest.results?.first {
                let personCI = CIImage(cvPixelBuffer: personObservation.pixelBuffer)
                mergeCIImageIntoTopLeftBuffer(personCI, into: &personMask, width: maskWidth, height: maskHeight, mode: .replace)
            }

            for i in 0..<(maskWidth * maskHeight) {
                let faceVal = faceInterior[i] * (0.45 + 0.55 * ycbcrSkin[i])
                let bodyVal = personMask[i] * ycbcrSkin[i] * 0.65
                skinBuffer[i] = max(faceVal, bodyVal)
            }
        }

        let smoothedSkin = boxBlurFloat(skinBuffer, width: maskWidth, height: maskHeight, radius: 2)
        let smoothedProtect = boxBlurFloat(protectBuffer, width: maskWidth, height: maskHeight, radius: 1)

        let skinTex = try uploadFloatMask(smoothedSkin, width: maskWidth, height: maskHeight)
        let protectTex = try uploadFloatMask(smoothedProtect, width: maskWidth, height: maskHeight)

        return AGSkinProtectionMasks(
            skinMaskTexture: skinTex,
            protectMaskTexture: protectTex,
            detectedFaceCount: faces.count,
            usedAppleSemanticSkinMatte: usedAppleSkinMatte
        )
    }

    private func renderFeatureProtectionMask(faces: [VNFaceObservation], width: Int, height: Int) -> [Float] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        guard !faces.isEmpty else { return [Float](repeating: 0.0, count: width * height) }

        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return [Float](repeating: 0.0, count: width * height)
        }

        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        let w = CGFloat(width)
        let h = CGFloat(height)

        for face in faces {
            guard let lm = face.landmarks else { continue }
            let box = face.boundingBox
            let faceDiag = hypot(box.width * w, box.height * h)
            let eyePad = max(2.0, faceDiag * 0.025)
            let edgeStroke = max(2.0, faceDiag * 0.022)

            // Both Vision AND CGBitmapContext drawing space have bottom-left origin (y=0 bottom, y=h top -> row 0 in memory)
            func mapPoints(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
                guard let region else { return [] }
                return region.normalizedPoints.map { pt in
                    let nx = box.origin.x + pt.x * box.width
                    let ny = box.origin.y + pt.y * box.height
                    return CGPoint(x: nx * w, y: ny * h)
                }
            }

            func fillAndStrokeClosed(_ pts: [CGPoint], extraWidth: CGFloat) {
                guard pts.count >= 2 else { return }
                ctx.beginPath()
                ctx.move(to: pts[0])
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.closePath()
                ctx.fillPath()
                ctx.setLineWidth(extraWidth)
                ctx.beginPath()
                ctx.move(to: pts[0])
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.closePath()
                ctx.strokePath()
            }

            func strokeOpen(_ pts: [CGPoint], lineWidth: CGFloat) {
                guard pts.count >= 2 else { return }
                ctx.setLineWidth(lineWidth)
                ctx.beginPath()
                ctx.move(to: pts[0])
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.strokePath()
            }

            fillAndStrokeClosed(mapPoints(lm.leftEye), extraWidth: eyePad * 1.45)
            fillAndStrokeClosed(mapPoints(lm.rightEye), extraWidth: eyePad * 1.45)
            fillAndStrokeClosed(mapPoints(lm.leftPupil), extraWidth: eyePad)
            fillAndStrokeClosed(mapPoints(lm.rightPupil), extraWidth: eyePad)
            strokeOpen(mapPoints(lm.leftEyebrow), lineWidth: max(3.0, faceDiag * 0.036))
            strokeOpen(mapPoints(lm.rightEyebrow), lineWidth: max(3.0, faceDiag * 0.036))
            fillAndStrokeClosed(mapPoints(lm.outerLips), extraWidth: max(2.0, faceDiag * 0.018))
            fillAndStrokeClosed(mapPoints(lm.innerLips), extraWidth: max(1.5, faceDiag * 0.014))
            strokeOpen(mapPoints(lm.nose), lineWidth: max(2.0, faceDiag * 0.016))
            strokeOpen(mapPoints(lm.faceContour), lineWidth: edgeStroke)
        }

        return bytes.map { Float($0) / 255.0 }
    }

    private func renderFaceSkinInteriorMask(faces: [VNFaceObservation], width: Int, height: Int) -> [Float] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return [Float](repeating: 0.0, count: width * height)
        }

        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        let w = CGFloat(width)
        let h = CGFloat(height)

        for face in faces {
            let box = face.boundingBox
            // CGBitmapContext drawing origin is bottom-left (same as Vision); extend upward (+Y) for forehead
            let rect = CGRect(
                x: box.origin.x * w,
                y: box.origin.y * h,
                width: box.width * w,
                height: box.height * h
            )
            let foreheadRect = CGRect(
                x: rect.minX + rect.width * 0.04,
                y: rect.minY,
                width: rect.width * 0.92,
                height: min(h - rect.minY, rect.height * 1.14)
            )
            ctx.fillEllipse(in: foreheadRect)
        }

        return bytes.map { Float($0) / 255.0 }
    }

    private func computeAdaptiveSkinProbabilityMap(
        cgImage: CGImage,
        faces: [VNFaceObservation],
        width: Int,
        height: Int
    ) -> [Float] {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return [Float](repeating: 0.5, count: width * height)
        }
        // ctx.draw writes top of cgImage into memory row 0 (top-left memory layout!)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var sumCb: Float = 0
        var sumCr: Float = 0
        var count: Float = 0

        for face in faces {
            let b = face.boundingBox
            let x0 = max(0, Int((b.minX + b.width * 0.25) * CGFloat(width)))
            let x1 = min(width - 1, Int((b.minX + b.width * 0.75) * CGFloat(width)))
            let y0 = max(0, Int((1.0 - b.maxY + b.height * 0.30) * CGFloat(height)))
            let y1 = min(height - 1, Int((1.0 - b.minY - b.height * 0.25) * CGFloat(height)))
            guard x1 > x0, y1 > y0 else { continue }
            for y in y0...y1 {
                for x in x0...x1 {
                    let idx = (y * width + x) * 4
                    let r = Float(rgba[idx]) / 255.0
                    let g = Float(rgba[idx + 1]) / 255.0
                    let bl = Float(rgba[idx + 2]) / 255.0
                    let cb = -0.1687 * r - 0.3313 * g + 0.5000 * bl
                    let cr =  0.5000 * r - 0.4187 * g - 0.0813 * bl
                    sumCb += cb
                    sumCr += cr
                    count += 1
                }
            }
        }

        let centerCb = count > 10 ? (sumCb / count) : -0.09
        let centerCr = count > 10 ? (sumCr / count) : 0.12

        var prob = [Float](repeating: 0.0, count: width * height)
        for i in 0..<(width * height) {
            let idx = i * 4
            let r = Float(rgba[idx]) / 255.0
            let g = Float(rgba[idx + 1]) / 255.0
            let bl = Float(rgba[idx + 2]) / 255.0
            let cb = -0.1687 * r - 0.3313 * g + 0.5000 * bl
            let cr =  0.5000 * r - 0.4187 * g - 0.0813 * bl

            let dCb = (cb - centerCb) / 0.085
            let dCr = (cr - centerCr) / 0.085
            prob[i] = exp(-0.5 * (dCb * dCb + dCr * dCr))
        }
        return prob
    }

    private enum MergeMode {
        case replace
        case maxCombine
    }

    private func mergeCIImageIntoTopLeftBuffer(
        _ image: CIImage,
        into buffer: inout [Float],
        width: Int,
        height: Int,
        mode: MergeMode
    ) {
        let bytes = renderer.renderCIImageToTopLeftL8Bytes(image, width: width, height: height)
        for i in 0..<(width * height) {
            let v = Float(bytes[i]) / 255.0
            switch mode {
            case .replace: buffer[i] = v
            case .maxCombine: buffer[i] = max(buffer[i], v)
            }
        }
    }

    private func boxBlurFloat(_ src: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        guard radius > 0 else { return src }
        var tmp = [Float](repeating: 0, count: width * height)
        var dst = [Float](repeating: 0, count: width * height)
        let norm = Float(2 * radius + 1)

        for y in 0..<height {
            for x in 0..<width {
                var sum: Float = 0
                for k in -radius...radius {
                    let cx = min(max(x + k, 0), width - 1)
                    sum += src[y * width + cx]
                }
                tmp[y * width + x] = sum / norm
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                var sum: Float = 0
                for k in -radius...radius {
                    let cy = min(max(y + k, 0), height - 1)
                    sum += tmp[cy * width + x]
                }
                dst[y * width + x] = sum / norm
            }
        }
        return dst
    }

    private func uploadFloatMask(_ floats: [Float], width: Int, height: Int) throws -> MTLTexture {
        let tex = try renderer.makeTexture(width: width, height: height, pixelFormat: .r32Float, usage: [.shaderRead])
        floats.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width * MemoryLayout<Float>.stride
                )
            }
        }
        return tex
    }
}
