import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreImage
@preconcurrency import Metal

public enum AGCaptureError: Error, LocalizedError, Sendable {
    case busy
    case cancelled
    case timeout
    case rawUnsupportedOnActiveLens
    case noFramesCaptured
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case .busy: return "A capture is already in progress."
        case .cancelled: return "Capture cancelled by user."
        case .timeout: return "Camera capture timed out before completing."
        case .rawUnsupportedOnActiveLens: return "Genuine Bayer RAW is not supported on the active lens/format."
        case .noFramesCaptured: return "Camera did not deliver any valid frames."
        case .captureFailed(let reason): return "Capture failed: \(reason)"
        }
    }
}

public struct AGCaptureRequest: Sendable {
    public let captureID: UUID
    public let mode: AGCaptureMode
    public let photoProcessing: AGPhotoProcessingMode
    public let requestedFrameCount: Int
    public let nightSight: AGNightSightSettings
    public let portrait: AGPortraitSettings
    public let faceSmoothingMode: AGFaceSmoothingMode
    public let faceSmoothingIntensity: Float
    public let texturePreset: AGTexturePreset
    public let textureIntensity: Float
    public let porePreservation: Float
    public let filmGrainAmount: Float

    public init(
        captureID: UUID = UUID(),
        mode: AGCaptureMode,
        photoProcessing: AGPhotoProcessingMode,
        requestedFrameCount: Int,
        nightSight: AGNightSightSettings,
        portrait: AGPortraitSettings,
        faceSmoothingMode: AGFaceSmoothingMode,
        faceSmoothingIntensity: Float,
        texturePreset: AGTexturePreset,
        textureIntensity: Float,
        porePreservation: Float,
        filmGrainAmount: Float
    ) {
        self.captureID = captureID
        self.mode = mode
        self.photoProcessing = photoProcessing
        self.requestedFrameCount = requestedFrameCount
        self.nightSight = nightSight
        self.portrait = portrait
        self.faceSmoothingMode = faceSmoothingMode
        self.faceSmoothingIntensity = faceSmoothingIntensity
        self.texturePreset = texturePreset
        self.textureIntensity = textureIntensity
        self.porePreservation = porePreservation
        self.filmGrainAmount = filmGrainAmount
    }
}

/// Exactly-once, immediately-releasing AVCapturePhotoCaptureDelegate wrapper.
/// Releases captured photo memory and removes itself from activeDelegates immediately on completion.
private final class AGPhotoCaptureDelegateBox: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let uniqueID: Int64
    private let lock = NSLock()
    private var capturedPhotos: [AGUncheckedSendableBox<AVCapturePhoto>] = []
    private var continuation: CheckedContinuation<[AGUncheckedSendableBox<AVCapturePhoto>], Error>?
    private var onCleanup: (@Sendable () -> Void)?
    private var isResolved = false
    private let onPhotoReceived: (@Sendable (Int) -> Void)?

    init(
        uniqueID: Int64,
        continuation: CheckedContinuation<[AGUncheckedSendableBox<AVCapturePhoto>], Error>,
        onCleanup: @escaping @Sendable () -> Void,
        onPhotoReceived: (@Sendable (Int) -> Void)? = nil
    ) {
        self.uniqueID = uniqueID
        self.continuation = continuation
        self.onCleanup = onCleanup
        self.onPhotoReceived = onPhotoReceived
        super.init()
    }

    func resolveWithTimeout() {
        finish(result: .failure(AGCaptureError.timeout))
    }

    func resolveWithCancellation() {
        finish(result: .failure(AGCaptureError.cancelled))
    }

    private func finish(result: Result<[AGUncheckedSendableBox<AVCapturePhoto>], Error>) {
        lock.lock()
        guard !isResolved else {
            lock.unlock()
            return
        }
        isResolved = true
        let cont = continuation
        continuation = nil
        let cleanup = onCleanup
        onCleanup = nil
        capturedPhotos.removeAll()
        lock.unlock()

        cleanup?()

        switch result {
        case .success(let photos): cont?.resume(returning: photos)
        case .failure(let err): cont?.resume(throwing: err)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            finish(result: .failure(error))
            return
        }
        lock.lock()
        capturedPhotos.append(AGUncheckedSendableBox(photo))
        let count = capturedPhotos.count
        lock.unlock()
        onPhotoReceived?(count)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error {
            finish(result: .failure(error))
            return
        }
        lock.lock()
        let results = capturedPhotos
        lock.unlock()
        if results.isEmpty {
            finish(result: .failure(AGCaptureError.noFramesCaptured))
        } else {
            finish(result: .success(results))
        }
    }
}

public final class AGCaptureEngine: @unchecked Sendable {
    private let cameraEngine: AGCameraEngine
    private let renderer: AGMetalRenderer
    private let rawEngine: AGRAWEngine
    private let hdrEngine: AGHDRFusionEngine
    private let nightSightEngine: AGNightSightEngine
    private let portraitEngine: AGPortraitEngine
    private let skinSegEngine: AGSkinSegmentationEngine
    private let beautyEngine: AGBeautyEngine
    private let textureEngine: AGTextureEngine
    private let styles3Bridge: AGStyles3HEICBridge
    private let vaultEngine: AGPhotoLibraryEngine

