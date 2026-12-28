import Foundation
@preconcurrency import CoreImage
@preconcurrency import Metal
@preconcurrency import Photos
import CoreGraphics

public enum AGVaultError: Error, LocalizedError, Sendable {
    case directoryCreationFailed
    case manifestMissing(UUID)
    case corruptedAsset(UUID, String)
    case photosPermissionDenied
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .directoryCreationFailed: return "Failed to prepare OPcamera Vault storage directory."
        case .manifestMissing(let id): return "Capture manifest missing for asset \(id.uuidString)."
        case .corruptedAsset(let id, let reason): return "Vault asset \(id.uuidString) is incomplete or corrupted: \(reason)"
        case .photosPermissionDenied: return "Apple Photos permission was denied. Enable Add Photos access in Settings."
        case .exportFailed(let msg): return "Export failed: \(msg)"
        }
    }
}

public final class AGPhotoLibraryEngine: @unchecked Sendable {
    public let vaultRootURL: URL
    private let fileManager = FileManager.default
    private let renderer: AGMetalRenderer
    private let styles3Bridge: AGStyles3HEICBridge

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(vaultRootURL: URL? = nil, renderer: AGMetalRenderer = .shared) {
        if let custom = vaultRootURL {
            self.vaultRootURL = custom
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.vaultRootURL = docs.appendingPathComponent("OPcameraVault", isDirectory: true)
        }
        self.renderer = renderer
        self.styles3Bridge = AGStyles3HEICBridge(renderer: renderer)
        try? fileManager.createDirectory(at: self.vaultRootURL, withIntermediateDirectories: true)
    }

