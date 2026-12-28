import SwiftUI

public struct PhotoEditorView: View {
    public let manifest: AGCaptureManifestV4

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private enum EditorTab: String, CaseIterable, Identifiable {
        case skin = "Skin"
        case texture = "Texture"
        case light = "Light"
        case portrait = "Portrait"
        case info = "Info"
        var id: String { rawValue }
    }

    @State private var recipe: AGEditRecipeV4 = .processZeroNeutral
    @State private var selectedTab: EditorTab = .skin
    @State private var previewImage: UIImage? = nil
    @State private var originalImage: UIImage? = nil
    @State private var isComparingOriginal: Bool = false
    @State private var isRendering: Bool = false
    @State private var statusMessage: String? = nil
    @State private var renderTask: Task<Void, Never>? = nil

    public init(manifest: AGCaptureManifestV4) {
        self.manifest = manifest
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if let displayImg = (isComparingOriginal ? originalImage : previewImage) ?? previewImage {
                        GeometryReader { geo in
                            Image(uiImage: displayImg)
                                .resizable()
                                .scaledToFit()
                                .frame(width: geo.size.width, height: geo.size.height)
                                .contentShape(Rectangle())
                                .onTapGesture { loc in
                                    guard selectedTab == .portrait && manifest.hasGenuineDepth else { return }
                                    let nx = Float(max(0, min(1, loc.x / max(1, geo.size.width))))
                                    let ny = Float(max(0, min(1, loc.y / max(1, geo.size.height))))
                                    recipe.focusPointX = nx
                                    recipe.focusPointY = ny
                                    recipe.portraitBlurEnabled = true
                                    schedulePreviewRender()
                                }
                        }
                    } else {
                        ProgressView("Developing Non-Destructive Source...")
                    }

                    if isRendering {
                        ProgressView()
                            .padding(10)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    VStack {
                        HStack {
                            Text(isComparingOriginal ? "ORIGINAL (UNEDITED)" : manifest.modeBadgeLabel)
                                .font(.caption2.monospaced().bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.7), in: Capsule())
                                .foregroundStyle(isComparingOriginal ? .cyan : .yellow)
                            Spacer()
                            Button {
                                isComparingOriginal.toggle()
                            } label: {
                                Text(isComparingOriginal ? "Show Edited" : "Compare Original")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                        }
                        .padding(10)
                        Spacer()
                        if let statusMessage {
                            Text(statusMessage)
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(.bottom, 8)
                        }
                    }
                }
                .frame(maxHeight: .infinity)

                Picker("Section", selection: $selectedTab) {
                    ForEach(EditorTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                ScrollView {
                    VStack(spacing: 12) {
                        switch selectedTab {
                        case .skin: skinControls
                        case .texture: textureControls
                        case .light: lightAndColorControls
                        case .portrait: portraitControls
                        case .info: telemetryInfoPanel
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
                .frame(height: 270)
                .background(Color(white: 0.08))
            }
            .navigationTitle("Non-Destructive Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button("Save Edit to Vault") { saveNonDestructiveEdit() }
                        Button("Export Rendered HEIC to Apple Photos") { exportToPhotos(originalDNG: false) }
                        if manifest.hasGenuineRAW {
                            Button("Export Untouched Original DNG to Photos") { exportToPhotos(originalDNG: true) }
                        }
                        Divider()
                        Button("Reset All Adjustments", role: .destructive) {
                            recipe.resetAll()
                            schedulePreviewRender()
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
        .onAppear {
            recipe = appState.vaultEngine.loadRecipe(for: manifest)
            loadInitialImages()
        }
    }

    private var skinControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Face Smoothing", selection: $recipe.faceSmoothingMode) {
                ForEach(AGFaceSmoothingMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: recipe.faceSmoothingMode) { _, newVal in
                if newVal == .off {
                    recipe.skinSmoothingIntensity = 0
                } else if recipe.skinSmoothingIntensity <= 0.01 {
                    recipe.skinSmoothingIntensity = newVal.defaultIntensity
                }
                schedulePreviewRender()
            }

            editorSlider("Skin Smoothing", value: $recipe.skinSmoothingIntensity, range: 0...1)
            editorSlider("Blemish Softening", value: $recipe.blemishSoftening, range: 0...1)
            editorSlider("Redness Reduction", value: $recipe.rednessReduction, range: 0...1)
            editorSlider("Skin Brightness", value: $recipe.skinBrightness, range: -0.5...0.5)
            editorSlider("Skin Tone Shift", value: $recipe.skinToneShift, range: -0.5...0.5)
            editorSlider("Natural Pore Retention", value: $recipe.porePreservation, range: 0.35...1.0)

            Button("Reset Skin & Texture") {
                recipe.resetSkinAndTexture()
                schedulePreviewRender()
            }
            .font(.caption.bold())
            .foregroundStyle(.orange)
        }
    }

    private var textureControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(AGTexturePreset.allCases) { preset in
                        Button {
                            recipe.texturePreset = preset
                            if preset == .standard {
                                recipe.textureIntensity = 0
                            } else if recipe.textureIntensity <= 0.01 {
                                recipe.textureIntensity = preset.defaultTextureIntensity
                            }
                            schedulePreviewRender()
                        } label: {
                            Text(preset.rawValue)
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(recipe.texturePreset == preset ? Color.yellow : Color.white.opacity(0.14), in: Capsule())
                                .foregroundStyle(recipe.texturePreset == preset ? .black : .white)
                        }
                    }
                }
            }

            editorSlider("Texture Intensity", value: $recipe.textureIntensity, range: 0...1)
            editorSlider("Pore / Detail Retention", value: $recipe.porePreservation, range: 0.35...1.0)
            editorSlider("Optical Glow", value: $recipe.glowAmount, range: 0...1)
            editorSlider("Film Grain", value: $recipe.filmGrainAmount, range: 0...1)
            editorSlider("Skin-Aware Sharpness", value: $recipe.sharpness, range: 0...1)
        }
    }