    private let lock = NSLock()
    private var activeDelegates: [Int64: AGPhotoCaptureDelegateBox] = [:]
    private var activeCaptureID: UUID?
    private var isCancellationRequested = false

    public init(
        cameraEngine: AGCameraEngine,
        renderer: AGMetalRenderer = .shared,
        vaultEngine: AGPhotoLibraryEngine = AGPhotoLibraryEngine()
    ) {
        self.cameraEngine = cameraEngine
        self.renderer = renderer
        self.rawEngine = AGRAWEngine(renderer: renderer)
        self.hdrEngine = AGHDRFusionEngine(renderer: renderer, rawEngine: self.rawEngine)
        self.nightSightEngine = AGNightSightEngine(renderer: renderer, fusionEngine: self.hdrEngine)
        self.portraitEngine = AGPortraitEngine(renderer: renderer)
        self.skinSegEngine = AGSkinSegmentationEngine(renderer: renderer)
        self.beautyEngine = AGBeautyEngine(renderer: renderer)
        self.textureEngine = AGTextureEngine(renderer: renderer)
        self.styles3Bridge = AGStyles3HEICBridge(renderer: renderer)
        self.vaultEngine = vaultEngine
    }

    public func cancelActiveCapture() {
        lock.lock()
        isCancellationRequested = true
        let delegates = Array(activeDelegates.values)
        activeDelegates.removeAll()
        lock.unlock()

        for box in delegates {
            box.resolveWithCancellation()
        }
        cameraEngine.restoreContinuousAutoExposure()
    }

    public func executeCapture(
        request: AGCaptureRequest,
        capabilities: AGCameraHardwareCapabilities,
        onProgress: @escaping @Sendable (AGCaptureProgress) -> Void
    ) async throws -> AGCaptureManifestV4 {
        try acquireCaptureSlot(request.captureID)
        defer { releaseCaptureSlot() }

        let isPortraitNightSight = (request.mode == .portrait && request.portrait.nightSightEnabled)
        let isNightSightFlow = (request.mode == .nightSight) || isPortraitNightSight

        if isNightSightFlow {
            return try await runNightSightOrPortraitNightSight(
                request: request,
                capabilities: capabilities,
                includePortraitDepth: isPortraitNightSight,
                onProgress: onProgress
            )
        }

        switch request.mode {
        case .portrait:
            return try await runStandardPortraitCapture(request: request, capabilities: capabilities, onProgress: onProgress)
        case .photo:
            switch request.photoProcessing {
            case .standardProcessed:
                return try await runStandardProcessedPhoto(request: request, capabilities: capabilities, onProgress: onProgress)
            case .processZeroRAW:
                return try await runProcessZeroRAW(request: request, capabilities: capabilities, onProgress: onProgress)
            case .hdrPlus:
                return try await runMultiFrameHDR(request: request, capabilities: capabilities, isEnhanced: false, onProgress: onProgress)
            case .hdrEnhanced:
                return try await runMultiFrameHDR(request: request, capabilities: capabilities, isEnhanced: true, onProgress: onProgress)
            }
        case .nightSight:
            return try await runNightSightOrPortraitNightSight(
                request: request,
                capabilities: capabilities,
                includePortraitDepth: false,
                onProgress: onProgress
            )
        }
    }

    private func runStandardProcessedPhoto(
        request: AGCaptureRequest,
        capabilities: AGCameraHardwareCapabilities,
        onProgress: @escaping @Sendable (AGCaptureProgress) -> Void
    ) async throws -> AGCaptureManifestV4 {
        onProgress(AGCaptureProgress(captureID: request.captureID, phase: .capturingRAW, capturedFrames: 0, requestedFrames: 1, canCancel: true, statusMessage: "Capturing processed photo"))

        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        settings.photoQualityPrioritization = .quality
        if !cameraEngine.photoOutput.enabledSemanticSegmentationMatteTypes.isEmpty {
            settings.enabledSemanticSegmentationMatteTypes = cameraEngine.photoOutput.enabledSemanticSegmentationMatteTypes
        }

        let boxes = try await capturePhotoSettings(AGUncheckedSendableBox(settings), timeoutSeconds: 15)
        guard let photo = boxes.first?.value, let heicData = photo.fileDataRepresentation() else {
            throw AGCaptureError.noFramesCaptured
        }

        let exifData = serializeMetadata(photo.metadata)
        let semanticMattes = extractSemanticMattes(from: photo)
        let recipe = buildInitialRecipe(from: request, isProcessZero: false, enablePortraitBlur: false)
        guard let baseCI = CIImage(data: heicData, options: [.applyOrientationProperty: true]) else {
            throw AGCaptureError.captureFailed("Unable to decode captured HEIC")
        }

        let baseTex = try renderer.renderCIImageToTexture(baseCI, pixelFormat: .rgba16Float)
        let processedTex = try applySkinAndTextureOnTexture(baseTex, semanticMattes: semanticMattes, recipe: recipe)
        let renderedCI = renderer.makeCIImage(from: processedTex) ?? baseCI

        let exportHEIC = styles3Bridge.encodeHEICPreservingAuthenticAuxiliaries(
            renderedImage: renderedCI,
            exifPropertiesData: exifData,
            depthPayload: nil,
            semanticMattes: semanticMattes
        )?.heicData ?? heicData

        onProgress(AGCaptureProgress(captureID: request.captureID, phase: .savingVault, capturedFrames: 1, requestedFrames: 1, mergedFrames: 1, canCancel: false, statusMessage: "Saving to Vault"))

        return try vaultEngine.saveCaptureBundle(
            captureID: request.captureID,
            captureMode: .photo,
            photoProcessingMode: .standardProcessed,
            nightSightActive: false,
            capabilities: capabilities,
            requestedFrameCount: 1,
            rawFrames: [],
            referenceFrameIndex: 0,
            mergedFrameCount: 1,
            fusionPipelinePath: .appleProcessed,
            motionStability: cameraEngine.motionAnalyzer.currentStamp().stability,
            workingMasterTexture: baseTex,
            renderedHEICData: exportHEIC,
            depthPayload: nil,
            semanticMattes: semanticMattes,
            exifPropertiesData: exifData,
            frameTelemetry: [],
            recipe: recipe
        )
    }

