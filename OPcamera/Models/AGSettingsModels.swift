import Foundation
@preconcurrency import AVFoundation
import CoreGraphics

// MARK: - Strict 3-Mode Photography Scope

/// OPcamera V4 supports strictly three still-photography capture modes.
/// Gallery / non-destructive editor is a separate sheet, never an extra capture mode.
public enum AGCaptureMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case photo = "PHOTO"
    case portrait = "PORTRAIT"
    case nightSight = "NIGHT SIGHT"

    public var id: String { rawValue }
}

// MARK: - Photo Mode Processing Choices

public enum AGPhotoProcessingMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case standardProcessed = "Standard"
    case processZeroRAW = "Process Zero"
    case hdrPlus = "HDR+"
    case hdrEnhanced = "HDR Enhanced"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .standardProcessed: return "STD"
        case .processZeroRAW: return "RAW 0"
        case .hdrPlus: return "HDR+"
        case .hdrEnhanced: return "HDR+E"
        }
    }

    public var technicalDescription: String {
        switch self {
        case .standardProcessed:
            return "Apple publicly supported processed HEIC capture preserving original data and semantic mattes."
        case .processZeroRAW:
            return "Minimally processed Bayer RAW DNG sensor readout with neutral linear development and zero beauty, sharpening, or HDR tone mapping. (Hardware sensor readout calibration remains at the silicon level.)"
        case .hdrPlus:
            return "GCam-inspired multi-frame Bayer RAW alignment, ghost rejection, and high-precision linear temporal fusion."
        case .hdrEnhanced:
            return "Multi-exposure Bayer RAW bracket protecting bright highlights and recovering shadow detail without halos."
        }
    }
}

// MARK: - Skin Smoothing & Texture (iPhone 18 Pro Max Styles 3 + GCam-Inspired)

public enum AGFaceSmoothingMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case off = "OFF"
    case natural = "NATURAL"
    case smooth = "SMOOTH"

    public var id: String { rawValue }

    public var defaultIntensity: Float {
        switch self {
        case .off: return 0.0
        case .natural: return 0.32
        case .smooth: return 0.62
        }
    }
}

public enum AGTexturePreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case standard = "Standard"
    case softSkin = "Soft Skin"
    case naturalTexture = "Natural Texture"
    case fineDetail = "Fine Detail"
    case glow = "Glow"
    case film = "Film"

    public var id: String { rawValue }

    public var defaultTextureIntensity: Float {
        switch self {
        case .standard: return 0.0
        case .softSkin: return 0.45
        case .naturalTexture: return 0.35
        case .fineDetail: return 0.50
        case .glow: return 0.42
        case .film: return 0.55
        }
    }

    public var defaultPorePreservation: Float {
        switch self {
        case .standard: return 1.0
        case .softSkin: return 0.72
        case .naturalTexture: return 0.88
        case .fineDetail: return 0.95
        case .glow: return 0.78
        case .film: return 0.85
        }
    }
}

// MARK: - Exposure Selection & Motion Stability

public enum AGExposureSelectionMode: String, CaseIterable, Codable, Sendable {
    case automatic = "Auto"
    case manual = "Manual"
}

public enum AGMotionStability: String, Codable, Sendable {
    case tripodStable = "Tripod"
    case handheldSteady = "Handheld Steady"
    case handheldMoving = "Handheld Moving"

    public var recommendedMaxShutterSeconds: Double {
        switch self {
        case .tripodStable: return 1.0
        case .handheldSteady: return 1.0 / 6.0
        case .handheldMoving: return 1.0 / 20.0
        }
    }
}

// MARK: - Lens Representation

public enum AGLensChoice: String, CaseIterable, Codable, Sendable, Identifiable {
    case ultraWide = "0.5x"
    case mainWide = "1x"
    case telephoto = "4x"
    case frontTrueDepth = "Front"

    public var id: String { rawValue }
}

// MARK: - Fusion Pipeline Honesty Classification

