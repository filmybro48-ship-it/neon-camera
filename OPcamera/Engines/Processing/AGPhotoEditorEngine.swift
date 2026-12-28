import Foundation
@preconcurrency import CoreImage
@preconcurrency import Metal
import UIKit

public struct AGEditorRenderOutput: @unchecked Sendable {
    public let previewUIImage: UIImage
    public let heicData: Data?
    public let thumbnailData: Data?
    public let detectedFaceCount: Int
    public let usedAppleSkinMatte: Bool
    public let appliedGenuineDepth: Bool
}

public final class AGPhotoEditorEngine: @unchecked Sendable {
    private let renderer: AGMetalRenderer
    private let rawEngine: AGRAWEngine
    private let nightSightEngine: AGNightSightEngine
    private let portraitEngine: AGPortraitEngine
    private let skinSegEngine: AGSkinSegmentationEngine
    private let beautyEngine: AGBeautyEngine
    private let textureEngine: AGTextureEngine
    private let styles3Bridge: AGStyles3HEICBridge
    private let vaultEngine: AGPhotoLibraryEngine

    public init(
        renderer: AGMetalRenderer = .shared,
        vaultEngine: AGPhotoLibraryEngine = AGPhotoLibraryEngine()
    ) {
        self.renderer = renderer
        self.rawEngine = AGRAWEngine(renderer: renderer)
        self.nightSightEngine = AGNightSightEngine(renderer: renderer)
        self.portraitEngine = AGPortraitEngine(renderer: renderer)
        self.skinSegEngine = AGSkinSegmentationEngine(renderer: renderer)
        self.beautyEngine = AGBeautyEngine(renderer: renderer)
        self.textureEngine = AGTextureEngine(renderer: renderer)
        self.styles3Bridge = AGStyles3HEICBridge(renderer: renderer)
        self.vaultEngine = vaultEngine
    }

