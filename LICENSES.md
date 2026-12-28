# OPcamera V4 Licensing & Research Attribution

All source code in this repository (`OPcamera/` and `OPcameraTests/`) is original Swift 6 and Metal Shading Language (MSL) code authored cleanly from scratch.

## Third-Party Research References & License Compliance
1. **Google HDR+ Paper (Hasinoff et al., SIGGRAPH Asia 2016)** & **`timothybrooks/hdr-plus` (MIT License):** Referenced purely for mathematical concepts (coarse-to-fine tile alignment, subpixel parabolic fitting, robust temporal merging). Zero source files copied.
2. **`YuAo/YUCIHighPassSkinSmoothing` (MIT License):** Referenced conceptually for frequency-separated skin smoothing. Original 3-band edge-aware bilateral MSL implementation written in `AGShaders.metal`.
3. **`eszdman/PhotonCamera` (GPL-3.0) & `martin-marek/hdr-plus-swift` (GPL-3.0):** Strictly excluded. Zero source code or shaders copied.
4. **`nathanatgit/Shalielie` (`MITNC-1.0` — MIT + NO CLAUDE):** Strictly excluded from source copying. Referenced only as public factual research confirming that iPhone 17 Pro cameras capture authentic semantic skin/hair/teeth/glasses mattes and depth maps. `AGStyles3HEICBridge.swift` is an original public-ImageIO auxiliary-matte exporter containing zero `Shalielie` code and zero fabricated private Apple MakerNote tags.
5. **Apple Proprietary Code & Private APIs:** Strictly zero private frameworks, private entitlements, or proprietary Apple camera code are used.
