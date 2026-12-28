import Foundation
import SwiftUI
import UIKit

@MainActor
public final class AppState: ObservableObject {
    public let cameraEngine = AGCameraEngine()
    public let vaultEngine = AGPhotoLibraryEngine()
    public lazy var captureEngine = AGCaptureEngine(cameraEngine: cameraEngine, vaultEngine: vaultEngine)
    public lazy var editorEngine = AGPhotoEditorEngine(vaultEngine: vaultEngine)

    @Published public var captureMode: AGCaptureMode = .photo
    @Published public var photoProcessingMode: AGPhotoProcessingMode = .hdrPlus
    @Published public var selectedLens: AGLensChoice = .mainWide

    @Published public var hdrPlusFrameCount: Int = 7
    @Published public var hdrEnhancedFrameCount: Int = 5

    @Published public var nightSightSettings = AGNightSightSettings()
    @Published public var portraitSettings = AGPortraitSettings()

    @Published public var faceSmoothingMode: AGFaceSmoothingMode = .off {
        didSet {
            if faceSmoothingMode == .off {
                faceSmoothingIntensity = 0.0
            } else if faceSmoothingIntensity <= 0.01 || oldValue != faceSmoothingMode {
                faceSmoothingIntensity = faceSmoothingMode.defaultIntensity
            }
        }
    }
    @Published public var faceSmoothingIntensity: Float = 0.0
    @Published public var texturePreset: AGTexturePreset = .standard {
        didSet {
            if texturePreset == .standard {
                textureIntensity = 0.0
                porePreservation = 1.0
            } else if oldValue != texturePreset {
                textureIntensity = texturePreset.defaultTextureIntensity
                porePreservation = texturePreset.defaultPorePreservation
            }
        }
    }
    @Published public var textureIntensity: Float = 0.0
    @Published public var porePreservation: Float = 0.90
    @Published public var filmGrainAmount: Float = 0.0

    @Published public var capabilities = AGCameraHardwareCapabilities()
    @Published public var motionStability: AGMotionStability = .handheldSteady
    @Published public var captureProgress = AGCaptureProgress()
    @Published public var isCapturing: Bool = false
    @Published public var errorMessage: String? = nil
    @Published public var lastSavedToast: String? = nil

    @Published public var vaultManifests: [AGCaptureManifestV4] = []
    @Published public var latestThumbnail: UIImage? = nil
    @Published public var isGalleryPresented: Bool = false
    @Published public var isSettingsDrawerPresented: Bool = false

    private var motionPollingTask: Task<Void, Never>?

    public init() {
        refreshVault()
    }

    public func startCamera() async {
        do {
            let caps = try await cameraEngine.configureAndStart(lens: selectedLens, mode: captureMode)
            self.capabilities = caps
            syncSelectionsToCapabilities()
            startMotionPolling()
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    public func stopCamera() {
        motionPollingTask?.cancel()
        motionPollingTask = nil
        cameraEngine.stopSession()
    }

    public func selectMode(_ mode: AGCaptureMode) {
        guard captureMode != mode else { return }
        captureMode = mode
        Task {
            let caps = await cameraEngine.updateModeConfiguration(mode)
            self.capabilities = caps
            syncSelectionsToCapabilities()
        }
    }

    public func selectLens(_ lens: AGLensChoice) {
        guard selectedLens != lens else { return }
        selectedLens = lens
        Task {
            do {
                let caps = try await cameraEngine.switchLens(lens, mode: captureMode)
                self.capabilities = caps
                syncSelectionsToCapabilities()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func cycleFaceSmoothingMode() {
        switch faceSmoothingMode {
        case .off: faceSmoothingMode = .natural
        case .natural: faceSmoothingMode = .smooth
        case .smooth: faceSmoothingMode = .off
        }
    }

    public var activeRequestedFrameCount: Int {
        switch captureMode {
        case .nightSight:
            return nightSightSettings.frameCount
        case .portrait:
            return portraitSettings.nightSightEnabled ? nightSightSettings.frameCount : 1
        case .photo:
            switch photoProcessingMode {
            case .standardProcessed, .processZeroRAW: return 1
            case .hdrPlus: return hdrPlusFrameCount
            case .hdrEnhanced: return hdrEnhancedFrameCount
            }
        }
    }

    public func triggerShutter() {
        guard !isCapturing else { return }
        isCapturing = true
        errorMessage = nil

        let request = AGCaptureRequest(
            mode: captureMode,
            photoProcessing: photoProcessingMode,
            requestedFrameCount: activeRequestedFrameCount,
            nightSight: nightSightSettings,
            portrait: portraitSettings,
            faceSmoothingMode: faceSmoothingMode,
            faceSmoothingIntensity: faceSmoothingIntensity,
            texturePreset: texturePreset,
            textureIntensity: textureIntensity,
            porePreservation: porePreservation,
            filmGrainAmount: filmGrainAmount
        )
        let capsSnapshot = capabilities

        Task {
            do {
                let manifest = try await captureEngine.executeCapture(
                    request: request,
                    capabilities: capsSnapshot
                ) { [weak self] progress in
                    Task { @MainActor in
                        self?.captureProgress = progress
                    }
                }
                self.isCapturing = false
                self.captureProgress = AGCaptureProgress(phase: .idle)
                self.refreshVault()
                self.lastSavedToast = "Saved \(manifest.modeBadgeLabel)"
                try? await Task.sleep(for: .seconds(2.2))
                if self.lastSavedToast == "Saved \(manifest.modeBadgeLabel)" {
                    self.lastSavedToast = nil
                }
            } catch AGCaptureError.cancelled {
                self.isCapturing = false
                self.captureProgress = AGCaptureProgress(phase: .cancelled, statusMessage: "Cancelled")
            } catch {
                self.isCapturing = false
                self.captureProgress = AGCaptureProgress(phase: .failed, statusMessage: error.localizedDescription)
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func cancelCapture() {
        captureEngine.cancelActiveCapture()
    }

    public func refreshVault() {
        let items = vaultEngine.loadAllManifests()
        self.vaultManifests = items
        if let first = items.first, let data = vaultEngine.loadThumbnailData(for: first), let img = UIImage(data: data) {
            self.latestThumbnail = img
        } else {
            self.latestThumbnail = nil
        }
    }

    private func syncSelectionsToCapabilities() {
        let hdrChoices = capabilities.selectableFrameCounts(for: .photo, processing: .hdrPlus)
        if !hdrChoices.contains(hdrPlusFrameCount), let best = hdrChoices.last {
            hdrPlusFrameCount = best
        }
        let enhChoices = capabilities.selectableFrameCounts(for: .photo, processing: .hdrEnhanced)
        if !enhChoices.contains(hdrEnhancedFrameCount), let best = enhChoices.last {
            hdrEnhancedFrameCount = best
        }
        let nsChoices = capabilities.selectableFrameCounts(for: .nightSight, processing: .hdrPlus)
        if !nsChoices.contains(nightSightSettings.frameCount), let best = nsChoices.last {
            nightSightSettings.frameCount = best
        }
        nightSightSettings.manualExposureDurationSeconds = capabilities.clampExposureDuration(
            nightSightSettings.manualExposureDurationSeconds
        )
    }

    private func startMotionPolling() {
        motionPollingTask?.cancel()
        motionPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, !Task.isCancelled else { break }
                self.motionStability = self.cameraEngine.motionAnalyzer.currentStamp().stability
            }
        }
    }
}