    private func runProcessZeroRAW(
        request: AGCaptureRequest,
        capabilities: AGCameraHardwareCapabilities,
        onProgress: @escaping @Sendable (AGCaptureProgress) -> Void
    ) async throws -> AGCaptureManifestV4 {
        guard let bayerFmt = capabilities.preferredBayerRawPixelFormat,
              AGRAWEngine.isValidBayerRAWFormat(bayerFmt) else {
            throw AGCaptureError.rawUnsupportedOnActiveLens
        }

        onProgress(AGCaptureProgress(captureID: request.captureID, phase: .capturingRAW, capturedFrames: 0, requestedFrames: 1, canCancel: true, statusMessage: "Capturing Process Zero Bayer RAW"))

        let settings = AVCapturePhotoSettings(rawPixelFormatType: bayerFmt)
        settings.photoQualityPrioritization = .quality

        let motionStamp = cameraEngine.motionAnalyzer.currentStamp()
        let readings = cameraEngine.currentExposureReadings()
        let boxes = try await capturePhotoSettings(AGUncheckedSendableBox(settings), timeoutSeconds: 18)

        guard let photo = boxes.first?.value, let dngData = photo.fileDataRepresentation() else {
            throw AGCaptureError.noFramesCaptured
        }

        let exifData = serializeMetadata(photo.metadata)
        let capturedFrame = AGCapturedRAWFrame(
            frameIndex: 0,
            dngData: dngData,
            isGenuineBayerDNG: true,
            bayerPixelBuffer: photo.pixelBuffer,
            exposureDurationSeconds: readings.durationSeconds,
            iso: readings.iso,
            exposureBiasEV: 0,
            pixelFormat: bayerFmt,
            motionStamp: motionStamp,
            timestampSeconds: CMTimeGetSeconds(photo.timestamp)
        )

        let neutralCI = try rawEngine.developDNGToCIImage(dngData, options: .processZeroNeutral)
        let heicReport = styles3Bridge.encodeHEICPreservingAuthenticAuxiliaries(
            renderedImage: neutralCI,
            exifPropertiesData: exifData,
            depthPayload: nil,
            semanticMattes: nil
        )

        let info = rawEngine.inspectDNG(dngData)
        let frameInfo = AGFrameExposureInfo(
            frameIndex: 0,
            filename: "frame_00.dng",
            exposureDurationSeconds: readings.durationSeconds,
            iso: readings.iso,
            exposureBiasEV: 0,
            pixelFormatFourCC: agFourCCString(bayerFmt),
            width: info.width,
            height: info.height,
            sharpnessScore: 1.0,
            gyroAngularVelocityRadPerSec: motionStamp.angularVelocityRadPerSec,
            includedInMerge: true,
            timestampSeconds: capturedFrame.timestampSeconds
        )

        onProgress(AGCaptureProgress(captureID: request.captureID, phase: .savingVault, capturedFrames: 1, requestedFrames: 1, mergedFrames: 1, canCancel: false, statusMessage: "Preserving untouched DNG in Vault"))

        return try vaultEngine.saveCaptureBundle(
            captureID: request.captureID,
            captureMode: .photo,
            photoProcessingMode: .processZeroRAW,
            nightSightActive: false,
            capabilities: capabilities,
            requestedFrameCount: 1,
            rawFrames: [capturedFrame],
            referenceFrameIndex: 0,
            mergedFrameCount: 1,
            fusionPipelinePath: .singleFrameProcessZero,
            motionStability: motionStamp.stability,
            workingMasterTexture: nil,
            renderedHEICData: heicReport?.heicData,
            depthPayload: nil,
            semanticMattes: nil,
            exifPropertiesData: exifData,
            frameTelemetry: [frameInfo],
            recipe: .processZeroNeutral
        )
    }