    public func render(
        manifest: AGCaptureManifestV4,
        recipe: AGEditRecipeV4,
        forExport: Bool
    ) throws -> AGEditorRenderOutput {
        let maxPreviewDim: Int? = forExport ? nil : 1600
        let depthPayload = vaultEngine.loadDepthPayload(for: manifest)
        let semanticMattes = vaultEngine.loadSemanticMattes(for: manifest)

        var workingTex: MTLTexture
        var usedRawDirectDevelopment = false

        if manifest.photoProcessingMode == .processZeroRAW,
           let rawData = vaultEngine.loadPrimaryOriginalRAWData(for: manifest) {
            let devOpts = AGRAWDevelopmentOptions.fromRecipe(recipe, scaleFactor: 1.0)
            let (tex, _) = try rawEngine.developDNGToLinearTexture(rawData, options: devOpts, maxDimension: maxPreviewDim)
            workingTex = tex
            usedRawDirectDevelopment = true
        } else if let masterTex = vaultEngine.loadWorkingMasterLinearTexture(for: manifest) {
            workingTex = masterTex
        } else if let rawData = vaultEngine.loadPrimaryOriginalRAWData(for: manifest) {
            let devOpts = AGRAWDevelopmentOptions.fromRecipe(recipe, scaleFactor: 1.0)
            let (tex, _) = try rawEngine.developDNGToLinearTexture(rawData, options: devOpts, maxDimension: maxPreviewDim)
            workingTex = tex
            usedRawDirectDevelopment = true
        } else if let heicData = vaultEngine.loadRenderedHEICData(for: manifest),
                  let ci = CIImage(data: heicData, options: [.applyOrientationProperty: true]) {
            workingTex = try renderer.renderCIImageToTexture(ci, pixelFormat: .rgba16Float)
        } else {
            throw AGVaultError.corruptedAsset(manifest.id, "No readable RAW, linear master, or HEIC found.")
        }

        if !usedRawDirectDevelopment {
            if recipe.luminanceNoiseReduction > 0.01 || recipe.chromaNoiseReduction > 0.01 {
                let nr = max(recipe.luminanceNoiseReduction, recipe.chromaNoiseReduction)
                workingTex = try nightSightEngine.applyChromaFirstDenoise(src: workingTex, strength: nr, mergedFrameCount: max(1, manifest.actualMergedFrameCount))
            }

            let needsTone = abs(recipe.exposureEV) > 0.005 ||
                abs(recipe.brightness) > 0.005 ||
                abs(recipe.shadows) > 0.005 ||
                abs(recipe.highlights) > 0.005 ||
                abs(recipe.contrast) > 0.005 ||
                abs(recipe.warmthKelvinOffset) > 5.0 ||
                abs(recipe.tint) > 0.5 ||
                abs(recipe.colorVibrance) > 0.005 ||
                recipe.hdrToneMapStrength > 0.005

            if needsTone {
                let expMul = pow(2.0, recipe.exposureEV) * (1.0 + recipe.brightness * 0.6)
                workingTex = try nightSightEngine.applyNaturalToneAndColor(
                    src: workingTex,
                    exposureMultiplier: expMul,
                    shadowLift: max(0.0, recipe.shadows),
                    highlightCompress: max(0.0, -recipe.highlights),
                    contrast: recipe.contrast,
                    localToneStrength: recipe.hdrToneMapStrength,
                    warmthShift: recipe.warmthKelvinOffset / 10000.0,
                    tintShift: recipe.tint / 200.0,
                    vibrance: recipe.colorVibrance
                )
            }
        } else if abs(recipe.brightness) > 0.005 || abs(recipe.highlights) > 0.005 || abs(recipe.colorVibrance) > 0.005 {
            workingTex = try nightSightEngine.applyNaturalToneAndColor(
                src: workingTex,
                exposureMultiplier: 1.0 + recipe.brightness * 0.6,
                shadowLift: 0.0,
                highlightCompress: max(0.0, -recipe.highlights),
                contrast: 0.0,
                localToneStrength: 0.0,
                warmthShift: 0.0,
                tintShift: 0.0,
                vibrance: recipe.colorVibrance
            )
        }

        var appliedDepth = false
        if let depthPayload, recipe.portraitBlurEnabled, recipe.portraitBlurStrength > 0.005 {
            workingTex = try portraitEngine.applyDepthAwareBokeh(
                sourceTexture: workingTex,
                depthPayload: depthPayload,
                recipe: recipe
            )
            appliedDepth = true
        }

        var detectedFaces = 0
        var usedAppleSkin = false
        let needsSkinOrTexture = recipe.faceSmoothingMode != .off ||
            recipe.blemishSoftening > 0.001 ||
            recipe.rednessReduction > 0.001 ||
            abs(recipe.skinBrightness) > 0.001 ||
            abs(recipe.skinToneShift) > 0.001 ||
            recipe.texturePreset != .standard ||
            recipe.glowAmount > 0.001 ||
            recipe.filmGrainAmount > 0.001 ||
            recipe.sharpness > 0.001

        if needsSkinOrTexture, let ciForMask = renderer.makeCIImage(from: workingTex) {
            let masks = try skinSegEngine.buildMasks(for: ciForMask, semanticMattes: semanticMattes)
            detectedFaces = masks.detectedFaceCount
            usedAppleSkin = masks.usedAppleSemanticSkinMatte
            workingTex = try beautyEngine.applySkinProcessing(sourceTexture: workingTex, masks: masks, recipe: recipe)
            workingTex = try textureEngine.applyTextureAndGrain(sourceTexture: workingTex, masks: masks, recipe: recipe)
        }

        guard let finalCI = renderer.makeCIImage(from: workingTex) else {
            throw AGMetalError.commandEncodingFailed
        }

        let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let cgImg = renderer.ciContext.createCGImage(finalCI, from: finalCI.extent, format: .RGBA8, colorSpace: displayP3) else {
            throw AGMetalError.commandEncodingFailed
        }
        let uiImage = UIImage(cgImage: cgImg)

        var exportedHEIC: Data? = nil
        var thumbData: Data? = nil
        if forExport {
            let exifData = vaultEngine.loadEXIFData(for: manifest)
            exportedHEIC = styles3Bridge.encodeHEICPreservingAuthenticAuxiliaries(
                renderedImage: finalCI,
                exifPropertiesData: exifData,
                depthPayload: depthPayload,
                semanticMattes: semanticMattes
            )?.heicData
            thumbData = styles3Bridge.encodeThumbnailJPEG(from: finalCI)
        }

        return AGEditorRenderOutput(
            previewUIImage: uiImage,
            heicData: exportedHEIC,
            thumbnailData: thumbData,
            detectedFaceCount: detectedFaces,
            usedAppleSkinMatte: usedAppleSkin,
            appliedGenuineDepth: appliedDepth
        )
    }

    public func renderOriginalBaselinePreview(manifest: AGCaptureManifestV4) throws -> UIImage {
        let out = try render(manifest: manifest, recipe: .processZeroNeutral, forExport: false)
        return out.previewUIImage
    }
}
