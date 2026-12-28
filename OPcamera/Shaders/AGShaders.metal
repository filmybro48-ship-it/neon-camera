#include <metal_stdlib>
using namespace metal;

// ============================================================================
// OPcamera V4 — Computational Photography Metal Shader Library (RGBA16F / R16F)
// Pure MSL-compliant (zero C++ lambdas, 16-byte aligned structs, top-left origin).
// ============================================================================

struct BayerExtractParams {
    uint width;
    uint height;
    float blackLevel;
    float whiteLevel;
    uint cfaPattern; // 0=RGGB, 1=BGGR, 2=GRBG, 3=GBRG
    uint pad0;
    uint pad1;
    uint pad2;
};

struct TileAlignParams {
    uint tileSize;
    uint searchRadius;
    float priorShiftX;
    float priorShiftY;
    uint gridWidth;
    uint gridHeight;
    float prevScaleFactor;
    uint pad0;
};

struct TemporalMergeParams {
    uint tileSize;
    uint gridWidth;
    uint gridHeight;
    float exposureScale;
    float noiseVarianceBase;
    float noiseVarianceSlope;
    float ghostSensitivity;
    float frameWeightBase;
};

struct ExposureFuseParams {
    float exposureRatio;
    float highlightThreshold;
    float shadowThreshold;
    float ghostThreshold;
};

struct ChromaDenoiseParams {
    float lumaStrength;
    float chromaStrength;
    float edgeSensitivity;
    float detailPreservation;
};

struct LocalToneMapParams {
    float exposureMultiplier;
    float shadowLift;
    float highlightCompress;
    float contrast;
    float localToneStrength;
    float warmthShift;
    float tintShift;
    float vibrance;
};

struct SkinFrequencyParams {
    float smoothingStrength;
    float blemishSoftening;
    float rednessReduction;
    float skinBrightness;
    float skinToneShift;
    float porePreservation;
    float bilateralSigmaSpace;
    float bilateralSigmaRange;
};

struct TexturePresetParams {
    int presetIndex; // 0=Std, 1=SoftSkin, 2=Natural, 3=FineDetail, 4=Glow, 5=Film
    float textureIntensity;
    float porePreservation;
    float glowAmount;
    float filmGrainAmount;
    float sharpnessAmount;
    float seed;
    float pad0;
};

struct DepthBokehParams {
    float focusDisparity;
    float maxBlurRadiusPx;
    float backgroundSeparation;
    float edgeRefinement;
    float subjectProtection;
    float hasPortraitMatte;
    float pad0;
    float pad1;
};

inline float luminanceRec709(float3 rgb) {
    return dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
}

inline float3 rgbToYCbCr(float3 rgb) {
    float y  =  0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b;
    float cb = -0.1146f * rgb.r - 0.3854f * rgb.g + 0.5000f * rgb.b;
    float cr =  0.5000f * rgb.r - 0.4542f * rgb.g - 0.0458f * rgb.b;
    return float3(y, cb, cr);
}

inline float3 yCbCrToRGB(float3 ycc) {
    float r = ycc.x + 1.5748f * ycc.z;
    float g = ycc.x - 0.1873f * ycc.y - 0.4681f * ycc.z;
    float b = ycc.x + 1.8556f * ycc.y;
    return float3(r, g, b);
}

inline float hash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return fract((p3.x + p3.y) * p3.z);
}

inline float evalTileL1Cost(
    texture2d<float, access::read> refLuma,
    texture2d<float, access::read> altLuma,
    int2 baseOrigin,
    int2 offset,
    int ts,
    int w,
    int h,
    float fallbackCost)
{
    float cost = 0.0f;
    float samples = 0.0f;
    for (int py = 0; py < ts; py += 2) {
        for (int px = 0; px < ts; px += 2) {
            int2 refP = baseOrigin + int2(px, py);
            int2 altP = refP + offset;
            if (refP.x < w && refP.y < h && altP.x >= 0 && altP.y >= 0 && altP.x < w && altP.y < h) {
                float rv = refLuma.read(uint2(refP)).r;
                float av = altLuma.read(uint2(altP)).r;
                cost += abs(rv - av);
                samples += 1.0f;
            }
        }
    }
    return samples > 4.0f ? (cost / samples) : fallbackCost;
}