public enum AGFusionPipelinePath: String, Codable, Sendable {
    case bayerRawDomain = "BayerRAW_4Plane_RGBA16F"
    case linearRGBA16FloatFallback = "LinearRGB_RGBA16F_Fallback"
    case singleFrameProcessZero = "SingleFrame_BayerRAW_ProcessZero"
    case appleProcessed = "AppleProcessed_HEIC"
}

// MARK: - Night Sight Configuration

public struct AGNightSightSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var frameCount: Int
    public var exposureMode: AGExposureSelectionMode
    public var manualExposureDurationSeconds: Double
    public var manualISO: Float?
    public var noiseReductionStrength: Float
    public var applyFaceRetouching: Bool

    public init(
        enabled: Bool = true,
        frameCount: Int = 7,
        exposureMode: AGExposureSelectionMode = .automatic,
        manualExposureDurationSeconds: Double = 1.0 / 8.0,
        manualISO: Float? = nil,
        noiseReductionStrength: Float = 0.55,
        applyFaceRetouching: Bool = true
    ) {
        self.enabled = enabled
        self.frameCount = frameCount
        self.exposureMode = exposureMode
        self.manualExposureDurationSeconds = manualExposureDurationSeconds
        self.manualISO = manualISO
        self.noiseReductionStrength = noiseReductionStrength
        self.applyFaceRetouching = applyFaceRetouching
    }
}

// MARK: - Portrait Settings (Explicitly Computational Aperture Simulation)

public struct AGPortraitSettings: Codable, Sendable, Equatable {
    /// Computational aperture simulation (f/1.4 ... f/16.0).
    /// Software does NOT change the physical aperture of iPhone 17 Pro Max.
    public var simulatedApertureFStop: Float
    public var blurStrength: Float
    public var focusPointNormalized: CGPoint
    public var backgroundSeparation: Float
    public var edgeRefinement: Float
    public var subjectProtection: Float
    /// Enables Night Sight multi-frame stacking INSIDE Portrait mode.
    public var nightSightEnabled: Bool

    public init(
        simulatedApertureFStop: Float = 2.8,
        blurStrength: Float = 0.55,
        focusPointNormalized: CGPoint = CGPoint(x: 0.5, y: 0.45),
        backgroundSeparation: Float = 0.65,
        edgeRefinement: Float = 0.75,
        subjectProtection: Float = 0.90,
        nightSightEnabled: Bool = false
    ) {
        self.simulatedApertureFStop = simulatedApertureFStop
        self.blurStrength = blurStrength
        self.focusPointNormalized = focusPointNormalized
        self.backgroundSeparation = backgroundSeparation
        self.edgeRefinement = edgeRefinement
        self.subjectProtection = subjectProtection
        self.nightSightEnabled = nightSightEnabled
    }

    public static let apertureDisclaimer = "Computational Aperture Simulation — software bokeh from captured Apple depth data (physical lens aperture is fixed on iPhone 17 Pro Max)."
}

// MARK: - Hardware Capabilities Snapshot (Queried at Runtime, Never Hardcoded)

public struct AGCameraHardwareCapabilities: Sendable, Equatable {
    public var deviceModelIdentifier: String
    public var activeLens: AGLensChoice
    public var availableBayerRawPixelFormats: [OSType]
    public var preferredBayerRawPixelFormat: OSType?
    public var maxBracketedCapturePhotoCount: Int
    public var minExposureDurationSeconds: Double
    public var maxExposureDurationSeconds: Double
    public var minISO: Float
    public var maxISO: Float
    public var isDepthDataDeliverySupported: Bool
    public var isPortraitEffectsMatteSupported: Bool
    public var supportedSemanticMatteTypes: [String]
    public var supportsSimultaneousRawAndDepth: Bool
    public var maxPhotoWidth: Int32
    public var maxPhotoHeight: Int32
    public var thermalState: ProcessInfo.ThermalState

