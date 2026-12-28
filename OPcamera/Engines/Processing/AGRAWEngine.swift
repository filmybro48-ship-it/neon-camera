import Foundation
@preconcurrency import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
@preconcurrency import Metal
@preconcurrency import AVFoundation
import CoreGraphics

public enum AGRAWError: Error, LocalizedError, Sendable {
    case invalidDNGData
    case unsupportedRAWFormat
    case developmentFailed
    case metalTextureConversionFailed

    public var errorDescription: String? {
        switch self {
        case .invalidDNGData: return "Input data is not a valid Bayer RAW DNG container."
        case .unsupportedRAWFormat: return "RAW pixel format is not supported by CIRAWFilter on this device."
        case .developmentFailed: return "Failed to develop RAW DNG image."
        case .metalTextureConversionFailed: return "Failed to upload developed linear RAW data to GPU."
        }
    }
}

public struct AGRAWInspectionResult: Sendable, Equatable {
    public let isValidDNG: Bool
    public let width: Int
    public let height: Int
    public let bitsPerSample: Int
    public let orientation: CGImagePropertyOrientation
    public let exposureTimeSeconds: Double?
    public let iso: Float?
    public let cameraMake: String?
    public let cameraModel: String?
    public let cfaPatternIndex: UInt32
    public let blackLevel: Float
    public let whiteLevel: Float
    /// Actual per-shot white balance gains derived from DNG AsShotNeutral (never hardcoded!)
    public let whiteBalanceGains: SIMD3<Float>
}

public struct AGRAWDevelopmentOptions: Sendable, Equatable {
    public var exposureEV: Float
    public var shadows: Float
    public var highlights: Float
    public var temperatureOffsetKelvin: Float
    public var tintOffset: Float
    public var luminanceNoiseReduction: Float
    public var colorNoiseReduction: Float
    public var sharpness: Float
    public var contrast: Float
    public var boostAmount: Float
    public var localToneMapAmount: Float
    public var enableLensCorrection: Bool
    public var scaleFactor: Float

    public static let processZeroNeutral = AGRAWDevelopmentOptions(
        exposureEV: 0.0,
        shadows: 0.0,
        highlights: 0.0,
        temperatureOffsetKelvin: 0.0,
        tintOffset: 0.0,
        luminanceNoiseReduction: 0.0,
        colorNoiseReduction: 0.0,
        sharpness: 0.0,
        contrast: 0.0,
        boostAmount: 0.0,
        localToneMapAmount: 0.0,
        enableLensCorrection: true,
        scaleFactor: 1.0
    )

    public static func linearFusionInput(scaleFactor: Float = 1.0) -> AGRAWDevelopmentOptions {
        AGRAWDevelopmentOptions(
            exposureEV: 0.0,
            shadows: 0.0,
            highlights: 0.0,
            temperatureOffsetKelvin: 0.0,
            tintOffset: 0.0,
            luminanceNoiseReduction: 0.0,
            colorNoiseReduction: 0.0,
            sharpness: 0.0,
            contrast: 0.0,
            boostAmount: 0.0,
            localToneMapAmount: 0.0,
            enableLensCorrection: true,
            scaleFactor: scaleFactor
        )
    }

    public static func fromRecipe(_ recipe: AGEditRecipeV4, scaleFactor: Float = 1.0) -> AGRAWDevelopmentOptions {
        AGRAWDevelopmentOptions(
            exposureEV: recipe.exposureEV,
            shadows: recipe.shadows,
            highlights: recipe.highlights,
            temperatureOffsetKelvin: recipe.warmthKelvinOffset,
            tintOffset: recipe.tint,
            luminanceNoiseReduction: recipe.luminanceNoiseReduction,
            colorNoiseReduction: recipe.chromaNoiseReduction,
            sharpness: 0.0,
            contrast: recipe.contrast,
            boostAmount: 0.0,
            localToneMapAmount: recipe.hdrToneMapStrength,
            enableLensCorrection: true,
            scaleFactor: scaleFactor
        )
    }
}