kernel void bayer_extract_4plane(
    texture2d<uint, access::read> rawBayer [[texture(0)]],
    texture2d<float, access::write> out4Plane [[texture(1)]],
    constant BayerExtractParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint halfW = params.width / 2;
    uint halfH = params.height / 2;
    if (gid.x >= halfW || gid.y >= halfH) return;

    uint2 base = gid * 2;
    float invRange = 1.0f / max(1.0f, params.whiteLevel - params.blackLevel);

    float p00 = clamp((float(rawBayer.read(base + uint2(0, 0)).r) - params.blackLevel) * invRange, 0.0f, 4.0f);
    float p10 = clamp((float(rawBayer.read(base + uint2(1, 0)).r) - params.blackLevel) * invRange, 0.0f, 4.0f);
    float p01 = clamp((float(rawBayer.read(base + uint2(0, 1)).r) - params.blackLevel) * invRange, 0.0f, 4.0f);
    float p11 = clamp((float(rawBayer.read(base + uint2(1, 1)).r) - params.blackLevel) * invRange, 0.0f, 4.0f);

    float4 rgbb;
    if (params.cfaPattern == 0) {
        rgbb = float4(p00, p10, p01, p11);
    } else if (params.cfaPattern == 1) {
        rgbb = float4(p11, p01, p10, p00);
    } else if (params.cfaPattern == 2) {
        rgbb = float4(p10, p00, p11, p01);
    } else {
        rgbb = float4(p01, p11, p00, p10);
    }
    out4Plane.write(rgbb, gid);
}