    public init(
        deviceModelIdentifier: String = "Unknown",
        activeLens: AGLensChoice = .mainWide,
        availableBayerRawPixelFormats: [OSType] = [],
        preferredBayerRawPixelFormat: OSType? = nil,
        maxBracketedCapturePhotoCount: Int = 0,
        minExposureDurationSeconds: Double = 1.0 / 10000.0,
        maxExposureDurationSeconds: Double = 1.0,
        minISO: Float = 50,
        maxISO: Float = 3200,
        isDepthDataDeliverySupported: Bool = false,
        isPortraitEffectsMatteSupported: Bool = false,
        supportedSemanticMatteTypes: [String] = [],
        supportsSimultaneousRawAndDepth: Bool = false,
        maxPhotoWidth: Int32 = 4032,
        maxPhotoHeight: Int32 = 3024,
        thermalState: ProcessInfo.ThermalState = .nominal
    ) {
        self.deviceModelIdentifier = deviceModelIdentifier
        self.activeLens = activeLens
        self.availableBayerRawPixelFormats = availableBayerRawPixelFormats
        self.preferredBayerRawPixelFormat = preferredBayerRawPixelFormat
        self.maxBracketedCapturePhotoCount = maxBracketedCapturePhotoCount
        self.minExposureDurationSeconds = minExposureDurationSeconds
        self.maxExposureDurationSeconds = maxExposureDurationSeconds
        self.minISO = minISO
        self.maxISO = maxISO
        self.isDepthDataDeliverySupported = isDepthDataDeliverySupported
        self.isPortraitEffectsMatteSupported = isPortraitEffectsMatteSupported
        self.supportedSemanticMatteTypes = supportedSemanticMatteTypes
        self.supportsSimultaneousRawAndDepth = supportsSimultaneousRawAndDepth
        self.maxPhotoWidth = maxPhotoWidth
        self.maxPhotoHeight = maxPhotoHeight
        self.thermalState = thermalState
    }

    public var supportsBayerRAW: Bool {
        preferredBayerRawPixelFormat != nil
    }

    /// Calculates honest, safe selectable frame counts based on RAW capability (or linear fallback
    /// for multi-frame still stacking), resolution memory footprint, and thermal state.
    public func selectableFrameCounts(for mode: AGCaptureMode, processing: AGPhotoProcessingMode) -> [Int] {
        let allowsLinearFallback = (mode == .nightSight || mode == .portrait)
        guard supportsBayerRAW || allowsLinearFallback else { return [1] }

        let pixelCount = max(1, Int(maxPhotoWidth) * Int(maxPhotoHeight))
        let estimatedMegabytesPerFrame = Double(pixelCount * 10) / (1024.0 * 1024.0)
        let memoryBudgetMB: Double = {
            switch thermalState {
            case .nominal: return 1100.0
            case .fair: return 850.0
            case .serious: return 550.0
            case .critical: return 320.0
            @unknown default: return 600.0
            }
        }()

        let thermalCap: Int = {
            switch thermalState {
            case .nominal: return 15
            case .fair: return 11
            case .serious: return 7
            case .critical: return 3
            @unknown default: return 7
            }
        }()

        let memoryCap = max(3, min(15, Int(memoryBudgetMB / max(40.0, estimatedMegabytesPerFrame * 0.35))))
        let upperBound = min(thermalCap, memoryCap)

        let baseCandidates: [Int]
        if mode == .nightSight || mode == .portrait {
            baseCandidates = [3, 5, 7, 9, 12, 15]
        } else if processing == .hdrEnhanced {
            baseCandidates = [3, 5, 7, 9]
        } else {
            baseCandidates = [3, 5, 7, 9, 12]
        }

        let valid = baseCandidates.filter { $0 <= upperBound }
        return valid.isEmpty ? [min(3, upperBound)] : valid
    }

    public func supportedManualExposureDurations() -> [Double] {
        let standardStops: [Double] = [
            1.0 / 60.0,
            1.0 / 30.0,
            1.0 / 15.0,
            1.0 / 8.0,
            1.0 / 4.0,
            1.0 / 2.0,
            1.0
        ]
        let clamped = standardStops.filter {
            $0 >= minExposureDurationSeconds && $0 <= maxExposureDurationSeconds
        }
        if clamped.isEmpty {
            return [min(max(1.0 / 15.0, minExposureDurationSeconds), maxExposureDurationSeconds)]
        }
        return clamped
    }

