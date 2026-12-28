import Foundation
@preconcurrency import Metal

public final class AGTextureEngine: @unchecked Sendable {
    private let renderer: AGMetalRenderer

    private struct TexturePresetParams {
        var presetIndex: Int32
        var textureIntensity: Float
        var porePreservation: Float
        var glowAmount: Float
        var filmGrainAmount: Float
        var sharpnessAmount: Float
        var seed: Float
        var pad0: Float = 0
    }

    public init(renderer: AGMetalRenderer = .shared) {
        self.renderer = renderer
    }

    public func applyTextureAndGrain(
        sourceTexture: MTLTexture,
        masks: AGSkinProtectionMasks,
        recipe: AGEditRecipeV4,
        deterministicSeed: Float = 42.0
    ) throws -> MTLTexture {
        let presetIdx: Int32
        switch recipe.texturePreset {
        case .standard: presetIdx = 0
        case .softSkin: presetIdx = 1
        case .naturalTexture: presetIdx = 2
        case .fineDetail: presetIdx = 3
        case .glow: presetIdx = 4
        case .film: presetIdx = 5
        }

        let isNoOp = (presetIdx == 0 || recipe.textureIntensity <= 0.001) &&
            recipe.glowAmount <= 0.001 &&
            recipe.filmGrainAmount <= 0.001 &&
            recipe.sharpness <= 0.001

        guard !isNoOp else { return sourceTexture }

        let pipe = try renderer.computePipeline(named: "texture_and_grain_shader")
        let dst = try renderer.makeTexture(width: sourceTexture.width, height: sourceTexture.height, pixelFormat: .rgba16Float)

        var params = TexturePresetParams(
            presetIndex: presetIdx,
            textureIntensity: max(0.0, min(1.0, recipe.textureIntensity)),
            porePreservation: max(0.0, min(1.0, recipe.porePreservation)),
            glowAmount: max(0.0, min(1.0, recipe.glowAmount)),
            filmGrainAmount: max(0.0, min(1.0, recipe.filmGrainAmount)),
            sharpnessAmount: max(0.0, min(1.0, recipe.sharpness)),
            seed: deterministicSeed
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
        enc.setBytes(&params, length: MemoryLayout<TexturePresetParams>.stride, index: 0)
        renderer.dispatch2D(pipeline: pipe, width: sourceTexture.width, height: sourceTexture.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()

        return dst
    }
}
