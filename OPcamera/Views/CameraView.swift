import SwiftUI

public struct CameraView: View {
    @EnvironmentObject private var appState: AppState
    @State private var focusReticlePoint: CGPoint? = nil

    public init() {}

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            AGCameraPreviewView(session: appState.cameraEngine.session) { devicePt, viewPt in
                appState.cameraEngine.focusAndExpose(at: devicePt)
                if appState.captureMode == .portrait {
                    appState.portraitSettings.focusPointNormalized = devicePt
                }
                withAnimation(.easeOut(duration: 0.15)) {
                    focusReticlePoint = viewPt
                }
                Task {
                    try? await Task.sleep(for: .seconds(1.1))
                    withAnimation(.easeOut(duration: 0.25)) {
                        focusReticlePoint = nil
                    }
                }
            }
            .ignoresSafeArea()

            if let pt = focusReticlePoint {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.yellow, lineWidth: 1.5)
                    .frame(width: 68, height: 68)
                    .position(pt)
                    .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                topStatusAndQuickBar
                    .padding(.top, 8)
                    .padding(.horizontal, 12)

                Spacer()

                if let toast = appState.lastSavedToast {
                    Text(toast)
                        .font(.caption.bold())
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 8)
                }

                if appState.isCapturing {
                    captureProgressCard
                        .padding(.horizontal, 20)
                        .padding(.bottom, 12)
                }

                modeContextualStrip
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)

                lensSelectorRow
                    .padding(.bottom, 12)

                strictThreeModeBar
                    .padding(.bottom, 14)

                bottomShutterRow
                    .padding(.horizontal, 28)
                    .padding(.bottom, 20)
            }
        }
        .task {
            await appState.startCamera()
        }
        .onDisappear {
            appState.stopCamera()
        }
        .sheet(isPresented: $appState.isGalleryPresented) {
            GalleryView()
                .environmentObject(appState)
        }
        .sheet(isPresented: $appState.isSettingsDrawerPresented) {
            modeSettingsSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert("Camera Notice", isPresented: Binding(
            get: { appState.errorMessage != nil },
            set: { if !$0 { appState.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { appState.errorMessage = nil }
        } message: {
            Text(appState.errorMessage ?? "")
        }
    }

    private var topStatusAndQuickBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    appState.cycleFaceSmoothingMode()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "face.smiling")
                            .font(.caption)
                        Text("SKIN: \(appState.faceSmoothingMode.rawValue)")
                            .font(.caption2.bold())
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(appState.faceSmoothingMode == .off ? Color.white.opacity(0.14) : Color.yellow.opacity(0.88))
                    .foregroundStyle(appState.faceSmoothingMode == .off ? .white : .black)
                    .clipShape(Capsule())
                }

                Menu {
                    ForEach(AGTexturePreset.allCases) { preset in
                        Button {
                            appState.texturePreset = preset
                        } label: {
                            if appState.texturePreset == preset {
                                Label(preset.rawValue, systemImage: "checkmark")
                            } else {
                                Text(preset.rawValue)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.caption2)
                        Text(appState.texturePreset.rawValue)
                            .font(.caption2.bold())
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(appState.texturePreset == .standard ? Color.white.opacity(0.14) : Color.orange.opacity(0.85))
                    .foregroundStyle(appState.texturePreset == .standard ? .white : .black)
                    .clipShape(Capsule())
                }

                Spacer()

                HStack(spacing: 4) {
                    Circle()
                        .fill(stabilityColor)
                        .frame(width: 6, height: 6)
                    Text(appState.motionStability.rawValue)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
            }

            HStack(spacing: 8) {
                Text(appState.capabilities.supportsBayerRAW ? "BAYER RAW READY" : "LINEAR STILL FALLBACK")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(appState.capabilities.supportsBayerRAW ? .green : .orange)

                if appState.captureMode == .portrait {
                    Text(appState.capabilities.isDepthDataDeliverySupported ? "· APPLE DEPTH READY" : "· NO DEPTH ON LENS")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(appState.capabilities.isDepthDataDeliverySupported ? .cyan : .orange)
                }

                Spacer()

                if appState.activeRequestedFrameCount > 1 {
                    Text("\(appState.activeRequestedFrameCount) FRAMES")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.yellow)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private var stabilityColor: Color {
        switch appState.motionStability {
        case .tripodStable: return .green
        case .handheldSteady: return .yellow
        case .handheldMoving: return .red
        }
    }

    @ViewBuilder
    private var modeContextualStrip: some View {
        switch appState.captureMode {
        case .photo:
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(AGPhotoProcessingMode.allCases) { proc in
                        let isSelected = appState.photoProcessingMode == proc
                        Button {
                            appState.photoProcessingMode = proc
                        } label: {
                            Text(proc.shortLabel)
                                .font(.caption2.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(isSelected ? Color.yellow : Color.black.opacity(0.55))
                                .foregroundStyle(isSelected ? .black : .white)
                                .clipShape(Capsule())
                        }
                    }
                }

                if appState.photoProcessingMode == .hdrPlus || appState.photoProcessingMode == .hdrEnhanced {
                    let choices = appState.capabilities.selectableFrameCounts(for: .photo, processing: appState.photoProcessingMode)
                    HStack(spacing: 6) {
                        Text("FRAMES:")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                        ForEach(choices, id: \.self) { count in
                            let current = appState.photoProcessingMode == .hdrPlus ? appState.hdrPlusFrameCount : appState.hdrEnhancedFrameCount
                            Button {
                                if appState.photoProcessingMode == .hdrPlus {
                                    appState.hdrPlusFrameCount = count
                                } else {
                                    appState.hdrEnhancedFrameCount = count
                                }
                            } label: {
                                Text("\(count)")
                                    .font(.caption2.monospaced().bold())
                                    .frame(width: 28, height: 24)
                                    .background(current == count ? Color.white : Color.white.opacity(0.15))
                                    .foregroundStyle(current == count ? .black : .white)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))

        case .portrait:
            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    Button {
                        appState.portraitSettings.nightSightEnabled.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "moon.stars.fill")
                            Text(appState.portraitSettings.nightSightEnabled ? "NIGHT SIGHT ON" : "NIGHT SIGHT OFF")
                                .font(.caption2.bold())
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(appState.portraitSettings.nightSightEnabled ? Color.indigo : Color.white.opacity(0.16))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                    }

                    Text(String(format: "Sim f/%.1f", appState.portraitSettings.simulatedApertureFStop))
                        .font(.caption2.monospaced().bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.yellow)
                }

                if appState.portraitSettings.nightSightEnabled {
                    nightSightQuickSelectors
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))

        case .nightSight:
            VStack(spacing: 6) {
                nightSightQuickSelectors
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var nightSightQuickSelectors: some View {
        VStack(spacing: 6) {
            let counts = appState.capabilities.selectableFrameCounts(for: .nightSight, processing: .hdrPlus)
            HStack(spacing: 6) {
                Text("FRAMES:")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
                ForEach(counts, id: \.self) { c in
                    Button {
                        appState.nightSightSettings.frameCount = c
                    } label: {
                        Text("\(c)")
                            .font(.caption2.monospaced().bold())
                            .frame(width: 26, height: 22)
                            .background(appState.nightSightSettings.frameCount == c ? Color.indigo : Color.white.opacity(0.16))
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                }
            }

            HStack(spacing: 6) {
                Button {
                    appState.nightSightSettings.exposureMode = (appState.nightSightSettings.exposureMode == .automatic) ? .manual : .automatic
                } label: {
                    Text(appState.nightSightSettings.exposureMode == .automatic ? "EXP: AUTO" : "EXP: MANUAL")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.yellow.opacity(0.9), in: Capsule())
                        .foregroundStyle(.black)
                }

                if appState.nightSightSettings.exposureMode == .manual {
                    let stops = appState.capabilities.supportedManualExposureDurations()
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(stops, id: \.self) { dur in
                                let selected = abs(appState.nightSightSettings.manualExposureDurationSeconds - dur) < 0.002
                                Button {
                                    appState.nightSightSettings.manualExposureDurationSeconds = dur
                                } label: {
                                    Text(agFormatShutterDuration(dur))
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 4)
                                        .background(selected ? Color.white : Color.white.opacity(0.15), in: Capsule())
                                        .foregroundStyle(selected ? .black : .white)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 210)
                }
            }
        }
    }

    private var captureProgressCard: some View {
        VStack(spacing: 8) {
            HStack {
                Text(appState.captureProgress.phase.rawValue)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                Spacer()
                if appState.captureProgress.requestedFrames > 1 {
                    Text("\(appState.captureProgress.capturedFrames)/\(appState.captureProgress.requestedFrames)")
                        .font(.caption.monospaced().bold())
                        .foregroundStyle(.yellow)
                }
            }
            ProgressView(value: appState.captureProgress.fractionCompleted)
                .tint(.yellow)

            HStack {
                Text(appState.captureProgress.statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                if appState.captureProgress.canCancel {
                    Button("Cancel", role: .destructive) {
                        appState.cancelCapture()
                    }
                    .font(.caption.bold())
                }
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var lensSelectorRow: some View {
        HStack(spacing: 12) {
            ForEach(AGLensChoice.allCases) { lens in
                let isSelected = appState.selectedLens == lens
                Button {
                    appState.selectLens(lens)
                } label: {
                    Text(lens.rawValue)
                        .font(.caption2.bold())
                        .frame(width: 44, height: 28)
                        .background(isSelected ? Color.yellow : Color.black.opacity(0.5))
                        .foregroundStyle(isSelected ? .black : .white)
                        .clipShape(Capsule())
                }
            }
        }
    }

    private var strictThreeModeBar: some View {
        HStack(spacing: 26) {
            ForEach(AGCaptureMode.allCases) { mode in
                let selected = appState.captureMode == mode
                Button {
                    appState.selectMode(mode)
                } label: {
                    Text(mode.rawValue)
                        .font(.system(size: 13, weight: selected ? .bold : .medium))
                        .foregroundStyle(selected ? .yellow : .white.opacity(0.75))
                }
                .disabled(appState.isCapturing)
            }
        }
    }

    private var bottomShutterRow: some View {
        HStack {
            Button {
                appState.refreshVault()
                appState.isGalleryPresented = true
            } label: {
                ZStack {
                    if let thumb = appState.latestThumbnail {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color.white.opacity(0.15)
                        Image(systemName: "photo.on.rectangle")
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.5), lineWidth: 1))
            }

            Spacer()

            Button {
                appState.triggerShutter()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 4)
                        .frame(width: 78, height: 78)
                    Circle()
                        .fill(shutterFillColor)
                        .frame(width: 64, height: 64)
                }
            }
            .disabled(appState.isCapturing)

            Spacer()

            Button {
                appState.isSettingsDrawerPresented = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.title3)
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.15), in: Circle())
                    .foregroundStyle(.white)
            }
        }
    }

    private var shutterFillColor: Color {
        if appState.isCapturing { return .gray }
        if appState.captureMode == .nightSight || (appState.captureMode == .portrait && appState.portraitSettings.nightSightEnabled) {
            return .indigo
        }
        return .white
    }

    private var modeSettingsSheet: some View {
        NavigationStack {
            Form {
                Section("Face Smoothing & Texture (Styles 3-Inspired)") {
                    Picker("Face Smoothing", selection: $appState.faceSmoothingMode) {
                        ForEach(AGFaceSmoothingMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

                    if appState.faceSmoothingMode != .off {
                        VStack(alignment: .leading) {
                            Text("Smoothing Intensity: \(Int(appState.faceSmoothingIntensity * 100))%")
                            Slider(value: $appState.faceSmoothingIntensity, in: 0...1)
                        }
                    }

                    Picker("Texture Preset", selection: $appState.texturePreset) {
                        ForEach(AGTexturePreset.allCases) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }

                    VStack(alignment: .leading) {
                        Text("Texture Intensity: \(Int(appState.textureIntensity * 100))%")
                        Slider(value: $appState.textureIntensity, in: 0...1)
                    }

                    VStack(alignment: .leading) {
                        Text("Natural Pore Preservation: \(Int(appState.porePreservation * 100))%")
                        Slider(value: $appState.porePreservation, in: 0.35...1.0)
                    }

                    VStack(alignment: .leading) {
                        Text("Film Grain: \(Int(appState.filmGrainAmount * 100))%")
                        Slider(value: $appState.filmGrainAmount, in: 0...1)
                    }
                }

                if appState.captureMode == .portrait {
                    Section("Portrait & Computational Aperture Simulation") {
                        Toggle("Portrait Night Sight (Multi-Frame + Depth)", isOn: $appState.portraitSettings.nightSightEnabled)

                        VStack(alignment: .leading) {
                            Text(String(format: "Simulated Aperture: f/%.1f", appState.portraitSettings.simulatedApertureFStop))
                            Slider(value: $appState.portraitSettings.simulatedApertureFStop, in: 1.4...16.0, step: 0.1)
                            Text(AGPortraitSettings.apertureDisclaimer)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading) {
                            Text("Blur Strength: \(Int(appState.portraitSettings.blurStrength * 100))%")
                            Slider(value: $appState.portraitSettings.blurStrength, in: 0...1)
                        }
                    }
                }

                if appState.captureMode == .nightSight || (appState.captureMode == .portrait && appState.portraitSettings.nightSightEnabled) {
                    Section("Night Sight Processing") {
                        VStack(alignment: .leading) {
                            Text("Chroma-First Noise Reduction: \(Int(appState.nightSightSettings.noiseReductionStrength * 100))%")
                            Slider(value: $appState.nightSightSettings.noiseReductionStrength, in: 0...1)
                        }
                        Toggle("Apply Face Retouching After Stacking", isOn: $appState.nightSightSettings.applyFaceRetouching)
                    }
                }

                Section("Hardware Capability Diagnostics") {
                    LabeledContent("Device", value: appState.capabilities.deviceModelIdentifier)
                    LabeledContent("Active Lens", value: appState.capabilities.activeLens.rawValue)
                    LabeledContent("Bayer RAW Formats", value: appState.capabilities.availableBayerRawPixelFormats.isEmpty ? "None on active lens" : appState.capabilities.availableBayerRawPixelFormats.map(agFourCCString).joined(separator: ", "))
                    LabeledContent("Max Bracket Count", value: "\(appState.capabilities.maxBracketedCapturePhotoCount)")
                    LabeledContent("Shutter Range", value: "\(agFormatShutterDuration(appState.capabilities.minExposureDurationSeconds)) – \(agFormatShutterDuration(appState.capabilities.maxExposureDurationSeconds))")
                    LabeledContent("ISO Range", value: "\(Int(appState.capabilities.minISO)) – \(Int(appState.capabilities.maxISO))")
                    LabeledContent("Apple Depth Delivery", value: appState.capabilities.isDepthDataDeliverySupported ? "Supported" : "Unavailable")
                    LabeledContent("Portrait Effects Matte", value: appState.capabilities.isPortraitEffectsMatteSupported ? "Supported" : "Unavailable")
                }
            }
            .navigationTitle("OPcamera V4 Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { appState.isSettingsDrawerPresented = false }
                }
            }
        }
    }
}
