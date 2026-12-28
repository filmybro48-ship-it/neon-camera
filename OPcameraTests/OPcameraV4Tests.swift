import XCTest
import AVFoundation
import CoreVideo
import CoreImage
import Metal
@testable import OPcamera

final class OPcameraV4Tests: XCTestCase {

    func testStrictThreeCaptureModesOnly() {
        let modes = AGCaptureMode.allCases
        XCTAssertEqual(modes, [.photo, .portrait, .nightSight])
        XCTAssertEqual(modes.count, 3)
    }

    func testPhotoProcessingModesAndNeutralRecipe() {
        XCTAssertEqual(AGPhotoProcessingMode.allCases.count, 4)
        let neutral = AGEditRecipeV4.processZeroNeutral
        XCTAssertEqual(neutral.faceSmoothingMode, .off)
        XCTAssertEqual(neutral.skinSmoothingIntensity, 0.0)
        XCTAssertEqual(neutral.texturePreset, .standard)
        XCTAssertEqual(neutral.textureIntensity, 0.0)
        XCTAssertEqual(neutral.porePreservation, 1.0)
        XCTAssertEqual(neutral.exposureEV, 0.0)
        XCTAssertFalse(neutral.portraitBlurEnabled)
    }

    func testHardwareCapabilityClampingAndThermalBudget() {
        let nominalCaps = AGCameraHardwareCapabilities(
            deviceModelIdentifier: "iPhone18,2",
            activeLens: .mainWide,
            availableBayerRawPixelFormats: [kCVPixelFormatType_14Bayer_RGGB],
            preferredBayerRawPixelFormat: kCVPixelFormatType_14Bayer_RGGB,
            maxBracketedCapturePhotoCount: 4,
            minExposureDurationSeconds: 1.0 / 8000.0,
            maxExposureDurationSeconds: 0.5,
            minISO: 50,
            maxISO: 6400,
            isDepthDataDeliverySupported: true,
            isPortraitEffectsMatteSupported: true,
            maxPhotoWidth: 4032,
            maxPhotoHeight: 3024,
            thermalState: .nominal
        )

        let hdrCounts = nominalCaps.selectableFrameCounts(for: .photo, processing: .hdrPlus)
        XCTAssertTrue(hdrCounts.contains(3))
        XCTAssertTrue(hdrCounts.contains(7))

        var criticalCaps = nominalCaps
        criticalCaps.thermalState = .critical
        let criticalCounts = criticalCaps.selectableFrameCounts(for: .nightSight, processing: .hdrPlus)
        XCTAssertEqual(criticalCounts, [3])

        XCTAssertEqual(nominalCaps.clampExposureDuration(4.0), 0.5, accuracy: 1e-6)
        XCTAssertEqual(nominalCaps.clampExposureDuration(0.00001), 1.0 / 8000.0, accuracy: 1e-6)
        XCTAssertEqual(nominalCaps.clampISO(12800), 6400)
        XCTAssertEqual(nominalCaps.clampISO(10), 50)

        let manualStops = nominalCaps.supportedManualExposureDurations()
        XCTAssertTrue(manualStops.allSatisfy { $0 >= nominalCaps.minExposureDurationSeconds && $0 <= nominalCaps.maxExposureDurationSeconds })
    }

    func testNightSightExposurePlanner() {
        let caps = AGCameraHardwareCapabilities(
            availableBayerRawPixelFormats: [kCVPixelFormatType_14Bayer_RGGB],
            preferredBayerRawPixelFormat: kCVPixelFormatType_14Bayer_RGGB,
            minExposureDurationSeconds: 1.0 / 10000.0,
            maxExposureDurationSeconds: 1.0,
            minISO: 50,
            maxISO: 3200,
            thermalState: .nominal
        )
        let nsEngine = AGNightSightEngine()
        let autoSettings = AGNightSightSettings(enabled: true, frameCount: 9, exposureMode: .automatic)

        let movingPlan = nsEngine.planExposure(
            settings: autoSettings,
            capabilities: caps,
            currentDeviceISO: 1600,
            currentDeviceDurationSeconds: 1.0 / 15.0,
            motionStability: .handheldMoving
        )
        let tripodPlan = nsEngine.planExposure(
            settings: autoSettings,
            capabilities: caps,
            currentDeviceISO: 1600,
            currentDeviceDurationSeconds: 1.0 / 15.0,
            motionStability: .tripodStable
        )

        XCTAssertLessThanOrEqual(movingPlan.perFrameDurationSeconds, AGMotionStability.handheldMoving.recommendedMaxShutterSeconds + 1e-6)
        XCTAssertGreaterThan(tripodPlan.perFrameDurationSeconds, movingPlan.perFrameDurationSeconds)
        XCTAssertEqual(tripodPlan.frameCount, 9)
    }