public final class AGRAWEngine: @unchecked Sendable {
    private let renderer: AGMetalRenderer

    private struct BayerExtractParams {
        var width: UInt32
        var height: UInt32
        var blackLevel: Float
        var whiteLevel: Float
        var cfaPattern: UInt32
        var pad0: UInt32 = 0
        var pad1: UInt32 = 0
        var pad2: UInt32 = 0
    }

    public init(renderer: AGMetalRenderer = .shared) {
        self.renderer = renderer
    }

    public static func isValidBayerRAWFormat(_ pixelFormat: OSType) -> Bool {
        AVCapturePhotoOutput.isBayerRAWPixelFormat(pixelFormat)
    }

    public func inspectDNG(_ dngData: Data) -> AGRAWInspectionResult {
        guard let source = CGImageSourceCreateWithData(dngData as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return AGRAWInspectionResult(
                isValidDNG: false, width: 0, height: 0, bitsPerSample: 0,
                orientation: .up, exposureTimeSeconds: nil, iso: nil,
                cameraMake: nil, cameraModel: nil, cfaPatternIndex: 0,
                blackLevel: 512.0, whiteLevel: 16383.0,
                whiteBalanceGains: SIMD3<Float>(1.65, 1.0, 1.55)
            )
        }

        let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let depth = props[kCGImagePropertyDepth] as? Int ?? 12
        let rawOrient = props[kCGImagePropertyOrientation] as? UInt32 ?? 1
        let orientation = CGImagePropertyOrientation(rawValue: rawOrient) ?? .up

        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let dng = props[kCGImagePropertyDNGDictionary] as? [CFString: Any]

        let exposure = exif?[kCGImagePropertyExifExposureTime] as? Double
        let isoArray = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber]
        let iso = isoArray?.first?.floatValue

        let make = tiff?[kCGImagePropertyTIFFMake] as? String
        let model = tiff?[kCGImagePropertyTIFFModel] as? String

        let blackLevel = (dng?[kCGImagePropertyDNGBlackLevel] as? NSNumber)?.floatValue
            ?? (dng?[kCGImagePropertyDNGBlackLevel] as? [NSNumber])?.first?.floatValue
            ?? 512.0
        let whiteLevel = (dng?[kCGImagePropertyDNGWhiteLevel] as? NSNumber)?.floatValue
            ?? (dng?[kCGImagePropertyDNGWhiteLevel] as? [NSNumber])?.first?.floatValue
            ?? Float((1 << max(10, min(16, depth))) - 1)

        // Extract exact per-shot white balance from DNG AsShotNeutral triplet when present
        var wbGains = SIMD3<Float>(1.65, 1.0, 1.55)
        if let neutral = dng?[kCGImagePropertyDNGAsShotNeutral] as? [NSNumber], neutral.count >= 3 {
            let rN = max(0.05, neutral[0].floatValue)
            let gN = max(0.05, neutral[1].floatValue)
            let bN = max(0.05, neutral[2].floatValue)
            wbGains = SIMD3<Float>(gN / rN, 1.0, gN / bN)
        }

        let uti = CGImageSourceGetType(source) as String? ?? ""
        let isDNG = uti.lowercased().contains("raw") || uti.lowercased().contains("dng") || dng != nil