    public func clampExposureDuration(_ requested: Double) -> Double {
        min(max(requested, minExposureDurationSeconds), maxExposureDurationSeconds)
    }

    public func clampISO(_ requested: Float) -> Float {
        min(max(requested, minISO), maxISO)
    }
}

// MARK: - Capture Progress State

public struct AGCaptureProgress: Sendable, Equatable {
    public enum Phase: String, Sendable {
        case idle = "Ready"
        case capturingRAW = "Capturing Still Frames"
        case capturingCompanionDepth = "Acquiring Apple Depth"
        case aligningFrames = "Aligning & Rejecting Motion"
        case mergingSensorData = "Fusing High-Precision Data"
        case denoisingAndToneMapping = "Denoising & Tone Mapping"
        case applyingPortraitAndSkin = "Portrait & Skin Processing"
        case savingVault = "Saving Non-Destructive Vault"
        case cancelled = "Cancelled"
        case failed = "Failed"
    }

    public var captureID: UUID?
    public var phase: Phase
    public var capturedFrames: Int
    public var requestedFrames: Int
    public var mergedFrames: Int
    public var canCancel: Bool
    public var statusMessage: String

    public init(
        captureID: UUID? = nil,
        phase: Phase = .idle,
        capturedFrames: Int = 0,
        requestedFrames: Int = 0,
        mergedFrames: Int = 0,
        canCancel: Bool = false,
        statusMessage: String = ""
    ) {
        self.captureID = captureID
        self.phase = phase
        self.capturedFrames = capturedFrames
        self.requestedFrames = requestedFrames
        self.mergedFrames = mergedFrames
        self.canCancel = canCancel
        self.statusMessage = statusMessage
    }

    public var fractionCompleted: Double {
        guard requestedFrames > 0 else { return phase == .idle ? 0 : 0.25 }
        switch phase {
        case .idle, .cancelled, .failed: return 0
        case .capturingRAW: return 0.55 * (Double(capturedFrames) / Double(requestedFrames))
        case .capturingCompanionDepth: return 0.62
        case .aligningFrames: return 0.72
        case .mergingSensorData: return 0.82
        case .denoisingAndToneMapping: return 0.88
        case .applyingPortraitAndSkin: return 0.94
        case .savingVault: return 0.98
        }
    }
}

// MARK: - Non-Destructive Versioned JSON Edit Recipe (Schema V4)