    public func bundleURL(for id: UUID) -> URL {
        vaultRootURL.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public func saveCaptureBundle(
        captureID: UUID,
        captureMode: AGCaptureMode,
        photoProcessingMode: AGPhotoProcessingMode,
        nightSightActive: Bool,
        capabilities: AGCameraHardwareCapabilities,
        requestedFrameCount: Int,
        rawFrames: [AGCapturedRAWFrame],
        referenceFrameIndex: Int,
        mergedFrameCount: Int,
        fusionPipelinePath: AGFusionPipelinePath,
        motionStability: AGMotionStability,
        workingMasterTexture: MTLTexture?,
        renderedHEICData: Data?,
        depthPayload: AGCapturedDepthPayload?,
        semanticMattes: AGSemanticMatteBundle?,
        exifPropertiesData: Data?,
        frameTelemetry: [AGFrameExposureInfo],
        recipe: AGEditRecipeV4
    ) throws -> AGCaptureManifestV4 {
        try fileManager.createDirectory(at: vaultRootURL, withIntermediateDirectories: true)

        let stagingURL = vaultRootURL.appendingPathComponent(".staging_\(captureID.uuidString)", isDirectory: true)
        let finalURL = bundleURL(for: captureID)
        if fileManager.fileExists(atPath: stagingURL.path) {
            try? fileManager.removeItem(at: stagingURL)
        }
        try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: true)

        do {
            var savedRawPaths: [String] = []
            var primaryRawPath: String? = nil
            if !rawFrames.isEmpty {
                let rawDir = stagingURL.appendingPathComponent("raw", isDirectory: true)
                try fileManager.createDirectory(at: rawDir, withIntermediateDirectories: true)
                for frame in rawFrames where frame.isGenuineBayerDNG {
                    let fname = String(format: "frame_%02d.dng", frame.frameIndex)
                    let relPath = "raw/\(fname)"
                    try frame.dngData.write(to: rawDir.appendingPathComponent(fname), options: .atomic)
                    savedRawPaths.append(relPath)
                    if frame.frameIndex == referenceFrameIndex || primaryRawPath == nil {
                        primaryRawPath = relPath
                    }
                }
            }

            var masterFilename: String? = nil
            var masterW: Int? = nil
            var masterH: Int? = nil
            if let masterTex = workingMasterTexture,
               let rawBytes = renderer.exportRGBA16FloatBytes(from: masterTex) {
                let name = "master_linear.rgba16f"
                try rawBytes.write(to: stagingURL.appendingPathComponent(name), options: .atomic)
                masterFilename = name
                masterW = masterTex.width
                masterH = masterTex.height
            }

            var renderedFilename: String? = nil
            var thumbFilename: String? = nil
            if let heic = renderedHEICData {
                let name = "rendered.heic"
                try heic.write(to: stagingURL.appendingPathComponent(name), options: .atomic)
                renderedFilename = name

                if let ci = CIImage(data: heic, options: [.applyOrientationProperty: true]),
                   let thumb = styles3Bridge.encodeThumbnailJPEG(from: ci) {
                    let tName = "thumb.jpg"
                    try thumb.write(to: stagingURL.appendingPathComponent(tName), options: .atomic)
                    thumbFilename = tName
                }
            }

            let auxDir = stagingURL.appendingPathComponent("aux", isDirectory: true)
            var auxCreated = false
            func ensureAuxDir() throws {
                if !auxCreated {
                    try fileManager.createDirectory(at: auxDir, withIntermediateDirectories: true)
                    auxCreated = true
                }
            }

            var depthFilename: String? = nil
            var depthW: Int? = nil
            var depthH: Int? = nil
            var portraitMatteFilename: String? = nil
            var pMatteW: Int? = nil
            var pMatteH: Int? = nil
            var calibrationFilename: String? = nil

            if let depth = depthPayload, depth.width > 0, depth.height > 0 {
                try ensureAuxDir()
                let depthBytes = depth.normalizedDisparityFloats.withUnsafeBufferPointer { Data(buffer: $0) }
                try depthBytes.write(to: auxDir.appendingPathComponent("depth.f32"), options: .atomic)
                depthFilename = "aux/depth.f32"
                depthW = depth.width
                depthH = depth.height

                if let pPixels = depth.portraitEffectsMattePixels, depth.matteWidth > 0, depth.matteHeight > 0 {
                    try Data(pPixels).write(to: auxDir.appendingPathComponent("portrait_matte.u8"), options: .atomic)
                    portraitMatteFilename = "aux/portrait_matte.u8"
                    pMatteW = depth.matteWidth
                    pMatteH = depth.matteHeight
                }
                if let cal = depth.calibrationSummaryJSON {
                    try cal.write(to: auxDir.appendingPathComponent("calibration.json"), options: .atomic)
                    calibrationFilename = "aux/calibration.json"
                }
            }

            var skinFilename: String? = nil
            var hairFilename: String? = nil
            var teethFilename: String? = nil
            var glassesFilename: String? = nil
            var semW: Int? = nil
            var semH: Int? = nil

            if let sem = semanticMattes {
                if let img = sem.skinMatteImage, let (data, w, h) = rasterizeMatteL8(img) {
                    try ensureAuxDir()
                    try data.write(to: auxDir.appendingPathComponent("skin_matte.u8"), options: .atomic)
                    skinFilename = "aux/skin_matte.u8"
                    semW = w; semH = h
                }
                if let img = sem.hairMatteImage, let (data, w, h) = rasterizeMatteL8(img) {
                    try ensureAuxDir()
                    try data.write(to: auxDir.appendingPathComponent("hair_matte.u8"), options: .atomic)
                    hairFilename = "aux/hair_matte.u8"
                    semW = semW ?? w; semH = semH ?? h
                }
                if let img = sem.teethMatteImage, let (data, w, h) = rasterizeMatteL8(img) {
                    try ensureAuxDir()
                    try data.write(to: auxDir.appendingPathComponent("teeth_matte.u8"), options: .atomic)
                    teethFilename = "aux/teeth_matte.u8"
                    semW = semW ?? w; semH = semH ?? h
                }
                if let img = sem.glassesMatteImage, let (data, w, h) = rasterizeMatteL8(img) {
                    try ensureAuxDir()
                    try data.write(to: auxDir.appendingPathComponent("glasses_matte.u8"), options: .atomic)
                    glassesFilename = "aux/glasses_matte.u8"
                    semW = semW ?? w; semH = semH ?? h
                }
            }

            var exifFilename: String? = nil
            if let exifData = exifPropertiesData {
                try exifData.write(to: stagingURL.appendingPathComponent("exif.plist"), options: .atomic)
                exifFilename = "exif.plist"
            }

            let recipeFilename = "recipe.v4.json"
            let recipeData = try encoder.encode(recipe)
            try recipeData.write(to: stagingURL.appendingPathComponent(recipeFilename), options: .atomic)

            let manifest = AGCaptureManifestV4(
                id: captureID,
                createdAtUTC: Date(),
                captureMode: captureMode,
                photoProcessingMode: photoProcessingMode,
                nightSightActive: nightSightActive,
                lensLabel: capabilities.activeLens.rawValue,
                deviceModel: capabilities.deviceModelIdentifier,
                requestedFrameCount: requestedFrameCount,
                actualCapturedFrameCount: max(rawFrames.count, renderedHEICData != nil ? 1 : 0),
                actualMergedFrameCount: mergedFrameCount,
                referenceFrameIndex: referenceFrameIndex,
                fusionPipelinePath: fusionPipelinePath,
                motionStability: motionStability,
                primaryOriginalRAWFilename: primaryRawPath,
                sourceRAWFrameFilenames: savedRawPaths,
                workingMasterLinearFilename: masterFilename,
                workingMasterWidth: masterW,
                workingMasterHeight: masterH,
                renderedHEIFFilename: renderedFilename,
                thumbnailJPEGFilename: thumbFilename,
                depthMapBinaryFilename: depthFilename,
                depthWidth: depthW,
                depthHeight: depthH,
                portraitEffectsMatteFilename: portraitMatteFilename,
                portraitMatteWidth: pMatteW,
                portraitMatteHeight: pMatteH,
                semanticSkinMatteFilename: skinFilename,
                semanticHairMatteFilename: hairFilename,
                semanticTeethMatteFilename: teethFilename,
                semanticGlassesMatteFilename: glassesFilename,
                semanticMatteWidth: semW,
                semanticMatteHeight: semH,
                cameraCalibrationFilename: calibrationFilename,
                exifMetadataFilename: exifFilename,
                editRecipeFilename: recipeFilename,
                perFrameExposures: frameTelemetry,
                depthAlignedToReference: depthPayload?.alignedToReference ?? false,
                styles3BridgeExperimentalExported: false
            )

            let manifestData = try encoder.encode(manifest)
            try manifestData.write(to: stagingURL.appendingPathComponent("manifest.v4.json"), options: .atomic)

            if fileManager.fileExists(atPath: finalURL.path) {
                try fileManager.removeItem(at: finalURL)
            }
            try fileManager.moveItem(at: stagingURL, to: finalURL)
            return manifest
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw error
        }
    }