    private func runMultiFrameHDR(
        request: AGCaptureRequest,
        capabilities: AGCameraHardwareCapabilities,
        isEnhanced: Bool,
        onProgress: @escaping @Sendable (AGCaptureProgress) -> Void
    ) async throws -> AGCaptureManifestV4 {
        guard let bayerFmt = capabilities.preferredBayerRawPixelFormat,
              AGRAWEngine.isValidBayerRAWFormat(bayerFmt) else {
            throw AGCaptureError.rawUnsupportedOnActiveLens
        }

        let targetCount = max(3, request.requestedFrameCount)
        let evSchedule = buildEVSchedule(count: targetCount, isEnhanced: isEnhanced)
        let frames = try await captureSequentialOrBracketedStillBurst(
            bayerFormat: bayerFmt,
            evSchedule: evSchedule,
            manualDurationSeconds: nil,
            manualISO: nil,
            capabilities: capabilities,
            captureID: request.captureID,
            onProgress: onProgress
        )

        try checkCancelled()
        onProgress(AGCaptureProgress(
            captureID: request.captureID,
            phase: .aligningFrames,
            capturedFrames: frames.count,
            requestedFrames: targetCount,
            canCancel: true,
            statusMessage: "Aligning \(frames.count) Bayer RAW frames"
        ))

        let fusion = try hdrEngine.fuseRAWBurst(
            frames: frames,
            isHDREnhanced: isEnhanced,
            thermalState: ProcessInfo.processInfo.thermalState,
            ghostSensitivity: isEnhanced ? 1.25 : 1.15
        ) { msg in
            onProgress(AGCaptureProgress(
                captureID: request.captureID,
                phase: .mergingSensorData,
                capturedFrames: frames.count,
                requestedFrames: targetCount,
                canCancel: false,
                statusMessage: msg
            ))
        }

        onProgress(AGCaptureProgress(
            captureID: request.captureID,
            phase: .applyingPortraitAndSkin,
            capturedFrames: frames.count,
            requestedFrames: targetCount,
            mergedFrames: fusion.mergedFrameCount,
            canCancel: false,
            statusMessage: "Developing merged linear master"
        ))

        let toneMapped = try nightSightEngine.applyNaturalToneAndColor(
            src: fusion.mergedLinearTexture,
            exposureMultiplier: 1.0,
            shadowLift: isEnhanced ? 0.36 : 0.20,
            highlightCompress: isEnhanced ? 0.72 : 0.42,
            contrast: 0.06,
            localToneStrength: isEnhanced ? 0.55 : 0.35,
            warmthShift: 0.0,
            tintShift: 0.0,
            vibrance: 0.10
        )

        let recipe = buildInitialRecipe(from: request, isProcessZero: false, enablePortraitBlur: false)
        let processedTex = try applySkinAndTextureOnTexture(toneMapped, semanticMattes: nil, recipe: recipe)
        let renderedCI = renderer.makeCIImage(from: processedTex) ?? CIImage()
        let heicReport = styles3Bridge.encodeHEICPreservingAuthenticAuxiliaries(
            renderedImage: renderedCI,
            exifPropertiesData: nil,
            depthPayload: nil,
            semanticMattes: nil
        )

        onProgress(AGCaptureProgress(
            captureID: request.captureID,
            phase: .savingVault,
            capturedFrames: frames.count,
            requestedFrames: targetCount,
            mergedFrames: fusion.mergedFrameCount,
            canCancel: false,
            statusMessage: "Saving all \(frames.count) RAW frames & linear master"
        ))

        return try vaultEngine.saveCaptureBundle(
            captureID: request.captureID,
            captureMode: .photo,
            photoProcessingMode: isEnhanced ? .hdrEnhanced : .hdrPlus,
            nightSightActive: false,
            capabilities: capabilities,
            requestedFrameCount: targetCount,
            rawFrames: frames.filter { $0.isGenuineBayerDNG },
            referenceFrameIndex: fusion.referenceFrameIndex,
            mergedFrameCount: fusion.mergedFrameCount,
            fusionPipelinePath: fusion.pipelinePath,
            motionStability: cameraEngine.motionAnalyzer.currentStamp().stability,
            workingMasterTexture: fusion.mergedLinearTexture,
            renderedHEICData: heicReport?.heicData,
            depthPayload: nil,
            semanticMattes: nil,
            exifPropertiesData: nil,
            frameTelemetry: fusion.frameTelemetry,
            recipe: recipe
        )
    }

    private func runStandardPortraitCapture(
        request: AGCaptureRequest,
        capabilities: AGCameraHardwareCapabilities,
        onProgress: @escaping @Sendable (AGCaptureProgress) -> Void
    ) async throws -> AGCaptureManifestV4 {
        onProgress(AGCaptureProgress(captureID: request.captureID, phase: .capturingRAW, capturedFrames: 0, requestedFrames: 1, canCancel: true, statusMessage: "Capturing Portrait with Apple Depth"))

        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        settings.photoQualityPrioritization = .quality
        if cameraEngine.photoOutput.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
        }
        if cameraEngine.photoOutput.isPortraitEffectsMatteDeliveryEnabled {
            settings.isPortraitEffectsMatteDeliveryEnabled = true
        }
        if !cameraEngine.photoOutput.enabledSemanticSegmentationMatteTypes.isEmpty {
            settings.enabledSemanticSegmentationMatteTypes = cameraEngine.photoOutput.enabledSemanticSegmentationMatteTypes
        }