    func testHalfFloatRoundTripAccuracy() {
        let testValues: [Float] = [0.0, 0.25, 0.5, 1.0, -1.5, 12.75, 0.0009765625]
        for v in testValues {
            let h = AGHalfFloat.fromFloat(v)
            let back = AGHalfFloat.toFloat(h)
            XCTAssertEqual(back, v, accuracy: 0.01)
        }
    }

    func testVaultPreservesOriginalDNGAndHandlesCorruptedAssets() throws {
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("OPcameraVaultTest_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let vault = AGPhotoLibraryEngine(vaultRootURL: tmpRoot)
        let captureID = UUID()
        let fakeDNGBytes = Data("UNMODIFIED_ORIGINAL_BAYER_DNG_BYTES_V4".utf8)
        let fakeHEICBytes = Data("INITIAL_RENDERED_HEIC_BYTES".utf8)

        let frame = AGCapturedRAWFrame(
            frameIndex: 0,
            dngData: fakeDNGBytes,
            isGenuineBayerDNG: true,
            bayerPixelBuffer: nil,
            exposureDurationSeconds: 1.0 / 60.0,
            iso: 100,
            exposureBiasEV: 0,
            pixelFormat: kCVPixelFormatType_14Bayer_RGGB,
            motionStamp: .zero,
            timestampSeconds: 123.45
        )
        let depth = AGCapturedDepthPayload(
            normalizedDisparityFloats: [Float](repeating: 0.75, count: 16),
            width: 4,
            height: 4,
            portraitEffectsMattePixels: [UInt8](repeating: 255, count: 16),
            matteWidth: 4,
            matteHeight: 4
        )

        let manifest = try vault.saveCaptureBundle(
            captureID: captureID,
            captureMode: .portrait,
            photoProcessingMode: .hdrPlus,
            nightSightActive: true,
            capabilities: AGCameraHardwareCapabilities(),
            requestedFrameCount: 5,
            rawFrames: [frame],
            referenceFrameIndex: 0,
            mergedFrameCount: 5,
            fusionPipelinePath: .bayerRawDomain,
            motionStability: .handheldSteady,
            workingMasterTexture: nil,
            renderedHEICData: fakeHEICBytes,
            depthPayload: depth,
            semanticMattes: nil,
            exifPropertiesData: nil,
            frameTelemetry: [],
            recipe: .processZeroNeutral
        )

        XCTAssertEqual(vault.loadPrimaryOriginalRAWData(for: manifest), fakeDNGBytes)
        let loadedDepth = vault.loadDepthPayload(for: manifest)
        XCTAssertEqual(loadedDepth?.width, 4)
        XCTAssertEqual(loadedDepth?.height, 4)
        XCTAssertEqual(loadedDepth?.portraitEffectsMattePixels?.count, 16)

        var editedRecipe = vault.loadRecipe(for: manifest)
        editedRecipe.faceSmoothingMode = .natural
        editedRecipe.skinSmoothingIntensity = 0.42
        editedRecipe.texturePreset = .softSkin
        editedRecipe.textureIntensity = 0.55
        editedRecipe.portraitBlurEnabled = true
        editedRecipe.simulatedApertureFStop = 2.0

        try vault.saveUpdatedEdit(
            manifest: manifest,
            recipe: editedRecipe,
            updatedHEICData: Data("UPDATED_EDITED_HEIC".utf8),
            updatedThumbData: nil
        )

        XCTAssertEqual(vault.loadPrimaryOriginalRAWData(for: manifest), fakeDNGBytes)
        let reloadedRecipe = vault.loadRecipe(for: manifest)
        XCTAssertEqual(reloadedRecipe.faceSmoothingMode, .natural)
        XCTAssertEqual(reloadedRecipe.texturePreset, .softSkin)
        XCTAssertEqual(reloadedRecipe.simulatedApertureFStop, 2.0)

        let corruptDir = tmpRoot.appendingPathComponent("CORRUPTED_DIR", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("{ bad json".utf8).write(to: corruptDir.appendingPathComponent("manifest.v4.json"))

        let all = vault.loadAllManifests()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.id, captureID)
    }

    func testCompanionDepthAlignmentShift() {
        let portraitEngine = AGPortraitEngine()
        let base = AGCapturedDepthPayload(
            normalizedDisparityFloats: [Float](repeating: 0.5, count: 64 * 64),
            width: 64,
            height: 64
        )
        let refStamp = AGMotionStamp(timestamp: 1.0, angularVelocityRadPerSec: 0.01, linearAccelerationG: 0.01, pitch: 0.0, roll: 0.0, yaw: 0.0, stability: .handheldSteady)
        let depthStamp = AGMotionStamp(timestamp: 1.1, angularVelocityRadPerSec: 0.01, linearAccelerationG: 0.01, pitch: 0.02, roll: 0.0, yaw: -0.02, stability: .handheldSteady)

        let aligned = portraitEngine.alignCompanionDepthToReference(payload: base, depthMotionStamp: depthStamp, referenceMotionStamp: refStamp)
        XCTAssertEqual(aligned.width, 64)
        XCTAssertEqual(aligned.height, 64)
        XCTAssertTrue(aligned.alignedToReference)
    }

    func testMetalTopLeftOrientationRoundTrip() throws {
        let renderer = AGMetalRenderer.shared
        guard renderer.device != nil else {
            throw XCTSkip("Metal GPU device unavailable in this headless environment.")
        }
        // Build a 16x16 CIImage whose TOP half (y=8..16 in CI) is bright white and BOTTOM half (y=0..8) is black
        let topWhite = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 8, width: 16, height: 8))
        let bottomBlack = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 8))
        let splitCI = topWhite.composited(over: bottomBlack)

        let tex = try renderer.renderCIImageToTexture(splitCI, pixelFormat: .rgba16Float)
        // Row 0 of Metal texture MUST be bright white (top-left origin!)
        var topPixel = [UInt16](repeating: 0, count: 4)
        tex.getBytes(&topPixel, bytesPerRow: 16 * 8, from: MTLRegionMake2D(4, 1, 1, 1), mipmapLevel: 0)
        var bottomPixel = [UInt16](repeating: 0, count: 4)
        tex.getBytes(&bottomPixel, bytesPerRow: 16 * 8, from: MTLRegionMake2D(4, 14, 1, 1), mipmapLevel: 0)

        XCTAssertGreaterThan(AGHalfFloat.toFloat(topPixel[0]), 0.8, "Row 1 of Metal texture must be TOP (white)")
        XCTAssertLessThan(AGHalfFloat.toFloat(bottomPixel[0]), 0.1, "Row 14 of Metal texture must be BOTTOM (black)")
    }

    func testMetalLinearMultiFrameFusionAndBayerExtract() throws {
        let renderer = AGMetalRenderer.shared
        guard renderer.device != nil else {
            throw XCTSkip("Metal GPU device unavailable in this headless environment.")
        }

        let rawEngine = AGRAWEngine(renderer: renderer)
        let w = 64, h = 64
        let bayerPixels = [UInt16](repeating: 4096, count: w * h)
        let plane4 = try bayerPixels.withUnsafeBytes { ptr in
            try rawEngine.extractBayer4PlaneTexture(
                bayer16BitPixels: ptr.baseAddress!,
                width: w,
                height: h,
                bytesPerRow: w * MemoryLayout<UInt16>.stride,
                blackLevel: 512,
                whiteLevel: 16383,
                cfaPattern: 0
            )
        }
        XCTAssertEqual(plane4.width, 32)
        XCTAssertEqual(plane4.height, 32)
        XCTAssertEqual(plane4.pixelFormat, .rgba16Float)

        let fusionEngine = AGHDRFusionEngine(renderer: renderer, rawEngine: rawEngine)
        var frames: [MTLTexture] = []
        for _ in 0..<3 {
            let tex = try renderer.makeTexture(width: 64, height: 64, pixelFormat: .rgba16Float)
            frames.append(tex)
        }
        let merged = try fusionEngine.fuseLinearTexturesForTesting(textures: frames)
        XCTAssertEqual(merged.width, 64)
        XCTAssertEqual(merged.height, 64)
        XCTAssertEqual(merged.pixelFormat, .rgba16Float)
    }
}