    public func loadAllManifests() -> [AGCaptureManifestV4] {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: vaultRootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [AGCaptureManifestV4] = []
        for dir in entries {
            let manifestURL = dir.appendingPathComponent("manifest.v4.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? decoder.decode(AGCaptureManifestV4.self, from: data) else {
                continue
            }
            let hasHEIC = manifest.renderedHEIFFilename.map { fileManager.fileExists(atPath: dir.appendingPathComponent($0).path) } ?? false
            let hasRAW = manifest.primaryOriginalRAWFilename.map { fileManager.fileExists(atPath: dir.appendingPathComponent($0).path) } ?? false
            if hasHEIC || hasRAW {
                results.append(manifest)
            }
        }
        return results.sorted { $0.createdAtUTC > $1.createdAtUTC }
    }

    public func loadRecipe(for manifest: AGCaptureManifestV4) -> AGEditRecipeV4 {
        let url = bundleURL(for: manifest.id).appendingPathComponent(manifest.editRecipeFilename)
        guard let data = try? Data(contentsOf: url),
              let recipe = try? decoder.decode(AGEditRecipeV4.self, from: data) else {
            return .processZeroNeutral
        }
        return recipe
    }

    public func saveUpdatedEdit(
        manifest: AGCaptureManifestV4,
        recipe: AGEditRecipeV4,
        updatedHEICData: Data,
        updatedThumbData: Data?
    ) throws {
        let dir = bundleURL(for: manifest.id)
        guard fileManager.fileExists(atPath: dir.path) else {
            throw AGVaultError.manifestMissing(manifest.id)
        }
        var stamped = recipe
        stamped.lastModifiedUTC = Date()
        let recipeData = try encoder.encode(stamped)
        try recipeData.write(to: dir.appendingPathComponent(manifest.editRecipeFilename), options: .atomic)

        let heicName = manifest.renderedHEIFFilename ?? "rendered.heic"
        try updatedHEICData.write(to: dir.appendingPathComponent(heicName), options: .atomic)

        if let thumb = updatedThumbData {
            let thumbName = manifest.thumbnailJPEGFilename ?? "thumb.jpg"
            try thumb.write(to: dir.appendingPathComponent(thumbName), options: .atomic)
        }
    }