    private var lightAndColorControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            editorSlider("Exposure (EV)", value: $recipe.exposureEV, range: -3.0...3.0)
            editorSlider("Brightness", value: $recipe.brightness, range: -0.5...0.5)
            editorSlider("Shadows", value: $recipe.shadows, range: -1.0...1.0)
            editorSlider("Highlights", value: $recipe.highlights, range: -1.0...1.0)
            editorSlider("Contrast", value: $recipe.contrast, range: -0.5...0.5)
            editorSlider("Warmth (K)", value: $recipe.warmthKelvinOffset, range: -2500...2500)
            editorSlider("Tint", value: $recipe.tint, range: -50...50)
            editorSlider("Color Vibrance", value: $recipe.colorVibrance, range: -1.0...1.0)
            editorSlider("Luminance NR", value: $recipe.luminanceNoiseReduction, range: 0...1)
            editorSlider("Chroma NR", value: $recipe.chromaNoiseReduction, range: 0...1)

            Button("Reset Light & Color") {
                recipe.resetLightAndColor()
                schedulePreviewRender()
            }
            .font(.caption.bold())
            .foregroundStyle(.orange)
        }
    }

    private var portraitControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if manifest.hasGenuineDepth {
                Toggle("Enable Depth-Aware Bokeh", isOn: $recipe.portraitBlurEnabled)
                    .onChange(of: recipe.portraitBlurEnabled) { _, _ in schedulePreviewRender() }

                Text(AGPortraitSettings.apertureDisclaimer)
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                editorSlider(String(format: "Simulated Aperture (f/%.1f)", recipe.simulatedApertureFStop), value: $recipe.simulatedApertureFStop, range: 1.4...16.0)
                editorSlider("Blur Strength", value: $recipe.portraitBlurStrength, range: 0...1)
                editorSlider("Background Separation", value: $recipe.backgroundSeparation, range: 0...1)
                editorSlider("Edge Refinement", value: $recipe.portraitEdgeRefinement, range: 0...1)
                editorSlider("Subject / Hair Protection", value: $recipe.subjectProtection, range: 0...1)

                Text(String(format: "Tap photo to move focus plane (%.2f, %.2f)", recipe.focusPointX, recipe.focusPointY))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.yellow)

                Button("Reset Portrait Blur") {
                    recipe.resetPortrait()
                    schedulePreviewRender()
                }
                .font(.caption.bold())
                .foregroundStyle(.orange)
            } else {
                Text("No genuine Apple depth map was captured for this photograph. OPcamera never fakes a circular blur when real depth data is absent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var telemetryInfoPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            infoRow("Capture Mode", manifest.captureMode.rawValue)
            infoRow("Processing", manifest.photoProcessingMode.rawValue)
            infoRow("Night Sight", manifest.nightSightActive ? "Active" : "Off")
            infoRow("Pipeline Path", manifest.fusionPipelinePath.rawValue)
            infoRow("Frames Requested / Captured / Merged", "\(manifest.requestedFrameCount) / \(manifest.actualCapturedFrameCount) / \(manifest.actualMergedFrameCount)")
            infoRow("Original RAW DNGs Retained", "\(manifest.sourceRAWFrameFilenames.count)")
            infoRow("Linear RGBA16F Master", manifest.workingMasterLinearFilename != nil ? "Retained" : "Direct DNG")
            infoRow("Apple Depth Map", manifest.hasGenuineDepth ? "\(manifest.depthWidth ?? 0)x\(manifest.depthHeight ?? 0) (Aligned: \(manifest.depthAlignedToReference ? "Yes" : "No"))" : "None")
            infoRow("Semantic Skin Matte", manifest.semanticSkinMatteFilename != nil ? "Captured" : "Vision + Adaptive Fallback")
            infoRow("Motion Stability", manifest.motionStability.rawValue)
            infoRow("Software Version", manifest.softwareVersion)
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.caption2.monospaced()).foregroundStyle(.white)
        }
    }

    private func editorSlider(_ title: String, value: Binding<Float>, range: ClosedRange<Float>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, onEditingChanged: { editing in
                if !editing { schedulePreviewRender() }
            })
            .tint(.yellow)
        }
    }

    private func loadInitialImages() {
        let engine = appState.editorEngine
        let currentManifest = manifest
        let currentRecipe = recipe
        isRendering = true
        Task {
            let pair: (UIImage?, UIImage?) = await Task.detached(priority: .userInitiated) {
                let orig = try? engine.renderOriginalBaselinePreview(manifest: currentManifest)
                let edited = try? engine.render(manifest: currentManifest, recipe: currentRecipe, forExport: false)
                return (orig, edited?.previewUIImage)
            }.value
            self.originalImage = pair.0
            self.previewImage = pair.1 ?? pair.0
            self.isRendering = false
        }
    }

    private func schedulePreviewRender() {
        renderTask?.cancel()
        let engine = appState.editorEngine
        let currentManifest = manifest
        let currentRecipe = recipe
        isRendering = true
        renderTask = Task {
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let renderedImg: UIImage? = await Task.detached(priority: .userInitiated) {
                (try? engine.render(manifest: currentManifest, recipe: currentRecipe, forExport: false))?.previewUIImage
            }.value
            if !Task.isCancelled, let img = renderedImg {
                self.previewImage = img
            }
            self.isRendering = false
        }
    }

    private func saveNonDestructiveEdit() {
        isRendering = true
        let engine = appState.editorEngine
        let vault = appState.vaultEngine
        let currentManifest = manifest
        let currentRecipe = recipe
        Task {
            let outcome: Result<UIImage, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let out = try engine.render(manifest: currentManifest, recipe: currentRecipe, forExport: true)
                    if let heic = out.heicData {
                        try vault.saveUpdatedEdit(
                            manifest: currentManifest,
                            recipe: currentRecipe,
                            updatedHEICData: heic,
                            updatedThumbData: out.thumbnailData
                        )
                    }
                    return .success(out.previewUIImage)
                } catch {
                    return .failure(error)
                }
            }.value
            self.isRendering = false
            switch outcome {
            case .success(let img):
                self.previewImage = img
                self.appState.refreshVault()
                self.statusMessage = "Saved edit (original DNG untouched)"
            case .failure(let error):
                self.statusMessage = "Save failed: \(error.localizedDescription)"
            }
        }
    }

    private func exportToPhotos(originalDNG: Bool) {
        let vault = appState.vaultEngine
        let currentManifest = manifest
        Task {
            do {
                try await vault.exportToApplePhotos(manifest: currentManifest, exportOriginalDNG: originalDNG)
                self.statusMessage = originalDNG ? "Exported untouched DNG to Apple Photos" : "Exported HEIC to Apple Photos"
            } catch {
                self.statusMessage = error.localizedDescription
            }
        }
    }
}
