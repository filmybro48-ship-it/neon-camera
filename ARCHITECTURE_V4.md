# OPcamera V4 Architecture

## End-to-End Still Photography Pipeline
```
Camera Hardware (AVCaptureSession serialized on com.opcamera.session)
  -> CoreMotion 100Hz Attitude & Stability Stamps (AGMotionAnalyzer)
  -> Bayer RAW Capture / Bracket / Sequential Still Burst (AGCaptureEngine)
     + Synchronized Companion Depth & Semantic Mattes (AGCameraEngine)
  -> Top-Left Origin Linear RGBA16Float GPU Space (AGMetalRenderer)
  -> Bayer 4-Plane Extraction & AsShotNeutral WB (AGRAWEngine)
  -> 3-Level Luma Pyramid -> Subpixel Parabolic Tile Alignment -> Ghost-Rejecting Merge (AGHDRFusionEngine)
  -> Chroma-First YCbCr Bilateral Denoise & Filmic Local Tone Map (AGNightSightEngine)
  -> Depth-Aware 32-Tap Golden-Angle Computational Bokeh (AGPortraitEngine)
  -> Hybrid Apple Semantic Matte + Vision Landmark Protection Masks (AGSkinSegmentationEngine)
  -> 3-Band Edge-Aware Frequency-Separation Skin Smoothing (AGBeautyEngine)
  -> Styles 3-Inspired Texture, Glow, Sharpness & Midtone Film Grain (AGTextureEngine)
  -> Public ImageIO HEIC with Authentic Auxiliary Mattes (AGStyles3HEICBridge)
  -> Atomic Crash-Safe Vault Storage (AGPhotoLibraryEngine: raw/*.dng, master_linear.rgba16f, aux/*, recipe.v4.json, manifest.v4.json)
  -> Non-Destructive Vault Gallery & Editor (AGPhotoEditorEngine, GalleryView, PhotoEditorView)
```

## Coordinate System Invariant (Zero Upside-Down Masks)
Every `MTLTexture` inside OPcamera uses **top-left origin** (`row 0 = top of photograph`):
- `AGMetalRenderer.renderCIImageToTexture` flips CoreImage's bottom-left origin to top-left Metal rows.
- `AGMetalRenderer.makeCIImage` applies the exact inverse Y-flip back to CoreImage upright coordinates.
- `AGSkinSegmentationEngine` draws Vision bottom-left landmarks directly into `CGBitmapContext` bottom-left draw space (whose raw memory row 0 is top-left) and rasterizes Apple semantic mattes via `renderCIImageToTopLeftL8Bytes`.
- `AGPortraitEngine` rotates landscape sensor `AVDepthData` buffers to upright top-left orientation matching the photo.

## Hardware Honesty & Safety Boundaries
- Software does **not** unlock physical variable aperture, a newer sensor, or Apple's proprietary Neural ISP.
- Aperture controls are explicitly labeled **Computational Aperture Simulation**.
- Process Zero RAW is minimally processed sensor readout (hardware calibration remains silicon-level).
- Native Apple Photos Styles 3 UI recognition on iOS 27.3 is never falsely claimed; OPcamera's own Vault editor guarantees full non-destructive Texture, Soft Skin, and Depth editing.