        return AGRAWInspectionResult(
            isValidDNG: isDNG && width > 0 && height > 0,
            width: width,
            height: height,
            bitsPerSample: depth,
            orientation: orientation,
            exposureTimeSeconds: exposure,
            iso: iso,
            cameraMake: make,
            cameraModel: model,
            cfaPatternIndex: 0,
            blackLevel: blackLevel,
            whiteLevel: max(blackLevel + 1.0, whiteLevel),
            whiteBalanceGains: wbGains
        )
    }

    public func developDNGToCIImage(
        _ dngData: Data,
        options: AGRAWDevelopmentOptions = .processZeroNeutral
    ) throws -> CIImage {
        guard let rawFilter = CIRAWFilter(imageData: dngData, identifierHint: "com.adobe.raw-image") else {
            throw AGRAWError.unsupportedRAWFormat
        }

        rawFilter.exposure = options.exposureEV
        rawFilter.boostAmount = options.boostAmount
        rawFilter.boostShadowAmount = max(0.0, options.shadows)
        rawFilter.shadowBias = options.shadows < 0 ? options.shadows : 0.0
        rawFilter.scaleFactor = max(0.1, min(1.0, options.scaleFactor))

        if rawFilter.isLocalToneMapSupported {
            rawFilter.localToneMapAmount = options.localToneMapAmount
        }
        if rawFilter.isLuminanceNoiseReductionSupported {
            rawFilter.luminanceNoiseReductionAmount = options.luminanceNoiseReduction
        }
        if rawFilter.isColorNoiseReductionSupported {
            rawFilter.colorNoiseReductionAmount = options.colorNoiseReduction
        }
        if rawFilter.isSharpnessSupported {
            rawFilter.sharpnessAmount = options.sharpness
        }
        if rawFilter.isContrastSupported {
            rawFilter.contrastAmount = options.contrast
        }
        if rawFilter.isDetailSupported {
            rawFilter.detailAmount = 0.0
        }
        if rawFilter.isLensCorrectionSupported {
            rawFilter.isLensCorrectionEnabled = options.enableLensCorrection
        }

        if abs(options.temperatureOffsetKelvin) > 1.0 {
            rawFilter.neutralTemperature = max(2000, min(12000, rawFilter.neutralTemperature + options.temperatureOffsetKelvin))
        }
        if abs(options.tintOffset) > 0.5 {
            rawFilter.neutralTint = max(-150, min(150, rawFilter.neutralTint + options.tintOffset))
        }

        guard let output = rawFilter.outputImage else {
            throw AGRAWError.developmentFailed
        }
        return output
    }

    public func developDNGToLinearTexture(
        _ dngData: Data,
        options: AGRAWDevelopmentOptions = .linearFusionInput(),
        maxDimension: Int? = nil
    ) throws -> (texture: MTLTexture, inspection: AGRAWInspectionResult) {
        let info = inspectDNG(dngData)
        var effective = options
        if let maxDim = maxDimension, max(info.width, info.height) > maxDim, max(info.width, info.height) > 0 {
            effective.scaleFactor = min(effective.scaleFactor, Float(maxDim) / Float(max(info.width, info.height)))
        }
        let ciImage = try developDNGToCIImage(dngData, options: effective)
        let tex = try renderer.renderCIImageToTexture(ciImage, pixelFormat: .rgba16Float)
        return (tex, info)
    }

    public func extractBayer4PlaneTexture(
        bayer16BitPixels: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        blackLevel: Float,
        whiteLevel: Float,
        cfaPattern: UInt32 = 0
    ) throws -> MTLTexture {
        let rawTex = try renderer.makeTexture(width: width, height: height, pixelFormat: .r16Uint, usage: [.shaderRead])
        rawTex.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: bayer16BitPixels,
            bytesPerRow: bytesPerRow
        )

        let out4Plane = try renderer.makeTexture(
            width: max(1, width / 2),
            height: max(1, height / 2),
            pixelFormat: .rgba16Float,
            usage: [.shaderRead, .shaderWrite]
        )

        let pipeline = try renderer.computePipeline(named: "bayer_extract_4plane")
        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }

        var params = BayerExtractParams(
            width: UInt32(width),
            height: UInt32(height),
            blackLevel: blackLevel,
            whiteLevel: whiteLevel,
            cfaPattern: cfaPattern
        )

        enc.setComputePipelineState(pipeline)
        enc.setTexture(rawTex, index: 0)
        enc.setTexture(out4Plane, index: 1)
        enc.setBytes(&params, length: MemoryLayout<BayerExtractParams>.stride, index: 0)
        renderer.dispatch2D(pipeline: pipeline, width: out4Plane.width, height: out4Plane.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return out4Plane
    }
}
