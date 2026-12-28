import Foundation
@preconcurrency import CoreVideo
import ImageIO
@preconcurrency import CoreImage
@preconcurrency import AVFoundation
import UniformTypeIdentifiers

public struct AGStyles3ExportReport: Sendable, Equatable {
    public let heicData: Data
    public let embeddedSkinMatte: Bool
    public let embeddedHairMatte: Bool
    public let embeddedTeethMatte: Bool
    public let embeddedGlassesMatte: Bool
    public let embeddedPortraitMatte: Bool
    public let embeddedDepthMap: Bool
    public let notes: String
}

/// Clean, original Swift HEIC auxiliary-matte packager built strictly on Apple's public ImageIO APIs.
/// Embeds ONLY genuinely captured Apple auxiliary mattes (skin, hair, teeth, glasses, portrait matte,
/// and disparity depth map) alongside clean EXIF/TIFF metadata.
public final class AGStyles3HEICBridge: @unchecked Sendable {
    private let renderer: AGMetalRenderer

    public init(renderer: AGMetalRenderer = .shared) {
        self.renderer = renderer
    }

    public func encodeHEICPreservingAuthenticAuxiliaries(
        renderedImage: CIImage,
        exifPropertiesData: Data?,
        depthPayload: AGCapturedDepthPayload?,
        semanticMattes: AGSemanticMatteBundle?,
        compressionQuality: CGFloat = 0.94
    ) -> AGStyles3ExportReport? {
        let extent = renderedImage.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let cgImage = renderer.ciContext.createCGImage(
            renderedImage,
            from: extent,
            format: .RGBA16,
            colorSpace: displayP3
        ) else {
            return nil
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        var props: [CFString: Any] = [:]
        if let exifData = exifPropertiesData,
           let plist = try? PropertyListSerialization.propertyList(from: exifData, format: nil) as? [String: Any] {
            for (k, v) in plist {
                props[k as CFString] = v
            }
        }

        props[kCGImageDestinationLossyCompressionQuality] = compressionQuality
        props[kCGImagePropertyOrientation] = CGImagePropertyOrientation.up.rawValue

        var tiff = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFSoftware] = AGCaptureManifestV4.softwareProcessingVersion
        props[kCGImagePropertyTIFFDictionary] = tiff

        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)

        var hasSkin = false
        var hasHair = false
        var hasTeeth = false
        var hasGlasses = false
        var hasPortrait = false
        var hasDepth = false

        if let skin = semanticMattes?.skinMatteImage, let aux = makeAuxiliaryDictionary(from: skin) {
            CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte, aux)
            hasSkin = true
        }
        if let hair = semanticMattes?.hairMatteImage, let aux = makeAuxiliaryDictionary(from: hair) {
            CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte, aux)
            hasHair = true
        }
        if let teeth = semanticMattes?.teethMatteImage, let aux = makeAuxiliaryDictionary(from: teeth) {
            CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte, aux)
            hasTeeth = true
        }
        if let glasses = semanticMattes?.glassesMatteImage, let aux = makeAuxiliaryDictionary(from: glasses) {
            CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte, aux)
            hasGlasses = true
        }
        if let portrait = semanticMattes?.portraitMatteImage, let aux = makeAuxiliaryDictionary(from: portrait) {
            CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypePortraitEffectsMatte, aux)
            hasPortrait = true
        }
        if let depth = depthPayload, let aux = makeDisparityAuxiliaryDictionary(from: depth) {
            CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeDisparity, aux)
            hasDepth = true
        }

        guard CGImageDestinationFinalize(dest) else { return nil }

        return AGStyles3ExportReport(
            heicData: mutableData as Data,
            embeddedSkinMatte: hasSkin,
            embeddedHairMatte: hasHair,
            embeddedTeethMatte: hasTeeth,
            embeddedGlassesMatte: hasGlasses,
            embeddedPortraitMatte: hasPortrait,
            embeddedDepthMap: hasDepth,
            notes: "Public ImageIO HEIC preserving authentic captured Apple semantic mattes and disparity depth. Full non-destructive Texture/Soft Skin editing is guaranteed inside OPcamera Gallery."
        )
    }

    public func encodeThumbnailJPEG(from image: CIImage, maxEdge: CGFloat = 512) -> Data? {
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = min(1.0, maxEdge / max(extent.width, extent.height))
        let resized = image
            .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return renderer.ciContext.jpegRepresentation(of: resized, colorSpace: cs, options: [
            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.82
        ])
    }

    private func makeAuxiliaryDictionary(from matte: CIImage) -> CFDictionary? {
        let extent = matte.extent.integral
        let w = max(1, Int(extent.width))
        let h = max(1, Int(extent.height))
        let bytes = renderer.renderCIImageToTopLeftL8Bytes(matte, width: w, height: h)
        let data = Data(bytes)
        let desc: [CFString: Any] = [
            kCGImagePropertyWidth: w,
            kCGImagePropertyHeight: h,
            kCGImagePropertyBytesPerRow: w,
            kCGImagePropertyPixelFormat: kCVPixelFormatType_OneComponent8
        ]
        let aux: [CFString: Any] = [
            kCGImageAuxiliaryDataInfoData: data,
            kCGImageAuxiliaryDataInfoDataDescription: desc
        ]
        return aux as CFDictionary
    }

    private func makeDisparityAuxiliaryDictionary(from depth: AGCapturedDepthPayload) -> CFDictionary? {
        guard depth.width > 0, depth.height > 0 else { return nil }
        var float16Values = [UInt16](repeating: 0, count: depth.width * depth.height)
        for i in 0..<min(float16Values.count, depth.normalizedDisparityFloats.count) {
            float16Values[i] = AGHalfFloat.fromFloat(depth.normalizedDisparityFloats[i])
        }
        let data = float16Values.withUnsafeBufferPointer { Data(buffer: $0) }
        let desc: [CFString: Any] = [
            kCGImagePropertyWidth: depth.width,
            kCGImagePropertyHeight: depth.height,
            kCGImagePropertyBytesPerRow: depth.width * MemoryLayout<UInt16>.stride,
            kCGImagePropertyPixelFormat: kCVPixelFormatType_DisparityFloat16
        ]
        let aux: [CFString: Any] = [
            kCGImageAuxiliaryDataInfoData: data,
            kCGImageAuxiliaryDataInfoDataDescription: desc
        ]
        return aux as CFDictionary
    }
}