    public func loadPrimaryOriginalRAWData(for manifest: AGCaptureManifestV4) -> Data? {
        guard let rel = manifest.primaryOriginalRAWFilename else { return nil }
        return try? Data(contentsOf: bundleURL(for: manifest.id).appendingPathComponent(rel))
    }

    public func loadWorkingMasterLinearTexture(for manifest: AGCaptureManifestV4) -> MTLTexture? {
        guard let rel = manifest.workingMasterLinearFilename,
              let w = manifest.workingMasterWidth,
              let h = manifest.workingMasterHeight,
              let data = try? Data(contentsOf: bundleURL(for: manifest.id).appendingPathComponent(rel)) else {
            return nil
        }
        return try? renderer.loadRGBA16FloatTexture(data: data, width: w, height: h)
    }

    public func loadRenderedHEICData(for manifest: AGCaptureManifestV4) -> Data? {
        guard let rel = manifest.renderedHEIFFilename else { return nil }
        return try? Data(contentsOf: bundleURL(for: manifest.id).appendingPathComponent(rel))
    }

    public func loadThumbnailData(for manifest: AGCaptureManifestV4) -> Data? {
        if let rel = manifest.thumbnailJPEGFilename,
           let data = try? Data(contentsOf: bundleURL(for: manifest.id).appendingPathComponent(rel)) {
            return data
        }
        return loadRenderedHEICData(for: manifest)
    }

    public func loadEXIFData(for manifest: AGCaptureManifestV4) -> Data? {
        guard let rel = manifest.exifMetadataFilename else { return nil }
        return try? Data(contentsOf: bundleURL(for: manifest.id).appendingPathComponent(rel))
    }

