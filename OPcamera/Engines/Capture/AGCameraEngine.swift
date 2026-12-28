import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreImage
import UIKit

public struct AGCompanionDepthSample: @unchecked Sendable {
    public let depthData: AVDepthData
    public let timestampSeconds: Double
    public let motionStamp: AGMotionStamp
}

public enum AGCameraEngineError: Error, LocalizedError, Sendable {
    case cameraPermissionDenied
    case deviceUnavailable(AGLensChoice)
    case sessionConfigurationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .cameraPermissionDenied: return "Camera access was denied. Enable Camera access in Settings."
        case .deviceUnavailable(let lens): return "Camera lens \(lens.rawValue) is unavailable on this device."
        case .sessionConfigurationFailed(let msg): return "Camera session configuration failed: \(msg)"
        }
    }
}

/// Serialized AVFoundation camera session controller strictly scoped to still photography.
/// Enforces AVFoundation's exact depth/matte enable & disable dependency order so switching
/// between PHOTO, PORTRAIT, and NIGHT SIGHT never throws NSInvalidArgumentException.
public final class AGCameraEngine: NSObject, @unchecked Sendable {
    public let session = AVCaptureSession()
    public let photoOutput = AVCapturePhotoOutput()
    private let depthDataOutput = AVCaptureDepthDataOutput()

    public let sessionQueue = DispatchQueue(label: "com.opcamera.session", qos: .userInitiated)
    private let depthQueue = DispatchQueue(label: "com.opcamera.depthstream", qos: .userInitiated)

    public let motionAnalyzer = AGMotionAnalyzer()

    private let stateLock = NSLock()
    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var currentLens: AGLensChoice = .mainWide
    private var isConfigured = false
    private var depthRingBuffer: [AGCompanionDepthSample] = []
    private let maxDepthRingCount = 6

    public override init() {
        super.init()
    }