public struct AGEditRecipeV4: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 4

    public var schemaVersion: Int = AGEditRecipeV4.currentSchemaVersion
    public var lastModifiedUTC: Date = Date()

    // Skin & Face Retouching
    public var faceSmoothingMode: AGFaceSmoothingMode = .off
    public var skinSmoothingIntensity: Float = 0.0
    public var blemishSoftening: Float = 0.0
    public var rednessReduction: Float = 0.0
    public var skinBrightness: Float = 0.0
    public var skinToneShift: Float = 0.0

    // Texture & Pore Preservation (Styles 3-Inspired)
    public var texturePreset: AGTexturePreset = .standard
    public var textureIntensity: Float = 0.0
    public var porePreservation: Float = 0.90
    public var glowAmount: Float = 0.0
    public var filmGrainAmount: Float = 0.0

    // RAW & Tone Adjustments
    public var exposureEV: Float = 0.0
    public var brightness: Float = 0.0
    public var shadows: Float = 0.0
    public var highlights: Float = 0.0
    public var contrast: Float = 0.0
    public var warmthKelvinOffset: Float = 0.0
    public var tint: Float = 0.0
    public var colorVibrance: Float = 0.0
    public var sharpness: Float = 0.0
    public var luminanceNoiseReduction: Float = 0.0
    public var chromaNoiseReduction: Float = 0.0

    // Computational Fusion Parameters (reproducible)
    public var hdrToneMapStrength: Float = 0.0
    public var nightSightDenoiseStrength: Float = 0.0

    // Portrait Depth & Computational Aperture Simulation
    public var portraitBlurEnabled: Bool = false
    public var simulatedApertureFStop: Float = 2.8
    public var portraitBlurStrength: Float = 0.0
    public var focusPointX: Float = 0.5
    public var focusPointY: Float = 0.45
    public var backgroundSeparation: Float = 0.65
    public var portraitEdgeRefinement: Float = 0.75
    public var subjectProtection: Float = 0.90

    public init() {}

    public static var processZeroNeutral: AGEditRecipeV4 {
        var r = AGEditRecipeV4()
        r.faceSmoothingMode = .off
        r.skinSmoothingIntensity = 0.0
        r.texturePreset = .standard
        r.textureIntensity = 0.0
        r.porePreservation = 1.0
        return r
    }

    public mutating func resetSkinAndTexture() {
        faceSmoothingMode = .off
        skinSmoothingIntensity = 0.0
        blemishSoftening = 0.0
        rednessReduction = 0.0
        skinBrightness = 0.0
        skinToneShift = 0.0
        texturePreset = .standard
        textureIntensity = 0.0
        porePreservation = 1.0
        glowAmount = 0.0
        filmGrainAmount = 0.0
        lastModifiedUTC = Date()
    }

    public mutating func resetLightAndColor() {
        exposureEV = 0.0
        brightness = 0.0
        shadows = 0.0
        highlights = 0.0
        contrast = 0.0
        warmthKelvinOffset = 0.0
        tint = 0.0
        colorVibrance = 0.0
        sharpness = 0.0
        luminanceNoiseReduction = 0.0
        chromaNoiseReduction = 0.0
        lastModifiedUTC = Date()
    }

    public mutating func resetPortrait() {
        portraitBlurEnabled = false
        simulatedApertureFStop = 2.8
        portraitBlurStrength = 0.0
        focusPointX = 0.5
        focusPointY = 0.45
        backgroundSeparation = 0.65
        portraitEdgeRefinement = 0.75
        subjectProtection = 0.90
        lastModifiedUTC = Date()
    }

    public mutating func resetAll() {
        self = AGEditRecipeV4.processZeroNeutral
    }
}

// MARK: - Per-Frame Exposure & Alignment Telemetry

public struct AGFrameExposureInfo: Codable, Sendable, Equatable {
    public var frameIndex: Int
    public var filename: String
    public var exposureDurationSeconds: Double
    public var iso: Float
    public var exposureBiasEV: Float
    public var pixelFormatFourCC: String
    public var width: Int
    public var height: Int
    public var sharpnessScore: Double
    public var gyroAngularVelocityRadPerSec: Double
    public var alignmentShiftX: Float
    public var alignmentShiftY: Float
    public var ghostRejectedFraction: Float
    public var includedInMerge: Bool
    public var timestampSeconds: Double

    public init(
        frameIndex: Int,
        filename: String,
        exposureDurationSeconds: Double,
        iso: Float,
        exposureBiasEV: Float,
        pixelFormatFourCC: String,
        width: Int,
        height: Int,
        sharpnessScore: Double = 0,
        gyroAngularVelocityRadPerSec: Double = 0,
        alignmentShiftX: Float = 0,
        alignmentShiftY: Float = 0,
        ghostRejectedFraction: Float = 0,
        includedInMerge: Bool = true,
        timestampSeconds: Double = 0
    ) {
        self.frameIndex = frameIndex
        self.filename = filename
        self.exposureDurationSeconds = exposureDurationSeconds
        self.iso = iso
        self.exposureBiasEV = exposureBiasEV
        self.pixelFormatFourCC = pixelFormatFourCC
        self.width = width
        self.height = height
        self.sharpnessScore = sharpnessScore
        self.gyroAngularVelocityRadPerSec = gyroAngularVelocityRadPerSec
        self.alignmentShiftX = alignmentShiftX
        self.alignmentShiftY = alignmentShiftY
        self.ghostRejectedFraction = ghostRejectedFraction
        self.includedInMerge = includedInMerge
        self.timestampSeconds = timestampSeconds
    }
}