        let boxes = try await capturePhotoSettings(AGUncheckedSendableBox(settings), timeoutSeconds: 18)
        guard let photo = boxes.first?.value, let heicData = photo.fileDataRepresentation() else {
            throw AGCaptureError.noFramesCaptured
        }

        let exifData = serializeMetadata(photo.metadata)
        let semanticMattes = extractSemanticMattes(from: photo)
        let depthPayload = photo.depthData.flatMap {
            portraitEngine.extractDepthPayload(
                from: $0,
                portraitMatte: photo.portraitEffectsMatte,
                timestampSeconds: CMTimeGetSeconds(photo.timestamp)
            )
        }

        guard let baseCI = CIImage(data: heicData, options: [.applyOrientationProperty: true]) else {
            throw AGCaptureError.captureFailed("Unable to decode Portrait HEIC")
        }
        let baseTex = try renderer.renderCIImageToTexture(baseCI, pixelFormat: .rgba16Float)
        let recipe = buildInitialRecipe(from: request, isProcessZero: false, enablePortraitBlur: depthPayload != nil)

        var workingTex = baseTex
        if let depthPayload {
            workingTex = try portraitEngine.applyDepthAwareBokeh(sourceTexture: workingTex, depthPayload: depthPayload, recipe: recipe)
        }
        workingTex = try applySkinAndTextureOnTexture(workingTex, semanticMattes: semanticMattes, recipe: recipe)

        let finalCI = renderer.makeCIImage(from: workingTex) ?? baseCI
        let heicReport = styles3Bridge.encodeHEICPreservingAuthenticAuxiliaries(
            renderedImage: finalCI,
            exifPropertiesData: exifData,
            depthPayload: depthPayload,
            semanticMattes: semanticMattes
        )