kernel void bayer_4plane_to_linear_rgb(
    texture2d<float, access::read> in4Plane [[texture(0)]],
    texture2d<float, access::write> outLinearRGB [[texture(1)]],
    constant float4 &wbGains [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint outW = outLinearRGB.get_width();
    uint outH = outLinearRGB.get_height();
    if (gid.x >= outW || gid.y >= outH) return;

    uint inW = in4Plane.get_width();
    uint inH = in4Plane.get_height();

    float2 uv = (float2(gid) + 0.5f) * 0.5f - 0.5f;
    int2 c0 = clamp(int2(floor(uv)), int2(0), int2(int(inW) - 1, int(inH) - 1));
    int2 c1 = clamp(c0 + int2(1, 1), int2(0), int2(int(inW) - 1, int(inH) - 1));
    float2 f = fract(max(uv, 0.0f));

    float4 q00 = in4Plane.read(uint2(c0.x, c0.y));
    float4 q10 = in4Plane.read(uint2(c1.x, c0.y));
    float4 q01 = in4Plane.read(uint2(c0.x, c1.y));
    float4 q11 = in4Plane.read(uint2(c1.x, c1.y));

    float4 interp = mix(mix(q00, q10, f.x), mix(q01, q11, f.x), f.y);
    float r = interp.x * wbGains.x * wbGains.w;
    float g = 0.5f * (interp.y + interp.z) * wbGains.y * wbGains.w;
    float b = interp.w * wbGains.z * wbGains.w;

    outLinearRGB.write(float4(max(r, 0.0f), max(g, 0.0f), max(b, 0.0f), 1.0f), gid);
}

kernel void pyramid_luma_downsample_2x(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::write> dstLuma [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint dstW = dstLuma.get_width();
    uint dstH = dstLuma.get_height();
    if (gid.x >= dstW || gid.y >= dstH) return;

    uint srcW = srcTex.get_width();
    uint srcH = srcTex.get_height();
    uint2 base = gid * 2;

    float sum = 0.0f;
    float count = 0.0f;
    for (uint dy = 0; dy < 2; ++dy) {
        for (uint dx = 0; dx < 2; ++dx) {
            uint2 p = min(base + uint2(dx, dy), uint2(srcW - 1, srcH - 1));
            float4 c = srcTex.read(p);
            sum += luminanceRec709(c.rgb);
            count += 1.0f;
        }
    }
    dstLuma.write(float4(sum / max(count, 1.0f), 0.0f, 0.0f, 1.0f), gid);
}

kernel void tile_align_l1_subpixel(
    texture2d<float, access::read> refLuma [[texture(0)]],
    texture2d<float, access::read> altLuma [[texture(1)]],
    texture2d<float, access::read> prevAlignment [[texture(2)]],
    texture2d<float, access::write> outAlignment [[texture(3)]],
    constant TileAlignParams &params [[buffer(0)]],
    uint2 tileID [[thread_position_in_grid]])
{
    if (tileID.x >= params.gridWidth || tileID.y >= params.gridHeight) return;

    int w = int(refLuma.get_width());
    int h = int(refLuma.get_height());
    int ts = int(params.tileSize);
    int r = int(params.searchRadius);

    float2 initShift = float2(params.priorShiftX, params.priorShiftY);
    if (params.prevScaleFactor > 0.5f) {
        uint2 prevCoord = min(tileID / 2, uint2(prevAlignment.get_width() - 1, prevAlignment.get_height() - 1));
        float4 prev = prevAlignment.read(prevCoord);
        initShift = prev.xy * params.prevScaleFactor;
    }

    int2 baseOrigin = int2(tileID) * ts;
    int2 centerShift = int2(round(initShift));

    float bestCost = 1e20f;
    int2 bestOffset = centerShift;

    for (int dy = -r; dy <= r; ++dy) {
        for (int dx = -r; dx <= r; ++dx) {
            int2 cand = centerShift + int2(dx, dy);
            float normCost = evalTileL1Cost(refLuma, altLuma, baseOrigin, cand, ts, w, h, 1e10f);
            if (normCost < bestCost) {
                bestCost = normCost;
                bestOffset = cand;
            }
        }
    }

    float fallback = bestCost + 0.05f;
    float cL = evalTileL1Cost(refLuma, altLuma, baseOrigin, bestOffset + int2(-1, 0), ts, w, h, fallback);
    float cR = evalTileL1Cost(refLuma, altLuma, baseOrigin, bestOffset + int2( 1, 0), ts, w, h, fallback);
    float cU = evalTileL1Cost(refLuma, altLuma, baseOrigin, bestOffset + int2( 0,-1), ts, w, h, fallback);
    float cD = evalTileL1Cost(refLuma, altLuma, baseOrigin, bestOffset + int2( 0, 1), ts, w, h, fallback);

    float denomX = (cL - 2.0f * bestCost + cR);
    float denomY = (cU - 2.0f * bestCost + cD);
    float subX = abs(denomX) > 1e-5f ? clamp(0.5f * (cL - cR) / denomX, -0.5f, 0.5f) : 0.0f;
    float subY = abs(denomY) > 1e-5f ? clamp(0.5f * (cU - cD) / denomY, -0.5f, 0.5f) : 0.0f;

    outAlignment.write(float4(float(bestOffset.x) + subX, float(bestOffset.y) + subY, bestCost, 1.0f), tileID);
}

kernel void hdr_robust_temporal_merge(
    texture2d<float, access::read> refTex [[texture(0)]],
    texture2d<float, access::sample> altTex [[texture(1)]],
    texture2d<float, access::read> alignmentTex [[texture(2)]],
    texture2d<float, access::read> accumColorIn [[texture(3)]],
    texture2d<float, access::read> accumWeightIn [[texture(4)]],
    texture2d<float, access::write> accumColorOut [[texture(5)]],
    texture2d<float, access::write> accumWeightOut [[texture(6)]],
    constant TemporalMergeParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint w = refTex.get_width();
    uint h = refTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    constexpr sampler linSampler(coord::pixel, address::clamp_to_edge, filter::linear);

    float2 tileCoordF = (float2(gid) + 0.5f) / float(params.tileSize) - 0.5f;
    int2 maxTile = int2(int(params.gridWidth) - 1, int(params.gridHeight) - 1);
    int2 t0 = clamp(int2(floor(tileCoordF)), int2(0), maxTile);
    int2 t1 = clamp(t0 + int2(1, 1), int2(0), maxTile);
    float2 tf = clamp(tileCoordF - float2(t0), 0.0f, 1.0f);

    float4 a00 = alignmentTex.read(uint2(t0.x, t0.y));
    float4 a10 = alignmentTex.read(uint2(t1.x, t0.y));
    float4 a01 = alignmentTex.read(uint2(t0.x, t1.y));
    float4 a11 = alignmentTex.read(uint2(t1.x, t1.y));
    float4 alignInfo = mix(mix(a00, a10, tf.x), mix(a01, a11, tf.x), tf.y);

    float2 fullResShift = alignInfo.xy * 2.0f;
    float2 sampleCoord = float2(gid) + 0.5f + fullResShift;
    float4 refVal = refTex.read(gid);
    float4 altRaw = altTex.sample(linSampler, sampleCoord);
    float4 altVal = altRaw * params.exposureScale;

    float refLuma = max(0.0f, luminanceRec709(refVal.rgb));
    float sigma2 = params.noiseVarianceBase + params.noiseVarianceSlope * refLuma;

    float3 diff = altVal.rgb - refVal.rgb;
    float pixelDist2 = dot(diff, diff) / 3.0f;
    float tilePenalty = alignInfo.z * alignInfo.z * 2.5f;
    float normalizedMotion = (pixelDist2 + tilePenalty) / max(1e-6f, sigma2 * (4.0f / max(0.25f, params.ghostSensitivity)));

    float mergeWeight = params.frameWeightBase / (1.0f + normalizedMotion * normalizedMotion);
    if (normalizedMotion > 2.2f) {
        mergeWeight = 0.0f;
    }

    float altMax = max(altRaw.r, max(altRaw.g, altRaw.b));
    if (altMax > 0.985f && max(refVal.r, max(refVal.g, refVal.b)) < 0.95f) {
        mergeWeight *= 0.1f;
    }

    float4 prevSum = accumColorIn.read(gid);
    float prevW = accumWeightIn.read(gid).r;

    accumColorOut.write(prevSum + altVal * mergeWeight, gid);
    accumWeightOut.write(float4(prevW + mergeWeight, mergeWeight, 0.0f, 1.0f), gid);
}

kernel void hdr_enhanced_radiance_fuse(
    texture2d<float, access::read> refTex [[texture(0)]],
    texture2d<float, access::sample> bracketTex [[texture(1)]],
    texture2d<float, access::read> alignmentTex [[texture(2)]],
    texture2d<float, access::read> accumColorIn [[texture(3)]],
    texture2d<float, access::read> accumWeightIn [[texture(4)]],
    texture2d<float, access::write> accumColorOut [[texture(5)]],
    texture2d<float, access::write> accumWeightOut [[texture(6)]],
    constant ExposureFuseParams &params [[buffer(0)]],
    constant uint &tileSize [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint w = refTex.get_width();
    uint h = refTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    constexpr sampler linSampler(coord::pixel, address::clamp_to_edge, filter::linear);
    uint2 tCoord = min(gid / tileSize, uint2(alignmentTex.get_width() - 1, alignmentTex.get_height() - 1));
    float4 alignInfo = alignmentTex.read(tCoord);

    float4 refVal = refTex.read(gid);
    float4 brkRaw = bracketTex.sample(linSampler, float2(gid) + 0.5f + alignInfo.xy * 2.0f);
    float4 brkNormalized = brkRaw / max(1e-4f, params.exposureRatio);

    float refPeak = max(refVal.r, max(refVal.g, refVal.b));
    float brkPeak = max(brkRaw.r, max(brkRaw.g, brkRaw.b));
    float refLuma = luminanceRec709(refVal.rgb);

    float3 logDiff = abs(log2(max(refVal.rgb, 1e-4f)) - log2(max(brkNormalized.rgb, 1e-4f)));
    float motionErr = max(logDiff.r, max(logDiff.g, logDiff.b));
    float ghostGate = 1.0f - smoothstep(params.ghostThreshold * 0.6f, params.ghostThreshold * 1.6f, motionErr);

    float wContrib = 0.0f;
    if (params.exposureRatio < 0.85f) {
        float highlightNeed = smoothstep(params.highlightThreshold * 0.75f, params.highlightThreshold, refPeak);
        float brkValid = 1.0f - smoothstep(0.92f, 0.99f, brkPeak);
        float effectiveGhost = mix(ghostGate, 1.0f, highlightNeed * 0.85f);
        wContrib = (0.35f + 2.5f * highlightNeed) * brkValid * effectiveGhost;
    } else if (params.exposureRatio > 1.15f) {
        float shadowNeed = 1.0f - smoothstep(params.shadowThreshold * 0.35f, params.shadowThreshold * 2.2f, refLuma);
        float brkNotClipped = 1.0f - smoothstep(0.85f, 0.96f, brkPeak);
        wContrib = (0.25f + 2.0f * shadowNeed) * brkNotClipped * ghostGate;
    } else {
        wContrib = 0.85f * ghostGate;
    }

    float4 prevSum = accumColorIn.read(gid);
    float prevW = accumWeightIn.read(gid).r;
    accumColorOut.write(prevSum + brkNormalized * wContrib, gid);
    accumWeightOut.write(float4(prevW + wContrib, 0.0f, 0.0f, 1.0f), gid);
}

kernel void normalize_accumulator(
    texture2d<float, access::read> accumColor [[texture(0)]],
    texture2d<float, access::read> accumWeight [[texture(1)]],
    texture2d<float, access::write> outLinear [[texture(2)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint w = outLinear.get_width();
    uint h = outLinear.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 sum = accumColor.read(gid);
    float weight = max(1e-5f, accumWeight.read(gid).r);
    float3 result = max(sum.rgb / weight, 0.0f);
    outLinear.write(float4(result, 1.0f), gid);
}

kernel void night_sight_chroma_luma_denoise(
    texture2d<float, access::read> srcLinear [[texture(0)]],
    texture2d<float, access::write> dstLinear [[texture(1)]],
    constant ChromaDenoiseParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    int w = int(srcLinear.get_width());
    int h = int(srcLinear.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float3 centerRGB = srcLinear.read(gid).rgb;
    float3 centerYCC = rgbToYCbCr(centerRGB);

    float sigmaLuma = max(0.008f, (0.015f + 0.075f * params.lumaStrength) * (1.25f - 0.6f * params.detailPreservation));
    float sigmaChroma = max(0.012f, 0.035f + 0.16f * params.chromaStrength);

    float sumY = 0.0f, wY = 0.0f;
    float2 sumC = float2(0.0f);
    float wC = 0.0f;

    for (int dy = -2; dy <= 2; ++dy) {
        for (int dx = -2; dx <= 2; ++dx) {
            int2 p = clamp(int2(gid) + int2(dx, dy), int2(0), int2(w - 1, h - 1));
            float3 nYCC = rgbToYCbCr(srcLinear.read(uint2(p)).rgb);

            float spatial2 = float(dx * dx + dy * dy);
            float wSpatialL = exp(-spatial2 / 3.5f);
            float wSpatialC = exp(-spatial2 / 7.5f);

            float dY = nYCC.x - centerYCC.x;
            float2 dC = nYCC.yz - centerYCC.yz;

            float adaptEdge = max(0.01f, sigmaLuma * (0.4f + centerYCC.x * 1.4f)) / max(0.3f, params.edgeSensitivity);
            float wy = wSpatialL * exp(-(dY * dY) / (2.0f * adaptEdge * adaptEdge));

            float chromaEdgeSigma = max(0.025f, sigmaLuma * 2.5f);
            float wc = wSpatialC * exp(-(dY * dY) / (2.0f * chromaEdgeSigma * chromaEdgeSigma))
                                 * exp(-dot(dC, dC) / (2.0f * sigmaChroma * sigmaChroma));

            sumY += nYCC.x * wy;
            wY += wy;
            sumC += nYCC.yz * wc;
            wC += wc;
        }
    }

    float filteredY = mix(centerYCC.x, sumY / max(wY, 1e-5f), clamp(params.lumaStrength, 0.0f, 0.85f));
    float2 filteredC = mix(centerYCC.yz, sumC / max(wC, 1e-5f), clamp(params.chromaStrength, 0.0f, 0.95f));

    float3 outRGB = max(yCbCrToRGB(float3(filteredY, filteredC)), 0.0f);
    dstLinear.write(float4(outRGB, 1.0f), gid);
}

kernel void local_tone_map_filmic(
    texture2d<float, access::read> srcLinear [[texture(0)]],
    texture2d<float, access::write> dstLinear [[texture(1)]],
    constant LocalToneMapParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint w = srcLinear.get_width();
    uint h = srcLinear.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 rgb = srcLinear.read(gid).rgb * params.exposureMultiplier;

    float warm = params.warmthShift;
    float tint = params.tintShift;
    rgb *= float3(1.0f + warm * 0.45f + tint * 0.15f,
                  1.0f - tint * 0.25f,
                  1.0f - warm * 0.45f + tint * 0.15f);
    rgb = max(rgb, 0.0f);

    float luma = max(1e-5f, luminanceRec709(rgb));
    float3 chromaRatio = rgb / luma;

    float shadowMask = pow(1.0f - clamp(luma / 0.35f, 0.0f, 1.0f), 2.0f);
    float shadowGain = 1.0f + params.shadowLift * 1.4f * shadowMask * smoothstep(0.002f, 0.025f, luma);

    float knee = 0.68f;
    float liftedLuma = luma * shadowGain;
    float compressedLuma = liftedLuma;
    if (liftedLuma > knee && params.highlightCompress > 0.0f) {
        float excess = liftedLuma - knee;
        float rolled = knee + (excess / (1.0f + excess * (0.9f + 2.2f * params.highlightCompress)));
        compressedLuma = mix(liftedLuma, rolled, clamp(params.localToneStrength + params.highlightCompress * 0.5f, 0.0f, 1.0f));
    }

    float mappedLuma = (compressedLuma * (2.2f * compressedLuma + 0.12f)) /
                       (compressedLuma * (2.2f * compressedLuma + 1.05f) + 0.04f);
    float finalLuma = mix(compressedLuma, mappedLuma, clamp(params.localToneStrength, 0.0f, 1.0f));

    float mid = 0.18f;
    finalLuma = mid * pow(max(finalLuma / mid, 1e-5f), 1.0f + params.contrast * 0.65f);

    float3 outRGB = chromaRatio * finalLuma;

    float maxC = max(outRGB.r, max(outRGB.g, outRGB.b));
    float minC = min(outRGB.r, min(outRGB.g, outRGB.b));
    float sat = (maxC > 1e-4f) ? ((maxC - minC) / maxC) : 0.0f;
    float vibGain = 1.0f + params.vibrance * (1.0f - sat) * 0.65f;
    outRGB = mix(float3(finalLuma), outRGB, clamp(vibGain, 0.0f, 1.8f));

    dstLinear.write(float4(max(outRGB, 0.0f), 1.0f), gid);
}

kernel void skin_frequency_separation_guided(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::sample> skinMaskTex [[texture(1)]],
    texture2d<float, access::sample> protectMaskTex [[texture(2)]],
    texture2d<float, access::write> dstTex [[texture(3)]],
    constant SkinFrequencyParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    int w = int(srcTex.get_width());
    int h = int(srcTex.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float4 orig = srcTex.read(gid);
    if (params.smoothingStrength <= 0.001f &&
        params.blemishSoftening <= 0.001f &&
        params.rednessReduction <= 0.001f &&
        abs(params.skinBrightness) <= 0.001f &&
        abs(params.skinToneShift) <= 0.001f) {
        dstTex.write(orig, gid);
        return;
    }

    constexpr sampler normSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(float(w), float(h));

    float skinMask = skinMaskTex.sample(normSampler, uv).r;
    float protectMask = protectMaskTex.sample(normSampler, uv).r;
    float effectiveMask = clamp(skinMask * (1.0f - protectMask), 0.0f, 1.0f);

    if (effectiveMask <= 0.002f) {
        dstTex.write(orig, gid);
        return;
    }

    float3 centerRGB = orig.rgb;
    float centerLuma = luminanceRec709(centerRGB);

    float3 fineSum = float3(0.0f);
    float fineW = 0.0f;
    float sigmaRangeFine = max(0.015f, params.bilateralSigmaRange * 0.55f);

    for (int dy = -2; dy <= 2; ++dy) {
        for (int dx = -2; dx <= 2; ++dx) {
            int2 p = clamp(int2(gid) + int2(dx, dy), int2(0), int2(w - 1, h - 1));
            float3 n = srcTex.read(uint2(p)).rgb;
            float d2 = float(dx * dx + dy * dy);
            float dl = luminanceRec709(n) - centerLuma;
            float wgt = exp(-d2 / 4.0f) * exp(-(dl * dl) / (2.0f * sigmaRangeFine * sigmaRangeFine));
            fineSum += n * wgt;
            fineW += wgt;
        }
    }
    float3 fineBase = fineSum / max(fineW, 1e-5f);
    float3 highFreqPores = centerRGB - fineBase;

    float3 medSum = float3(0.0f);
    float medW = 0.0f;
    float sigmaSpaceMed = max(2.0f, params.bilateralSigmaSpace);
    float sigmaRangeMed = max(0.03f, params.bilateralSigmaRange);

    for (int dy = -6; dy <= 6; dy += 2) {
        for (int dx = -6; dx <= 6; dx += 2) {
            int2 p = clamp(int2(gid) + int2(dx, dy), int2(0), int2(w - 1, h - 1));
            float3 n = srcTex.read(uint2(p)).rgb;
            float d2 = float(dx * dx + dy * dy);
            float3 dc = n - centerRGB;
            float cDist2 = dot(dc, dc) / 3.0f;
            float wgt = exp(-d2 / (2.0f * sigmaSpaceMed * sigmaSpaceMed)) *
                        exp(-cDist2 / (2.0f * sigmaRangeMed * sigmaRangeMed));
            medSum += n * wgt;
            medW += wgt;
        }
    }
    float3 lowFreqBase = medSum / max(medW, 1e-5f);
    float3 midFreqBand = fineBase - lowFreqBase;

    float midAttenuation = clamp(params.smoothingStrength * 0.72f + params.blemishSoftening * 0.45f, 0.0f, 0.88f);
    float3 smoothedMid = midFreqBand * (1.0f - midAttenuation);

    float poreFactor = clamp(params.porePreservation * (1.0f - 0.35f * params.smoothingStrength), 0.35f, 1.0f);
    float3 reconstructed = lowFreqBase + smoothedMid + highFreqPores * poreFactor;

    if (params.rednessReduction > 0.001f) {
        float excessRed = max(0.0f, reconstructed.r - max(reconstructed.g, reconstructed.b) * 1.18f);
        float redAmt = excessRed * params.rednessReduction * 0.45f;
        reconstructed.r -= redAmt * 0.75f;
        reconstructed.g += redAmt * 0.25f;
    }

    if (abs(params.skinBrightness) > 0.001f) {
        reconstructed *= (1.0f + params.skinBrightness * 0.35f);
    }
    if (abs(params.skinToneShift) > 0.001f) {
        reconstructed.r *= (1.0f + params.skinToneShift * 0.08f);
        reconstructed.b *= (1.0f - params.skinToneShift * 0.08f);
    }

    float3 blended = mix(centerRGB, max(reconstructed, 0.0f), effectiveMask);
    dstTex.write(float4(blended, orig.a), gid);
}

kernel void texture_and_grain_shader(
    texture2d<float, access::read> srcTex [[texture(0)]],
    texture2d<float, access::sample> skinMaskTex [[texture(1)]],
    texture2d<float, access::sample> protectMaskTex [[texture(2)]],
    texture2d<float, access::write> dstTex [[texture(3)]],
    constant TexturePresetParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    int w = int(srcTex.get_width());
    int h = int(srcTex.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float4 orig = srcTex.read(gid);
    float3 c = orig.rgb;

    constexpr sampler normSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(float(w), float(h));
    float skinMask = skinMaskTex.sample(normSampler, uv).r;
    float protectMask = protectMaskTex.sample(normSampler, uv).r;
    float skinSafe = clamp(skinMask * (1.0f - protectMask), 0.0f, 1.0f);

    float3 blur3 = float3(0.0f);
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            int2 p = clamp(int2(gid) + int2(dx, dy), int2(0), int2(w - 1, h - 1));
            blur3 += srcTex.read(uint2(p)).rgb;
        }
    }
    blur3 /= 9.0f;
    float3 detail = c - blur3;

    float3 bloomAcc = float3(0.0f);
    if (params.presetIndex == 4 || params.glowAmount > 0.01f || params.presetIndex == 5) {
        const int2 offsets[8] = {
            int2(-4, 0), int2(4, 0), int2(0, -4), int2(0, 4),
            int2(-3, -3), int2(3, -3), int2(-3, 3), int2(3, 3)
        };
        for (int i = 0; i < 8; ++i) {
            int2 p = clamp(int2(gid) + offsets[i], int2(0), int2(w - 1, h - 1));
            float3 s = srcTex.read(uint2(p)).rgb;
            float l = luminanceRec709(s);
            float hi = smoothstep(0.55f, 1.1f, l);
            bloomAcc += s * hi;
        }
        bloomAcc /= 8.0f;
    }

    float intensity = clamp(params.textureIntensity, 0.0f, 1.0f);
    float3 outRGB = c;

    if (params.presetIndex == 1) {
        float softFactor = intensity * (0.12f + 0.55f * skinSafe) * (1.15f - 0.65f * params.porePreservation);
        outRGB = c - detail * clamp(softFactor, 0.0f, 0.65f);
    } else if (params.presetIndex == 2) {
        float micro = intensity * 0.28f * (1.0f - 0.55f * skinSafe);
        outRGB = c + detail * micro;
    } else if (params.presetIndex == 3) {
        float boost = intensity * (0.55f * (1.0f - 0.65f * skinSafe) + 0.25f * protectMask);
        outRGB = c + detail * boost;
    } else if (params.presetIndex == 4) {
        float glowStr = max(intensity * 0.45f, params.glowAmount * 0.55f);
        outRGB = c + bloomAcc * glowStr - detail * (intensity * 0.12f * skinSafe);
    } else if (params.presetIndex == 5) {
        outRGB = c + bloomAcc * (intensity * 0.16f);
        outRGB = outRGB / (1.0f + 0.08f * intensity * max(outRGB - 0.7f, 0.0f));
    }

    if (params.glowAmount > 0.01f && params.presetIndex != 4) {
        outRGB += bloomAcc * (params.glowAmount * 0.42f);
    }

    if (params.sharpnessAmount > 0.005f) {
        float3 clampedDetail = clamp(detail, float3(-0.08f), float3(0.08f));
        float skinDamp = 1.0f - 0.55f * skinSafe;
        outRGB += clampedDetail * (params.sharpnessAmount * 1.15f * skinDamp);
    }

    float grainAmt = params.filmGrainAmount + (params.presetIndex == 5 ? intensity * 0.35f : 0.0f);
    if (grainAmt > 0.005f) {
        float n1 = hash12(float2(gid) + float2(params.seed * 17.3f, params.seed * 31.7f));
        float n2 = hash12(float2(gid) * 0.5f + float2(params.seed * 7.1f, 13.7f));
        float gaussianApprox = (n1 + n2 - 1.0f);
        float luma = luminanceRec709(outRGB);
        float midtoneEnv = smoothstep(0.02f, 0.22f, luma) * (1.0f - smoothstep(0.75f, 1.05f, luma));
        outRGB += float3(gaussianApprox * grainAmt * 0.045f * (0.35f + 0.65f * midtoneEnv));
    }

    dstTex.write(float4(max(outRGB, 0.0f), orig.a), gid);
}

kernel void depth_aware_bokeh_shader(
    texture2d<float, access::sample> srcTex [[texture(0)]],
    texture2d<float, access::sample> depthTex [[texture(1)]],
    texture2d<float, access::sample> portraitMatteTex [[texture(2)]],
    texture2d<float, access::write> dstTex [[texture(3)]],
    constant DepthBokehParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint w = dstTex.get_width();
    uint h = dstTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    constexpr sampler normSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(float(w), float(h));
    float2 texel = 1.0f / float2(float(w), float(h));

    float4 centerColor = srcTex.sample(normSampler, uv);
    if (params.maxBlurRadiusPx <= 0.5f) {
        dstTex.write(centerColor, gid);
        return;
    }

    float centerDisparity = depthTex.sample(normSampler, uv).r;
    float centerMatte = params.hasPortraitMatte > 0.5f ? portraitMatteTex.sample(normSampler, uv).r : 0.0f;

    float disparityDelta = abs(centerDisparity - params.focusDisparity);
    float deadZone = mix(0.08f, 0.025f, params.backgroundSeparation);
    float coc = smoothstep(deadZone, deadZone + mix(0.45f, 0.18f, params.backgroundSeparation), disparityDelta);

    if (params.hasPortraitMatte > 0.5f) {
        float subjectKeep = smoothstep(0.15f, 0.85f, centerMatte) * params.subjectProtection;
        coc *= (1.0f - subjectKeep);
    }

    float radiusPx = coc * params.maxBlurRadiusPx;
    if (radiusPx < 0.75f) {
        dstTex.write(centerColor, gid);
        return;
    }

    const int kSamples = 32;
    const float kGoldenAngle = 2.39996323f;

    float3 accumRGB = centerColor.rgb;
    float accumW = 1.0f;

    for (int i = 1; i <= kSamples; ++i) {
        float fi = float(i) / float(kSamples);
        float r = sqrt(fi) * radiusPx;
        float theta = float(i) * kGoldenAngle;
        float2 offsetUV = float2(cos(theta), sin(theta)) * r * texel;
        float2 sampleUV = clamp(uv + offsetUV, float2(0.0f), float2(1.0f));

        float sampleDisp = depthTex.sample(normSampler, sampleUV).r;
        float sampleMatte = params.hasPortraitMatte > 0.5f ? portraitMatteTex.sample(normSampler, sampleUV).r : 0.0f;

        float fgBlock = 1.0f;
        if (params.hasPortraitMatte > 0.5f) {
            fgBlock = 1.0f - smoothstep(0.25f, 0.85f, sampleMatte) * params.edgeRefinement;
        }
        float depthWeight = 1.0f - smoothstep(0.05f, 0.22f, (sampleDisp - centerDisparity) * (1.0f + params.edgeRefinement));
        float wgt = clamp(fgBlock * depthWeight, 0.02f, 1.0f);

        float3 sRGB = srcTex.sample(normSampler, sampleUV).rgb;
        float specBoost = 1.0f + 0.35f * smoothstep(0.85f, 1.5f, luminanceRec709(sRGB));
        accumRGB += sRGB * (wgt * specBoost);
        accumW += (wgt * specBoost);
    }

    dstTex.write(float4(accumRGB / max(accumW, 1e-5f), centerColor.a), gid);
}
