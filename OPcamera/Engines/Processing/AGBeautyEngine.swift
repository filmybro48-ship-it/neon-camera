import Foundation
@preconcurrency import Metal

public final class AGBeautyEngine: @unchecked Sendable {
    private let renderer: AGMetalRenderer

    private struct SkinFrequencyParams {
        var smoothingStrength: Float
        var blemishSoftening: Float
        var rednessReduction: Float
        var skinBrightness: Float
        var skinToneShift: Float
        var porePreservation: Float
        var bilateralSigmaSpace: Float
        var bilateralSigmaRange: Float
    }

    public init(renderer: AGMetalRenderer = .shared) {
        self.renderer = renderer
    }

    public func applySkinProcessing(
        sourceTexture: MTLTexture,
        masks: AGSkinProtectionMasks,
        recipe: AGEditRecipeV4
    ) throws -> MTLTexture {
        let effectiveSmoothing: Float
        switch recipe.faceSmoothingMode {
        case .off: effectiveSmoothing = 0.0
        case .natural: effectiveSmoothing = min(0.55, max(0.0, recipe.skinSmoothingIntensity))
        case .smooth: effectiveSmoothing = min(0.85, max(0.0, recipe.skinSmoothingIntensity))
        }

        let hasAnyAdjustment = effectiveSmoothing > 0.001 ||
            recipe.blemishSoftening > 0.001 ||
            recipe.rednessReduction > 0.001 ||
            abs(recipe.skinBrightness) > 0.001 ||
            abs(recipe.skinToneShift) > 0.001

        guard hasAnyAdjustment else { return sourceTexture }

        let pipe = try renderer.computePipeline(named: "skin_frequency_separation_guided")
        let dst = try renderer.makeTexture(width: sourceTexture.width, height: sourceTexture.height, pixelFormat: .rgba16Float)

        var params = SkinFrequencyParams(
            smoothingStrength: effectiveSmoothing,
            blemishSoftening: max(0.0, min(1.0, recipe.blemishSoftening)),
            rednessReduction: max(0.0, min(1.0, recipe.rednessReduction)),
            skinBrightness: max(-0.5, min(0.5, recipe.skinBrightness)),
            skinToneShift: max(-0.5, min(0.5, recipe.skinToneShift)),
            porePreservation: max(0.0, min(1.0, recipe.porePreservation)),
            bilateralSigmaSpace: 4.5,
            bilateralSigmaRange: 0.075
        )

        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }

        enc.setComputePipelineState(pipe)
        enc.setTexture(sourceTexture, index: 0)
        enc.setTexture(masks.skinMaskTexture, index: 1)
        enc.setTexture(masks.protectMaskTexture, index: 2)
        enc.setTexture(dst, index: 3)
        enc.setBytes(&params, length: MemoryLayout<SkinFrequencyParams>.stride, index: 0)
        renderer.dispatch2D(pipeline: pipe, width: sourceTexture.width, height: sourceTexture.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return dst
    }
}