    public func requestPermissions() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        default:
            return false
        }
    }

    public func configureAndStart(lens: AGLensChoice = .mainWide, mode: AGCaptureMode = .photo) async throws -> AGCameraHardwareCapabilities {
        let authorized = await requestPermissions()
        guard authorized else {
            throw AGCameraEngineError.cameraPermissionDenied
        }

        motionAnalyzer.start()

        return try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: AGCameraEngineError.sessionConfigurationFailed("Engine deallocated"))
                    return
                }
                do {
                    try self.configureSessionOnQueue(lens: lens, mode: mode)
                    if !self.session.isRunning {
                        self.session.startRunning()
                    }
                    continuation.resume(returning: self.inspectCapabilitiesOnQueue())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func stopSession() {
        motionAnalyzer.stop()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    public func switchLens(_ lens: AGLensChoice, mode: AGCaptureMode) async throws -> AGCameraHardwareCapabilities {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: AGCameraEngineError.sessionConfigurationFailed("Engine deallocated"))
                    return
                }
                do {
                    try self.configureSessionOnQueue(lens: lens, mode: mode)
                    continuation.resume(returning: self.inspectCapabilitiesOnQueue())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func updateModeConfiguration(_ mode: AGCaptureMode) async -> AGCameraHardwareCapabilities {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: AGCameraHardwareCapabilities())
                    return
                }
                // Switching into/out of Portrait on 1x may switch between single Wide (Bayer RAW) and LiDAR Depth camera
                do {
                    try self.configureSessionOnQueue(lens: self.currentLens, mode: mode)
                } catch {
                    self.session.beginConfiguration()
                    self.applyDepthAndMatteFlagsOnQueue(wantsDepth: mode == .portrait)
                    self.session.commitConfiguration()
                }
                continuation.resume(returning: self.inspectCapabilitiesOnQueue())
            }
        }
    }

    public func focusAndExpose(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.getActiveDevice() else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .continuousAutoExposure
                }
            } catch {}
        }
    }

    public func setCustomExposureOnQueue(durationSeconds: Double, iso: Float) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async { [weak self] in
                guard let self, let device = self.getActiveDevice() else {
                    continuation.resume()
                    return
                }
                let fmt = device.activeFormat
                let minD = CMTimeGetSeconds(fmt.minExposureDuration)
                let maxD = CMTimeGetSeconds(fmt.maxExposureDuration)
                let clampedD = min(max(durationSeconds, minD), maxD)
                let clampedISO = min(max(iso, fmt.minISO), fmt.maxISO)
                let cmDuration = CMTime(seconds: clampedD, preferredTimescale: 1_000_000_000)

                do {
                    try device.lockForConfiguration()
                    device.setExposureModeCustom(duration: cmDuration, iso: clampedISO) { _ in
                        continuation.resume()
                    }
                    device.unlockForConfiguration()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func restoreContinuousAutoExposure() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.getActiveDevice() else { return }
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    public func currentExposureReadings() -> (iso: Float, durationSeconds: Double) {
        stateLock.lock()
        let dev = currentDevice
        stateLock.unlock()
        guard let dev else { return (100, 1.0 / 60.0) }
        return (dev.iso, max(1e-5, CMTimeGetSeconds(dev.exposureDuration)))
    }

    public func getActiveDevice() -> AVCaptureDevice? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentDevice
    }

    public func nearestCompanionDepthSample(to timestampSeconds: Double) -> AGCompanionDepthSample? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !depthRingBuffer.isEmpty else { return nil }
        return depthRingBuffer.min {
            abs($0.timestampSeconds - timestampSeconds) < abs($1.timestampSeconds - timestampSeconds)
        }
    }

    // MARK: - Private Session Setup

    private func configureSessionOnQueue(lens: AGLensChoice, mode: AGCaptureMode) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.sessionPreset = .photo
        let wantsDepth = (mode == .portrait)
        let device = try resolveCameraDevice(for: lens, wantsDepth: wantsDepth)

        // Disable depth/matte flags in strict reverse dependency order BEFORE swapping inputs
        if isConfigured {
            applyDepthAndMatteFlagsOnQueue(wantsDepth: false)
        }

        if let existingInput = currentInput {
            session.removeInput(existingInput)
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw AGCameraEngineError.sessionConfigurationFailed("Cannot add camera input for \(lens.rawValue)")
        }
        session.addInput(input)

        stateLock.lock()
        currentDevice = device
        currentInput = input
        currentLens = lens
        depthRingBuffer.removeAll()
        stateLock.unlock()

        if !isConfigured {
            guard session.canAddOutput(photoOutput) else {
                throw AGCameraEngineError.sessionConfigurationFailed("Cannot add AVCapturePhotoOutput")
            }
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .quality

            if session.canAddOutput(depthDataOutput) {
                session.addOutput(depthDataOutput)
                depthDataOutput.isFilteringEnabled = true
                depthDataOutput.setDelegate(self, callbackQueue: depthQueue)
            }
            isConfigured = true
        }

        // Pick safest high-resolution dimensions (<= 4032x3024 preferred for multi-frame RAW bracket stability)
        let supportedDims = device.activeFormat.supportedMaxPhotoDimensions
        let safe12MP = supportedDims
            .filter { $0.width <= 4032 && $0.height <= 3024 }
            .max { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
        if let chosenDims = safe12MP ?? supportedDims.first {
            photoOutput.maxPhotoDimensions = chosenDims
        }

        // Enable depth/matte flags in strict forward dependency order
        applyDepthAndMatteFlagsOnQueue(wantsDepth: wantsDepth)
    }

    /// Strict AVFoundation enable/disable dependency ordering:
    /// - Enable:  Depth -> PortraitEffectsMatte -> SemanticSegmentationMattes
    /// - Disable: SemanticSegmentationMattes -> PortraitEffectsMatte -> Depth
    private func applyDepthAndMatteFlagsOnQueue(wantsDepth: Bool) {
        if wantsDepth {
            if photoOutput.isDepthDataDeliverySupported {
                photoOutput.isDepthDataDeliveryEnabled = true
            }
            if photoOutput.isPortraitEffectsMatteDeliverySupported && photoOutput.isDepthDataDeliveryEnabled {
                photoOutput.isPortraitEffectsMatteDeliveryEnabled = true
            }
            if photoOutput.isDepthDataDeliveryEnabled && !photoOutput.availableSemanticSegmentationMatteTypes.isEmpty {
                photoOutput.enabledSemanticSegmentationMatteTypes = photoOutput.availableSemanticSegmentationMatteTypes
            }
            if let depthConn = depthDataOutput.connection(with: .depthData) {
                depthConn.isEnabled = true
            }
        } else {
            if let depthConn = depthDataOutput.connection(with: .depthData) {
                depthConn.isEnabled = false
            }
            photoOutput.enabledSemanticSegmentationMatteTypes = []
            if photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                photoOutput.isPortraitEffectsMatteDeliveryEnabled = false
            }
            if photoOutput.isDepthDataDeliveryEnabled {
                photoOutput.isDepthDataDeliveryEnabled = false
            }
        }
    }

    private func resolveCameraDevice(for lens: AGLensChoice, wantsDepth: Bool) throws -> AVCaptureDevice {
        switch lens {
        case .frontTrueDepth:
            if let td = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) { return td }
            if let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) { return front }
            throw AGCameraEngineError.deviceUnavailable(lens)

        case .ultraWide:
            if let uw = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) { return uw }
            throw AGCameraEngineError.deviceUnavailable(lens)

        case .telephoto:
            if wantsDepth, let dual = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back) { return dual }
            if let tele = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back) { return tele }
            throw AGCameraEngineError.deviceUnavailable(lens)

        case .mainWide:
            if wantsDepth {
                if let lidar = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) { return lidar }
                if let dualWide = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) { return dualWide }
            }
            if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) { return wide }
            throw AGCameraEngineError.deviceUnavailable(lens)
        }
    }

    private func inspectCapabilitiesOnQueue() -> AGCameraHardwareCapabilities {
        let device = getActiveDevice()
        let rawFormats = photoOutput.availableRawPhotoPixelFormatTypes.filter {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }
        let preferredBayer = rawFormats.first

        let fmt = device?.activeFormat
        let minDur = fmt.map { CMTimeGetSeconds($0.minExposureDuration) } ?? (1.0 / 10000.0)
        let maxDur = fmt.map { CMTimeGetSeconds($0.maxExposureDuration) } ?? 1.0
        let minISO = fmt?.minISO ?? 50
        let maxISO = fmt?.maxISO ?? 3200
        let dims = photoOutput.maxPhotoDimensions

        let semanticNames = photoOutput.availableSemanticSegmentationMatteTypes.map { $0.rawValue }
        let depthSupported = photoOutput.isDepthDataDeliverySupported
        let simultaneousSupport = (preferredBayer != nil) && depthSupported && !photoOutput.isAppleProRAWEnabled

        return AGCameraHardwareCapabilities(
            deviceModelIdentifier: Self.hardwareModelIdentifier(),
            activeLens: currentLens,
            availableBayerRawPixelFormats: rawFormats,
            preferredBayerRawPixelFormat: preferredBayer,
            maxBracketedCapturePhotoCount: photoOutput.maxBracketedCapturePhotoCount,
            minExposureDurationSeconds: minDur,
            maxExposureDurationSeconds: maxDur,
            minISO: minISO,
            maxISO: maxISO,
            isDepthDataDeliverySupported: depthSupported,
            isPortraitEffectsMatteSupported: photoOutput.isPortraitEffectsMatteDeliverySupported,
            supportedSemanticMatteTypes: semanticNames,
            supportsSimultaneousRawAndDepth: simultaneousSupport,
            maxPhotoWidth: dims.width,
            maxPhotoHeight: dims.height,
            thermalState: ProcessInfo.processInfo.thermalState
        )
    }

    private static func hardwareModelIdentifier() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(validatingUTF8: $0) ?? "iPhone"
            }
        }
    }
}

extension AGCameraEngine: AVCaptureDepthDataOutputDelegate {
    public func depthDataOutput(
        _ output: AVCaptureDepthDataOutput,
        didOutput depthData: AVDepthData,
        timestamp: CMTime,
        connection: AVCaptureConnection
    ) {
        let sample = AGCompanionDepthSample(
            depthData: depthData,
            timestampSeconds: CMTimeGetSeconds(timestamp),
            motionStamp: motionAnalyzer.currentStamp()
        )
        stateLock.lock()
        depthRingBuffer.append(sample)
        if depthRingBuffer.count > maxDepthRingCount {
            depthRingBuffer.removeFirst(depthRingBuffer.count - maxDepthRingCount)
        }
        stateLock.unlock()
    }
}