        return try vaultEngine.saveCaptureBundle(
            captureID: request.captureID,
            captureMode: .portrait,
            photoProcessingMode: .standardProcessed,
            nightSightActive: false,
            capabilities: capabilities,
            requestedFrameCount: 1,
            rawFrames: [],
            referenceFrameIndex: 0,
            mergedFrameCount: 1,
            fusionPipelinePath: .appleProcessed,
            motionStability: cameraEngine.motionAnalyzer.currentStamp().stability,
            workingMasterTexture: baseTex,
            renderedHEICData: heicReport?.heicData ?? heicData,
            depthPayload: depthPayload,
            semanticMattes: semanticMattes,
            exifPropertiesData: exifData,
            frameTelemetry: [],
            recipe: recipe
        )
    }

    private func runNightSightOrPortraitNightSight(
        request: AGCaptureRequest,
        capabilities: AGCameraHardwareCapabilities,
        includePortraitDepth: Bool,
        onProgress: @escaping @Sendable (AGCaptureProgress) -> Void
    ) async throws -> AGCaptureManifestV4 {
        // Use genuine Bayer RAW whenever exposed on active lens; ONLY on depth-only virtual/front lenses
        // without Bayer RAW, fall back honestly to multi-frame linear RGBA16Float still stacking (never video!).
        let validBayerFmt = capabilities.preferredBayerRawPixelFormat.flatMap {
            AGRAWEngine.isValidBayerRAWFormat($0) ? $0 : nil
        }

        let liveReadings = cameraEngine.currentExposureReadings()
        let motionStamp = cameraEngine.motionAnalyzer.currentStamp()
        let plan = nightSightEngine.planExposure(
            settings: request.nightSight,
            capabilities: capabilities,
            currentDeviceISO: liveReadings.iso,
            currentDeviceDurationSeconds: liveReadings.durationSeconds,
            motionStability: motionStamp.stability
        )

        let evSchedule = Array(repeating: Float(0.0), count: plan.frameCount)
        let frames = try await captureSequentialOrBracketedStillBurst(
            bayerFormat: validBayerFmt,
            evSchedule: evSchedule,
            manualDurationSeconds: plan.perFrameDurationSeconds,
            manualISO: plan.targetISO,
            capabilities: capabilities,
            captureID: request.captureID,
            onProgress: onProgress
        )

        try checkCancelled()

        var depthPayload: AGCapturedDepthPayload? = nil
        var depthMotionStamp: AGMotionStamp = cameraEngine.motionAnalyzer.currentStamp()
        var semanticMattes: AGSemanticMatteBundle? = nil

        if includePortraitDepth {
            onProgress(AGCaptureProgress(
                captureID: request.captureID,
                phase: .capturingCompanionDepth,
                capturedFrames: frames.count,
                requestedFrames: plan.frameCount,
                canCancel: true,
                statusMessage: "Capturing synchronized Apple Depth & Mattes"
            ))

            if cameraEngine.photoOutput.isDepthDataDeliveryEnabled {
                let depthSettings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                depthSettings.photoQualityPrioritization = .balanced
                depthSettings.isDepthDataDeliveryEnabled = true
                if cameraEngine.photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                    depthSettings.isPortraitEffectsMatteDeliveryEnabled = true
                }
                if !cameraEngine.photoOutput.enabledSemanticSegmentationMatteTypes.isEmpty {
                    depthSettings.enabledSemanticSegmentationMatteTypes = cameraEngine.photoOutput.enabledSemanticSegmentationMatteTypes
                }

                depthMotionStamp = cameraEngine.motionAnalyzer.currentStamp()
                if let depthBoxes = try? await capturePhotoSettings(AGUncheckedSendableBox(depthSettings), timeoutSeconds: 10),
                   let depthPhoto = depthBoxes.first?.value {
                    semanticMattes = extractSemanticMattes(from: depthPhoto)
                    if let avDepth = depthPhoto.depthData {
                        depthPayload = portraitEngine.extractDepthPayload(
                            from: avDepth,
                            portraitMatte: depthPhoto.portraitEffectsMatte,
                            timestampSeconds: CMTimeGetSeconds(depthPhoto.timestamp)
                        )
                    }
                }
            }

            if depthPayload == nil, let firstFrame = frames.first,
               let nearest = cameraEngine.nearestCompanionDepthSample(to: firstFrame.timestampSeconds) {
                depthMotionStamp = nearest.motionStamp
                depthPayload = portraitEngine.extractDepthPayload(
                    from: nearest.depthData,
                    portraitMatte: nil,
                    timestampSeconds: nearest.timestampSeconds
                )
            }
        }

        let fusion = try nightSightEngine.processNightSightBurst(
            frames: frames,
            settings: request.nightSight,
            thermalState: ProcessInfo.processInfo.thermalState
        ) { msg in
            onProgress(AGCaptureProgress(
                captureID: request.captureID,
                phase: .denoisingAndToneMapping,
                capturedFrames: frames.count,
                requestedFrames: plan.frameCount,
                canCancel: false,
                statusMessage: msg
            ))
        }

        if let payload = depthPayload, fusion.referenceFrameIndex < frames.count {
            let refStamp = frames[fusion.referenceFrameIndex].motionStamp
            depthPayload = portraitEngine.alignCompanionDepthToReference(
                payload: payload,
                depthMotionStamp: depthMotionStamp,
                referenceMotionStamp: refStamp
            )
        }

        let recipe = buildInitialRecipe(
            from: request,
            isProcessZero: false,
            enablePortraitBlur: includePortraitDepth && depthPayload != nil
        )

        onProgress(AGCaptureProgress(
            captureID: request.captureID,
            phase: .applyingPortraitAndSkin,
            capturedFrames: frames.count,
            requestedFrames: plan.frameCount,
            mergedFrames: fusion.mergedFrameCount,
            canCancel: false,
            statusMessage: includePortraitDepth ? "Applying Depth Portrait + Skin Retouching" : "Applying Night Sight Retouching"
        ))

        var outputTex = fusion.mergedLinearTexture
        if includePortraitDepth, let depthPayload {
            outputTex = try portraitEngine.applyDepthAwareBokeh(sourceTexture: outputTex, depthPayload: depthPayload, recipe: recipe)
        }
        if request.nightSight.applyFaceRetouching || request.faceSmoothingMode != .off || request.texturePreset != .standard {
            outputTex = try applySkinAndTextureOnTexture(outputTex, semanticMattes: semanticMattes, recipe: recipe)
        }

        let finalCI = renderer.makeCIImage(from: outputTex) ?? CIImage()
        let heicReport = styles3Bridge.encodeHEICPreservingAuthenticAuxiliaries(
            renderedImage: finalCI,
            exifPropertiesData: nil,
            depthPayload: depthPayload,
            semanticMattes: semanticMattes
        )

        onProgress(AGCaptureProgress(
            captureID: request.captureID,
            phase: .savingVault,
            capturedFrames: frames.count,
            requestedFrames: plan.frameCount,
            mergedFrames: fusion.mergedFrameCount,
            canCancel: false,
            statusMessage: "Saving source stack, depth map & non-destructive recipe"
        ))

        return try vaultEngine.saveCaptureBundle(
            captureID: request.captureID,
            captureMode: includePortraitDepth ? .portrait : .nightSight,
            photoProcessingMode: .hdrPlus,
            nightSightActive: true,
            capabilities: capabilities,
            requestedFrameCount: plan.frameCount,
            rawFrames: frames.filter { $0.isGenuineBayerDNG },
            referenceFrameIndex: fusion.referenceFrameIndex,
            mergedFrameCount: fusion.mergedFrameCount,
            fusionPipelinePath: fusion.pipelinePath,
            motionStability: plan.stability,
            workingMasterTexture: fusion.mergedLinearTexture,
            renderedHEICData: heicReport?.heicData,
            depthPayload: depthPayload,
            semanticMattes: semanticMattes,
            exifPropertiesData: nil,
            frameTelemetry: fusion.frameTelemetry,
            recipe: recipe
        )
    }

    private func captureSequentialOrBracketedStillBurst(
        bayerFormat: OSType?,
        evSchedule: [Float],
        manualDurationSeconds: Double?,
        manualISO: Float?,
        capabilities: AGCameraHardwareCapabilities,
        captureID: UUID,
        onProgress: @escaping @Sendable (AGCaptureProgress) -> Void
    ) async throws -> [AGCapturedRAWFrame] {
        let requested = evSchedule.count
        var collected: [AGCapturedRAWFrame] = []

        if let bayerFormat,
            manualDurationSeconds == nil &&
            capabilities.maxBracketedCapturePhotoCount >= requested &&
            requested >= 2 {
            let bracketExposureSettings = evSchedule.map { ev in
                AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: ev)
            }
            let bracketSettings = AVCapturePhotoBracketSettings(
                rawPixelFormatType: bayerFormat,
                processedFormat: nil,
                bracketedSettings: bracketExposureSettings
            )
            bracketSettings.isLensStabilizationEnabled = cameraEngine.photoOutput.isLensStabilizationDuringBracketedCaptureSupported

            let baseReadings = cameraEngine.currentExposureReadings()
            let boxes = try await capturePhotoSettings(
                AGUncheckedSendableBox<AVCapturePhotoSettings>(bracketSettings),
                timeoutSeconds: 30
            ) { received in
                onProgress(AGCaptureProgress(
                    captureID: captureID,
                    phase: .capturingRAW,
                    capturedFrames: received,
                    requestedFrames: requested,
                    canCancel: true,
                    statusMessage: "Bracket RAW \(received)/\(requested)"
                ))
            }

            for (idx, box) in boxes.enumerated() {
                let photo = box.value
                guard let dng = photo.fileDataRepresentation() else { continue }
                let ev = idx < evSchedule.count ? evSchedule[idx] : 0
                let estDuration = baseReadings.durationSeconds * pow(2.0, Double(ev))
                collected.append(AGCapturedRAWFrame(
                    frameIndex: idx,
                    dngData: dng,
                    isGenuineBayerDNG: true,
                    bayerPixelBuffer: photo.pixelBuffer,
                    exposureDurationSeconds: estDuration,
                    iso: baseReadings.iso,
                    exposureBiasEV: ev,
                    pixelFormat: bayerFormat,
                    motionStamp: cameraEngine.motionAnalyzer.currentStamp(),
                    timestampSeconds: CMTimeGetSeconds(photo.timestamp)
                ))
            }
            if !collected.isEmpty { return collected }
        }

        let baseReadings = cameraEngine.currentExposureReadings()
        for (idx, ev) in evSchedule.enumerated() {
            try checkCancelled()

            let targetDuration: Double
            let targetISO: Float
            if let manDur = manualDurationSeconds, let manISO = manualISO {
                targetDuration = capabilities.clampExposureDuration(manDur)
                targetISO = capabilities.clampISO(manISO)
            } else if abs(ev) > 0.05 {
                targetDuration = capabilities.clampExposureDuration(baseReadings.durationSeconds * pow(2.0, Double(ev)))
                targetISO = capabilities.clampISO(baseReadings.iso)
            } else {
                targetDuration = capabilities.clampExposureDuration(baseReadings.durationSeconds)
                targetISO = capabilities.clampISO(baseReadings.iso)
            }

            try await cameraEngine.setCustomExposureOnQueue(durationSeconds: targetDuration, iso: targetISO)

            let stamp = cameraEngine.motionAnalyzer.currentStamp()
            let settings: AVCapturePhotoSettings
            let isRaw: Bool
            if let bayerFormat {
                settings = AVCapturePhotoSettings(rawPixelFormatType: bayerFormat)
                isRaw = true
            } else {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                isRaw = false
            }
            settings.photoQualityPrioritization = .quality

            let timeout = max(12.0, targetDuration * 3.0 + 8.0)
            let boxes = try await capturePhotoSettings(AGUncheckedSendableBox(settings), timeoutSeconds: timeout)
            if let photo = boxes.first?.value, let payload = photo.fileDataRepresentation() {
                collected.append(AGCapturedRAWFrame(
                    frameIndex: idx,
                    dngData: payload,
                    isGenuineBayerDNG: isRaw,
                    bayerPixelBuffer: isRaw ? photo.pixelBuffer : nil,
                    exposureDurationSeconds: targetDuration,
                    iso: targetISO,
                    exposureBiasEV: ev,
                    pixelFormat: bayerFormat ?? kCVPixelFormatType_32BGRA,
                    motionStamp: stamp,
                    timestampSeconds: CMTimeGetSeconds(photo.timestamp)
                ))
                onProgress(AGCaptureProgress(
                    captureID: captureID,
                    phase: .capturingRAW,
                    capturedFrames: collected.count,
                    requestedFrames: requested,
                    canCancel: true,
                    statusMessage: isRaw
                        ? "Captured RAW frame \(collected.count)/\(requested)"
                        : "Captured Linear frame \(collected.count)/\(requested)"
                ))
            }
        }

        guard !collected.isEmpty else {
            throw AGCaptureError.noFramesCaptured
        }
        return collected
    }

    private func capturePhotoSettings(
        _ settingsBox: AGUncheckedSendableBox<AVCapturePhotoSettings>,
        timeoutSeconds: Double,
        onPhotoReceived: (@Sendable (Int) -> Void)? = nil
    ) async throws -> [AGUncheckedSendableBox<AVCapturePhoto>] {
        let uid = settingsBox.value.uniqueID
        return try await withCheckedThrowingContinuation { continuation in
            let cleanup: @Sendable () -> Void = { [weak self] in
                self?.lock.lock()
                self?.activeDelegates.removeValue(forKey: uid)
                self?.lock.unlock()
            }

            let box = AGPhotoCaptureDelegateBox(
                uniqueID: uid,
                continuation: continuation,
                onCleanup: cleanup,
                onPhotoReceived: onPhotoReceived
            )

            lock.lock()
            activeDelegates[uid] = box
            lock.unlock()

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
                box.resolveWithTimeout()
            }

            cameraEngine.sessionQueue.async { [weak self] in
                guard let self else {
                    box.resolveWithCancellation()
                    return
                }
                self.cameraEngine.photoOutput.capturePhoto(with: settingsBox.value, delegate: box)
            }
        }
    }

    private func buildEVSchedule(count: Int, isEnhanced: Bool) -> [Float] {
        guard isEnhanced else {
            return Array(repeating: Float(-0.3), count: count)
        }
        switch count {
        case 3: return [-2.0, 0.0, 1.3]
        case 5: return [-2.2, -1.0, 0.0, 0.0, 1.5]
        case 7: return [-2.4, -1.5, -0.7, 0.0, 0.0, 1.0, 1.8]
        default:
            var list: [Float] = [-2.4, -1.6, -0.8, 0.0, 0.0, 1.0, 1.8]
            while list.count < count { list.append(0.0) }
            return Array(list.prefix(count))
        }
    }

    private func extractSemanticMattes(from photo: AVCapturePhoto) -> AGSemanticMatteBundle {
        let skin = photo.semanticSegmentationMatte(for: .skin).map { CIImage(cvPixelBuffer: $0.mattingImage) }
        let hair = photo.semanticSegmentationMatte(for: .hair).map { CIImage(cvPixelBuffer: $0.mattingImage) }
        let teeth = photo.semanticSegmentationMatte(for: .teeth).map { CIImage(cvPixelBuffer: $0.mattingImage) }
        let glasses = photo.semanticSegmentationMatte(for: .glasses).map { CIImage(cvPixelBuffer: $0.mattingImage) }
        let portrait = photo.portraitEffectsMatte.map { CIImage(cvPixelBuffer: $0.mattingImage) }
        return AGSemanticMatteBundle(
            skinMatteImage: skin,
            hairMatteImage: hair,
            teethMatteImage: teeth,
            glassesMatteImage: glasses,
            portraitMatteImage: portrait
        )
    }

    private func serializeMetadata(_ metadata: [String: Any]) -> Data? {
        try? PropertyListSerialization.data(fromPropertyList: metadata, format: .binary, options: 0)
    }

    private func buildInitialRecipe(from request: AGCaptureRequest, isProcessZero: Bool, enablePortraitBlur: Bool) -> AGEditRecipeV4 {
        if isProcessZero { return .processZeroNeutral }
        var r = AGEditRecipeV4()
        r.faceSmoothingMode = request.faceSmoothingMode
        r.skinSmoothingIntensity = request.faceSmoothingIntensity
        r.texturePreset = request.texturePreset
        r.textureIntensity = request.textureIntensity
        r.porePreservation = request.porePreservation
        r.filmGrainAmount = request.filmGrainAmount
        r.nightSightDenoiseStrength = request.nightSight.noiseReductionStrength
        r.portraitBlurEnabled = enablePortraitBlur
        r.simulatedApertureFStop = request.portrait.simulatedApertureFStop
        r.portraitBlurStrength = enablePortraitBlur ? request.portrait.blurStrength : 0.0
        r.focusPointX = Float(request.portrait.focusPointNormalized.x)
        r.focusPointY = Float(request.portrait.focusPointNormalized.y)
        r.backgroundSeparation = request.portrait.backgroundSeparation
        r.portraitEdgeRefinement = request.portrait.edgeRefinement
        r.subjectProtection = request.portrait.subjectProtection
        return r
    }

    private func applySkinAndTextureOnTexture(
        _ tex: MTLTexture,
        semanticMattes: AGSemanticMatteBundle?,
        recipe: AGEditRecipeV4
    ) throws -> MTLTexture {
        let needsMasks = recipe.faceSmoothingMode != .off ||
            recipe.texturePreset != .standard ||
            recipe.filmGrainAmount > 0.005 ||
            recipe.sharpness > 0.005
        guard needsMasks, let ci = renderer.makeCIImage(from: tex) else { return tex }
        let masks = try skinSegEngine.buildMasks(for: ci, semanticMattes: semanticMattes)
        let afterBeauty = try beautyEngine.applySkinProcessing(sourceTexture: tex, masks: masks, recipe: recipe)
        return try textureEngine.applyTextureAndGrain(sourceTexture: afterBeauty, masks: masks, recipe: recipe)
    }

    private func checkCancelled() throws {
        lock.lock()
        let cancelled = isCancellationRequested
        lock.unlock()
        if cancelled { throw AGCaptureError.cancelled }
    }

    private func acquireCaptureSlot(_ captureID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        guard activeCaptureID == nil else {
            throw AGCaptureError.busy
        }
        activeCaptureID = captureID
        isCancellationRequested = false
    }

    private func releaseCaptureSlot() {
        lock.lock()
        activeCaptureID = nil
        isCancellationRequested = false
        lock.unlock()
        cameraEngine.restoreContinuousAutoExposure()
    }
}