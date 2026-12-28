# OPcamera V4 — Computational Still Photography Rebuild (iPhone 17 Pro Max · iOS 27.3)

OPcamera V4 is a clean-room, strictly scoped native Swift 6 / Metal / AVFoundation / Core Image / Vision / PhotoKit still-photography camera and non-destructive RAW Vault editor engineered specifically for **iPhone 17 Pro Max (A19 Pro, iOS 27.3)**.

## Strict 3-Mode Scope
Only three capture modes exist:
1. **PHOTO** (`Standard`, `Process Zero` Bayer RAW, `HDR+`, `HDR Enhanced`) with selectable frame counts (`3, 5, 7, 9, 12` clamped by hardware & thermal budget).
2. **PORTRAIT** (Genuine Apple `AVDepthData` + `AVPortraitEffectsMatte` + semantic mattes + **Computational Aperture Simulation** + optional **Portrait Night Sight** RAW stacking).
3. **NIGHT SIGHT** (Genuine still-photo multi-frame RAW stacking, auto/manual hardware-clamped shutter duration, CoreMotion tripod/handheld stability detection, chroma-first YCbCr bilateral denoising).

All video recording, ProRes, Apple Log, Panorama, Action Pan, Focus Stacking, standalone Astrophotography, and Intervalometer features have been intentionally omitted.

## Key Engineering Highlights
- **True Process Zero Bayer RAW:** Validates Bayer pixel formats via `AVCapturePhotoOutput.isBayerRAWPixelFormat`, stores untouched `.dng` bytes in the atomic Vault, develops neutrally via `CIRAWFilter`, and lets you apply non-destructive skin smoothing, texture, exposure, and color edits post-capture without ever altering the original DNG.
- **High-Precision GPU Fusion (`RGBA16Float` / `R16Float`, Zero 8-bit Fusion):** 12 pure-MSL compute kernels in `AGShaders.metal` implementing 4-plane Bayer extraction, 3-level luma pyramid, parabolic subpixel tile alignment with CoreMotion gyro priors, noise-modeled ghost-rejecting temporal accumulation, HDR Enhanced highlight/shadow radiance fusion, and AsShotNeutral DNG white balance.
- **Portrait + Night Sight Combined Pipeline:** Acquires synchronized companion Apple depth + portrait/semantic mattes alongside the Night Sight burst, aligns depth to the sharpest reference frame using CoreMotion attitude delta, and preserves depth non-destructively for post-capture refocus and aperture adjustment.
- **iPhone 18 Pro Max Styles 3 + GCam-Inspired Skin & Texture:** Dedicated `SKIN: OFF | NATURAL | SMOOTH` switch + 6 Texture presets (`Standard`, `Soft Skin`, `Natural Texture`, `Fine Detail`, `Glow`, `Film`) + pore preservation. Uses Apple's genuine `.skin`, `.hair`, `.teeth`, `.glasses` semantic mattes combined with `VNDetectFaceLandmarksRequest` + `VNGeneratePersonSegmentationRequest` to keep eyes, pupils, eyelashes, eyebrows, lips, teeth, nostrils, hair, and facial boundaries razor-sharp.

## Build & Test (macOS / Xcode 26+ / GitHub Actions)
```bash
xcodegen generate --spec project.yml
xcodebuild test -project OPcamera.xcodeproj -scheme OPcamera -destination 'platform=iOS Simulator,name=iPhone 17 Pro Max'
xcodebuild build -project OPcamera.xcodeproj -scheme OPcamera -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=''
```
Push to GitHub to run `.github/workflows/ios-build.yml` automatically on `macos-26` with dynamic simulator UDID resolution (prevents exit code 70).