// MARK: - Complete Capture Vault Manifest (Schema V4)

public struct AGCaptureManifestV4: Codable, Sendable, Identifiable, Equatable {
    public static let softwareProcessingVersion = "OPcamera-4.0.0-A19Pro-iOS27"

    public var id: UUID
    public var createdAtUTC: Date
    public var captureMode: AGCaptureMode
    public var photoProcessingMode: AGPhotoProcessingMode
    public var nightSightActive: Bool
    public var lensLabel: String
    public var deviceModel: String
    public var softwareVersion: String

    public var requestedFrameCount: Int
    public var actualCapturedFrameCount: Int
    public var actualMergedFrameCount: Int
    public var referenceFrameIndex: Int
    public var fusionPipelinePath: AGFusionPipelinePath
    public var motionStability: AGMotionStability

    public var primaryOriginalRAWFilename: String?
    public var sourceRAWFrameFilenames: [String]
    public var workingMasterLinearFilename: String?
    public var workingMasterWidth: Int?
    public var workingMasterHeight: Int?
    public var renderedHEIFFilename: String?
    public var thumbnailJPEGFilename: String?
    public var depthMapBinaryFilename: String?
    public var depthWidth: Int?
    public var depthHeight: Int?
    public var portraitEffectsMatteFilename: String?
    public var portraitMatteWidth: Int?
    public var portraitMatteHeight: Int?
    public var semanticSkinMatteFilename: String?
    public var semanticHairMatteFilename: String?
    public var semanticTeethMatteFilename: String?
    public var semanticGlassesMatteFilename: String?
    public var semanticMatteWidth: Int?
    public var semanticMatteHeight: Int?
    public var cameraCalibrationFilename: String?
    public var exifMetadataFilename: String?
    public var editRecipeFilename: String

    public var perFrameExposures: [AGFrameExposureInfo]
    public var depthAlignedToReference: Bool
    public var styles3BridgeExperimentalExported: Bool