    public func loadDepthPayload(for manifest: AGCaptureManifestV4) -> AGCapturedDepthPayload? {
        guard let rel = manifest.depthMapBinaryFilename,
              let w = manifest.depthWidth, let h = manifest.depthHeight,
              w > 0, h > 0,
              let data = try? Data(contentsOf: bundleURL(for: manifest.id).appendingPathComponent(rel)),
              data.count >= w * h * MemoryLayout<Float>.stride else {
            return nil
        }

        let floats: [Float] = data.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: Float.self)
            return Array(buf.prefix(w * h))
        }

        var matteBytes: [UInt8]? = nil
        var mw = 0
        var mh = 0
        if let mRel = manifest.portraitEffectsMatteFilename,
           let mW = manifest.portraitMatteWidth, let mH = manifest.portraitMatteHeight,
           let mData = try? Data(contentsOf: bundleURL(for: manifest.id).appendingPathComponent(mRel)),
           mData.count >= mW * mH {
            matteBytes = Array(mData.prefix(mW * mH))
            mw = mW
            mh = mH
        }

        let calData = manifest.cameraCalibrationFilename.flatMap {
            try? Data(contentsOf: bundleURL(for: manifest.id).appendingPathComponent($0))
        }

        return AGCapturedDepthPayload(
            normalizedDisparityFloats: floats,
            width: w,
            height: h,
            portraitEffectsMattePixels: matteBytes,
            matteWidth: mw,
            matteHeight: mh,
            calibrationSummaryJSON: calData,
            timestampSeconds: 0,
            alignedToReference: manifest.depthAlignedToReference
        )
    }

    public func loadSemanticMattes(for manifest: AGCaptureManifestV4) -> AGSemanticMatteBundle? {
        guard let w = manifest.semanticMatteWidth, let h = manifest.semanticMatteHeight, w > 0, h > 0 else {
            return nil
        }
        let dir = bundleURL(for: manifest.id)
        let skin = manifest.semanticSkinMatteFilename.flatMap { loadTopLeftMatteAsCIImage(at: dir.appendingPathComponent($0), width: w, height: h) }
        let hair = manifest.semanticHairMatteFilename.flatMap { loadTopLeftMatteAsCIImage(at: dir.appendingPathComponent($0), width: w, height: h) }
        let teeth = manifest.semanticTeethMatteFilename.flatMap { loadTopLeftMatteAsCIImage(at: dir.appendingPathComponent($0), width: w, height: h) }
        let glasses = manifest.semanticGlassesMatteFilename.flatMap { loadTopLeftMatteAsCIImage(at: dir.appendingPathComponent($0), width: w, height: h) }

        if skin == nil && hair == nil && teeth == nil && glasses == nil { return nil }
        return AGSemanticMatteBundle(skinMatteImage: skin, hairMatteImage: hair, teethMatteImage: teeth, glassesMatteImage: glasses)
    }

    public func deleteBundle(id: UUID) throws {
        let dir = bundleURL(for: id)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }
    }

    public func exportToApplePhotos(manifest: AGCaptureManifestV4, exportOriginalDNG: Bool = false) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw AGVaultError.photosPermissionDenied
        }

        let payloadData: Data
        let resourceType: PHAssetResourceType
        if exportOriginalDNG {
            guard let raw = loadPrimaryOriginalRAWData(for: manifest) else {
                throw AGVaultError.exportFailed("No original DNG file exists for this capture.")
            }
            payloadData = raw
            resourceType = .photo
        } else {
            guard let heic = loadRenderedHEICData(for: manifest) else {
                throw AGVaultError.exportFailed("No rendered HEIC exists for this capture.")
            }
            payloadData = heic
            resourceType = .photo
        }

        let exportFilename = exportOriginalDNG
            ? "OPcamera_\(manifest.id.uuidString.prefix(8)).dng"
            : "OPcamera_\(manifest.id.uuidString.prefix(8)).heic"

        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            let opts = PHAssetResourceCreationOptions()
            opts.originalFilename = exportFilename
            req.addResource(with: resourceType, data: payloadData, options: opts)
        }
    }

    private func rasterizeMatteL8(_ image: CIImage) -> (Data, Int, Int)? {
        let extent = image.extent.integral
        let w = min(768, max(1, Int(extent.width)))
        let h = min(768, max(1, Int(extent.height)))
        let bytes = renderer.renderCIImageToTopLeftL8Bytes(image, width: w, height: h)
        return (Data(bytes), w, h)
    }

    private func loadTopLeftMatteAsCIImage(at url: URL, width: Int, height: Int) -> CIImage? {
        guard let data = try? Data(contentsOf: url), data.count >= width * height else { return nil }
        // Stored top-left; CIImage(bitmapData:...) expects top-left in CoreImage's standard bitmap convention
        return CIImage(
            bitmapData: data,
            bytesPerRow: width,
            size: CGSize(width: width, height: height),
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        )
    }
}
