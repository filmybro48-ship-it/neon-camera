import Foundation
@preconcurrency import Metal

public struct AGNightSightExposurePlan: Sendable, Equatable {
    public let frameCount: Int
    public let perFrameDurationSeconds: Double
    public let targetISO: Float
    public let estimatedTotalCaptureSeconds: Double
    public let stability: AGMotionStability
}

public final class AGNightSightEngine: @unchecked Sendable {
    private let renderer: AGMetalRenderer
    private let fusionEngine: AGHDRFusionEngine

    private struct ChromaDenoiseParams {
        var lumaStrength: Float
        var chromaStrength: Float
        var edgeSensitivity: Float
        var detailPreservation: Float
    }

    private struct LocalToneMapParams {
        var exposureMultiplier: Float
        var shadowLift: Float
        var highlightCompress: Float
        var contrast: Float
        var localToneStrength: Float
        var warmthShift: Float
        var tintShift: Float
        var vibrance: Float
    }

    public init(renderer: AGMetalRenderer = .shared, fusionEngine: AGHDRFusionEngine = AGHDRFusionEngine()) {
        self.renderer = renderer
        self.fusionEngine = fusionEngine
    }

    public func planExposure(
        settings: AGNightSightSettings,
        capabilities: AGCameraHardwareCapabilities,
        currentDeviceISO: Float,
        currentDeviceDurationSeconds: Double,
        motionStability: AGMotionStability
    ) -> AGNightSightExposurePlan {
        let validCounts = capabilities.selectableFrameCounts(for: .nightSight, processing: .hdrPlus)
        let clampedCount = validCounts.min(by: { abs($0 - settings.frameCount) < abs($1 - settings.frameCount) }) ?? max(1, settings.frameCount)

        let targetDuration: Double
        let targetISO: Float

        switch settings.exposureMode {
        case .manual:
            targetDuration = capabilities.clampExposureDuration(settings.manualExposureDurationSeconds)
            targetISO = capabilities.clampISO(settings.manualISO ?? currentDeviceISO)
        case .automatic:
            let stabilityCap = motionStability.recommendedMaxShutterSeconds
            let desiredDuration = min(stabilityCap, max(currentDeviceDurationSeconds * 1.8, 1.0 / 12.0))
            targetDuration = capabilities.clampExposureDuration(desiredDuration)

            let durationGain = max(1.0, targetDuration / max(1e-5, currentDeviceDurationSeconds))
            let loweredISO = currentDeviceISO / Float(sqrt(durationGain))
            targetISO = capabilities.clampISO(max(capabilities.minISO, loweredISO))
        }

        let estTotal = Double(clampedCount) * (targetDuration + 0.18)
        return AGNightSightExposurePlan(
            frameCount: clampedCount,
            perFrameDurationSeconds: targetDuration,
            targetISO: targetISO,
            estimatedTotalCaptureSeconds: estTotal,
            stability: motionStability
        )
    }

    public func processNightSightBurst(
        frames: [AGCapturedRAWFrame],
        settings: AGNightSightSettings,
        thermalState: ProcessInfo.ThermalState,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws -> AGFusionResult {
        let fusion = try fusionEngine.fuseRAWBurst(
            frames: frames,
            isHDREnhanced: false,
            thermalState: thermalState,
            ghostSensitivity: 1.35,
            onProgress: onProgress
        )

        onProgress?("Running chroma-first night denoising")
        let denoisedTex = try applyChromaFirstDenoise(
            src: fusion.mergedLinearTexture,
            strength: settings.noiseReductionStrength,
            mergedFrameCount: fusion.mergedFrameCount
        )

        onProgress?("Applying natural night tone mapping")
        let toneMappedTex = try applyNaturalToneAndColor(
            src: denoisedTex,
            exposureMultiplier: 1.08,
            shadowLift: 0.34,
            highlightCompress: 0.62,
            contrast: 0.08,
            localToneStrength: 0.48,
            warmthShift: 0.0,
            tintShift: 0.0,
            vibrance: 0.12
        )

        return AGFusionResult(
            mergedLinearTexture: toneMappedTex,
            referenceFrameIndex: fusion.referenceFrameIndex,
            mergedFrameCount: fusion.mergedFrameCount,
            pipelinePath: fusion.pipelinePath,
            frameTelemetry: fusion.frameTelemetry
        )
    }

    public func applyChromaFirstDenoise(
        src: MTLTexture,
        strength: Float,
        mergedFrameCount: Int
    ) throws -> MTLTexture {
        let clamped = max(0.0, min(1.0, strength))
        guard clamped > 0.01 else { return src }

        let pipe = try renderer.computePipeline(named: "night_sight_chroma_luma_denoise")
        let dst = try renderer.makeTexture(width: src.width, height: src.height, pixelFormat: .rgba16Float)

        let stackRelief = 1.0 / sqrt(Float(max(1, mergedFrameCount)))
        var params = ChromaDenoiseParams(
            lumaStrength: clamped * 0.55 * (0.45 + 0.55 * stackRelief),
            chromaStrength: min(0.95, clamped * 0.95 + 0.15),
            edgeSensitivity: 1.25,
            detailPreservation: 0.82
        )

        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }
        enc.setComputePipelineState(pipe)
        enc.setTexture(src, index: 0)
        enc.setTexture(dst, index: 1)
        enc.setBytes(&params, length: MemoryLayout<ChromaDenoiseParams>.stride, index: 0)
        renderer.dispatch2D(pipeline: pipe, width: src.width, height: src.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return dst
    }

    public func applyNaturalToneAndColor(
        src: MTLTexture,
        exposureMultiplier: Float,
        shadowLift: Float,
        highlightCompress: Float,
        contrast: Float,
        localToneStrength: Float,
        warmthShift: Float,
        tintShift: Float,
        vibrance: Float
    ) throws -> MTLTexture {
        let pipe = try renderer.computePipeline(named: "local_tone_map_filmic")
        let dst = try renderer.makeTexture(width: src.width, height: src.height, pixelFormat: .rgba16Float)

        var params = LocalToneMapParams(
            exposureMultiplier: exposureMultiplier,
            shadowLift: shadowLift,
            highlightCompress: highlightCompress,
            contrast: contrast,
            localToneStrength: localToneStrength,
            warmthShift: warmthShift,
            tintShift: tintShift,
            vibrance: vibrance
        )

        guard let cmdBuf = renderer.commandQueue?.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw AGMetalError.commandEncodingFailed
        }
        enc.setComputePipelineState(pipe)
        enc.setTexture(src, index: 0)
        enc.setTexture(dst, index: 1)
        enc.setBytes(&params, length: MemoryLayout<LocalToneMapParams>.stride, index: 0)
        renderer.dispatch2D(pipeline: pipe, width: src.width, height: src.height, encoder: enc)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        return dst
    }
}