    public init(
        id: UUID = UUID(),
        createdAtUTC: Date = Date(),
        captureMode: AGCaptureMode,
        photoProcessingMode: AGPhotoProcessingMode,
        nightSightActive: Bool,
        lensLabel: String,
        deviceModel: String,
        softwareVersion: String = AGCaptureManifestV4.softwareProcessingVersion,
        requestedFrameCount: Int,
        actualCapturedFrameCount: Int,
        actualMergedFrameCount: Int,
        referenceFrameIndex: Int = 0,
        fusionPipelinePath: AGFusionPipelinePath,
        motionStability: AGMotionStability = .handheldSteady,
        primaryOriginalRAWFilename: String? = nil,
        sourceRAWFrameFilenames: [String] = [],
        workingMasterLinearFilename: String? = nil,
        workingMasterWidth: Int? = nil,
        workingMasterHeight: Int? = nil,
        renderedHEIFFilename: String? = nil,
        thumbnailJPEGFilename: String? = nil,
        depthMapBinaryFilename: String? = nil,
        depthWidth: Int? = nil,
        depthHeight: Int? = nil,
        portraitEffectsMatteFilename: String? = nil,
        portraitMatteWidth: Int? = nil,
        portraitMatteHeight: Int? = nil,
        semanticSkinMatteFilename: String? = nil,
        semanticHairMatteFilename: String? = nil,
        semanticTeethMatteFilename: String? = nil,
        semanticGlassesMatteFilename: String? = nil,
        semanticMatteWidth: Int? = nil,
        semanticMatteHeight: Int? = nil,
        cameraCalibrationFilename: String? = nil,
        exifMetadataFilename: String? = nil,
        editRecipeFilename: String = "recipe.v4.json",
        perFrameExposures: [AGFrameExposureInfo] = [],
        depthAlignedToReference: Bool = false,
        styles3BridgeExperimentalExported: Bool = false
    ) {
        self.id = id
        self.createdAtUTC = createdAtUTC
        self.captureMode = captureMode
        self.photoProcessingMode = photoProcessingMode
        self.nightSightActive = nightSightActive
        self.lensLabel = lensLabel
        self.deviceModel = deviceModel
        self.softwareVersion = softwareVersion
        self.requestedFrameCount = requestedFrameCount
        self.actualCapturedFrameCount = actualCapturedFrameCount
        self.actualMergedFrameCount = actualMergedFrameCount
        self.referenceFrameIndex = referenceFrameIndex
        self.fusionPipelinePath = fusionPipelinePath
        self.motionStability = motionStability
        self.primaryOriginalRAWFilename = primaryOriginalRAWFilename
        self.sourceRAWFrameFilenames = sourceRAWFrameFilenames
        self.workingMasterLinearFilename = workingMasterLinearFilename
        self.workingMasterWidth = workingMasterWidth
        self.workingMasterHeight = workingMasterHeight
        self.renderedHEIFFilename = renderedHEIFFilename
        self.thumbnailJPEGFilename = thumbnailJPEGFilename
        self.depthMapBinaryFilename = depthMapBinaryFilename
        self.depthWidth = depthWidth
        self.depthHeight = depthHeight
        self.portraitEffectsMatteFilename = portraitEffectsMatteFilename
        self.portraitMatteWidth = portraitMatteWidth
        self.portraitMatteHeight = portraitMatteHeight
        self.semanticSkinMatteFilename = semanticSkinMatteFilename
        self.semanticHairMatteFilename = semanticHairMatteFilename
        self.semanticTeethMatteFilename = semanticTeethMatteFilename
        self.semanticGlassesMatteFilename = semanticGlassesMatteFilename
        self.semanticMatteWidth = semanticMatteWidth
        self.semanticMatteHeight = semanticMatteHeight
        self.cameraCalibrationFilename = cameraCalibrationFilename
        self.exifMetadataFilename = exifMetadataFilename
        self.editRecipeFilename = editRecipeFilename
        self.perFrameExposures = perFrameExposures
        self.depthAlignedToReference = depthAlignedToReference
        self.styles3BridgeExperimentalExported = styles3BridgeExperimentalExported
    }

    public var hasGenuineDepth: Bool {
        depthMapBinaryFilename != nil && (depthWidth ?? 0) > 0 && (depthHeight ?? 0) > 0
    }

    public var hasGenuineRAW: Bool {
        primaryOriginalRAWFilename != nil || !sourceRAWFrameFilenames.isEmpty
    }

    public var modeBadgeLabel: String {
        if captureMode == .portrait && nightSightActive {
            return "PORTRAIT NIGHT \(actualMergedFrameCount)/\(requestedFrameCount)"
        }
        switch captureMode {
        case .portrait:
            return hasGenuineDepth ? "PORTRAIT DEPTH" : "PORTRAIT"
        case .nightSight:
            return "NIGHT \(actualMergedFrameCount)/\(requestedFrameCount)"
        case .photo:
            switch photoProcessingMode {
            case .standardProcessed: return "PHOTO"
            case .processZeroRAW: return "RAW 0"
            case .hdrPlus: return "HDR+ \(actualMergedFrameCount)/\(requestedFrameCount)"
            case .hdrEnhanced: return "HDR+E \(actualMergedFrameCount)/\(requestedFrameCount)"
            }
        }
    }
}

public func agFourCCString(_ code: OSType) -> String {
    let bytes: [UInt8] = [
        UInt8((code >> 24) & 0xFF),
        UInt8((code >> 16) & 0xFF),
        UInt8((code >> 8) & 0xFF),
        UInt8(code & 0xFF)
    ]
    return String(bytes: bytes, encoding: .ascii) ?? String(format: "0x%08X", code)
}

public func agFormatShutterDuration(_ seconds: Double) -> String {
    if seconds >= 0.8 {
        return String(format: "%.1fs", seconds)
    }
    let denom = max(1, Int(round(1.0 / max(1e-5, seconds))))
    return "1/\(denom)s"
}
