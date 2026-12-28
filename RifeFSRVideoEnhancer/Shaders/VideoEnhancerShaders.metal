//
//  VideoEnhancerShaders.metal
//  RifeFSRVideoEnhancer
//
//  Contains Metal Compute Shaders for:
//    1. Bilinear downsampling to 512x512 RIFE Core ML input buffers
//    2. Full-resolution RIFE optical flow backward warping & occlusion blending
//    3. Official AMD FidelityFX Super Resolution 1.0 (EASU + RCAS with denoise)
//       Ported from AMD GPUOpen FidelityFX-FSR (MIT License).
//    4. 10-bit Bi-Planar Y'CbCr (x420 / xf20) <-> FP16 Perceptual R'G'B' (BT.2020 & BT.709)
//

#include <metal_stdlib>
using namespace metal;

// MARK: - Shared Helpers

struct FsrEasuUniforms {
    float con0_x; // inputWidth / outputWidth
    float con0_y; // inputHeight / outputHeight
    float con0_z; // 0.5 * inputWidth / outputWidth - 0.5
    float con0_w; // 0.5 * inputHeight / outputHeight - 0.5
};

struct RifeFlowBufferLayout {
    uint flowWidth;
    uint flowHeight;
    uint strideC;
    uint strideY;
    uint strideX;
    uint isFloat16;
};

struct Yuv10ConvertParams {
    uint isBT2020;    // 1 = ITU-R BT.2020 NCL, 0 = ITU-R BT.709
    uint isFullRange; // 1 = full range (xf20), 0 = video range (x420)
};

inline float4 readClamped(texture2d<float, access::read> tex, int2 coord) {
    int maxW = int(tex.get_width()) - 1;
    int maxH = int(tex.get_height()) - 1;
    int2 c = clamp(coord, int2(0, 0), int2(maxW, maxH));
    return tex.read(uint2(c));
}

// Software bilinear interpolation using integer texture reads.
// Works universally on all pixel formats across all Apple GPU families.
inline float4 readBilinearClamped(texture2d<float, access::read> tex, float2 coord) {
    float maxW = float(int(tex.get_width()) - 1);
    float maxH = float(int(tex.get_height()) - 1);
    float2 clamped = clamp(coord, float2(0.0f), float2(maxW, maxH));

    float2 f = floor(clamped);
    float2 t = clamped - f;
    int2 p00 = int2(f);
    int2 p10 = p00 + int2(1, 0);
    int2 p01 = p00 + int2(0, 1);
    int2 p11 = p00 + int2(1, 1);

    float4 c00 = readClamped(tex, p00);
    float4 c10 = readClamped(tex, p10);
    float4 c01 = readClamped(tex, p01);
    float4 c11 = readClamped(tex, p11);

    float4 c0 = mix(c00, c10, t.x);
    float4 c1 = mix(c01, c11, t.x);
    return mix(c0, c1, t.y);
}

inline void readFlowMaskSample(
    device const void* rawFlowBuf,
    constant RifeFlowBufferLayout& layout,
    int2 coord,
    thread float4& outFlowUV,
    thread float& outMask
) {
    int2 maxCoord = int2(int(layout.flowWidth) - 1, int(layout.flowHeight) - 1);
    int2 c = clamp(coord, int2(0, 0), maxCoord);
    uint base = uint(c.y) * layout.strideY + uint(c.x) * layout.strideX;
    uint sc = layout.strideC;

    if (layout.isFloat16 != 0u) {
        device const half* hbuf = static_cast<device const half*>(rawFlowBuf);
        outFlowUV = float4(
            float(hbuf[base]),
            float(hbuf[base + sc]),
            float(hbuf[base + 2u * sc]),
            float(hbuf[base + 3u * sc])
        );
        outMask = float(hbuf[base + 4u * sc]);
    } else {
        device const float* fbuf = static_cast<device const float*>(rawFlowBuf);
        outFlowUV = float4(
            fbuf[base],
            fbuf[base + sc],
            fbuf[base + 2u * sc],
            fbuf[base + 3u * sc]
        );
        outMask = fbuf[base + 4u * sc];
    }
}

inline void sampleBilinearFlowMask(
    device const void* rawFlowBuf,
    constant RifeFlowBufferLayout& layout,
    float2 coord,
    thread float4& outFlowUV,
    thread float& outMask
) {
    float maxW = float(max(int(layout.flowWidth) - 1, 1));
    float maxH = float(max(int(layout.flowHeight) - 1, 1));
    float2 clamped = clamp(coord, float2(0.0f), float2(maxW, maxH));

    float2 f = floor(clamped);
    float2 t = clamped - f;
    int2 p00 = int2(f);

    float4 f00, f10, f01, f11;
    float m00, m10, m01, m11;
    readFlowMaskSample(rawFlowBuf, layout, p00, f00, m00);
    readFlowMaskSample(rawFlowBuf, layout, p00 + int2(1, 0), f10, m10);
    readFlowMaskSample(rawFlowBuf, layout, p00 + int2(0, 1), f01, m01);
    readFlowMaskSample(rawFlowBuf, layout, p00 + int2(1, 1), f11, m11);

    outFlowUV = mix(mix(f00, f10, t.x), mix(f01, f11, t.x), t.y);
    outMask = clamp(mix(mix(m00, m10, t.x), mix(m01, m11, t.x), t.y), 0.0f, 1.0f);
}

// MARK: - 1. Bilinear Resize Kernel (Native Frame -> 512x512 RIFE Input / Fast Copy)

kernel void resizeBilinearKernel(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = outTex.get_width();
    uint outH = outTex.get_height();
    if (gid.x >= outW || gid.y >= outH) {
        return;
    }

    uint inW = inTex.get_width();
    uint inH = inTex.get_height();
    if (inW == outW && inH == outH) {
        outTex.write(inTex.read(gid), gid);
        return;
    }

    // Corner-aligned mapping matching RIFE's align_corners=True warp coordinate space
    float u = (outW > 1) ? (float(gid.x) / float(outW - 1)) : 0.0f;
    float v = (outH > 1) ? (float(gid.y) / float(outH - 1)) : 0.0f;
    float2 srcCoord = float2(u * float(inW - 1), v * float(inH - 1));

    float4 color = readBilinearClamped(inTex, srcCoord);
    outTex.write(float4(clamp(color.rgb, 0.0f, 1.0f), 1.0f), gid);
}

// MARK: - 2. Full-Resolution RIFE Backward Warp & Occlusion Blend Kernel

kernel void rifeWarpBlendKernel(
    texture2d<float, access::read> frame0Tex [[texture(0)]],
    texture2d<float, access::read> frame1Tex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    device const void* rawFlowMaskBuf [[buffer(0)]],
    constant RifeFlowBufferLayout& layout [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = outTex.get_width();
    uint outH = outTex.get_height();
    if (gid.x >= outW || gid.y >= outH) {
        return;
    }

    float maxOutX = float(max(int(outW) - 1, 1));
    float maxOutY = float(max(int(outH) - 1, 1));
    float u = float(gid.x) / maxOutX;
    float v = float(gid.y) / maxOutY;

    float flowMaxX = float(max(int(layout.flowWidth) - 1, 1));
    float flowMaxY = float(max(int(layout.flowHeight) - 1, 1));
    float2 flowCoord = float2(u * flowMaxX, v * flowMaxY);

    float4 flowUV;
    float mask;
    sampleBilinearFlowMask(rawFlowMaskBuf, layout, flowCoord, flowUV, mask);

    float2 src0 = float2(
        float(gid.x) + flowUV.x * maxOutX,
        float(gid.y) + flowUV.y * maxOutY
    );
    float2 src1 = float2(
        float(gid.x) + flowUV.z * maxOutX,
        float(gid.y) + flowUV.w * maxOutY
    );

    float4 warped0 = readBilinearClamped(frame0Tex, src0);
    float4 warped1 = readBilinearClamped(frame1Tex, src1);

    float3 merged = clamp(warped0.rgb * mask + warped1.rgb * (1.0f - mask), 0.0f, 1.0f);
    outTex.write(float4(merged, 1.0f), gid);
}

// MARK: - 3. AMD FSR 1.0 Pass 1: EASU (Edge Adaptive Spatial Upsampling)

inline void fsrEasuTapF(
    thread float3& aC,
    thread float& aW,
    float2 off,
    float2 dir,
    float2 len,
    float lob,
    float clp,
    float3 c
) {
    float2 v;
    v.x = (off.x * dir.x) + (off.y * dir.y);
    v.y = (off.x * (-dir.y)) + (off.y * dir.x);
    v *= len;
    float d2 = min(v.x * v.x + v.y * v.y, clp);

    // Fast Lanczos2 polynomial approximation from AMD ffx_fsr1.h
    float wB = (2.0f / 5.0f) * d2 - 1.0f;
    float wA = lob * d2 - 1.0f;
    wB *= wB;
    wA *= wA;
    wB = (25.0f / 16.0f) * wB - (25.0f / 16.0f - 1.0f);
    float w = wB * wA;

    aC += c * w;
    aW += w;
}

inline void fsrEasuSetF(
    thread float2& dir,
    thread float& len,
    float2 pp,
    bool biS,
    bool biT,
    bool biU,
    bool biV,
    float lA,
    float lB,
    float lC,
    float lD,
    float lE
) {
    float w = 0.0f;
    if (biS) w = (1.0f - pp.x) * (1.0f - pp.y);
    if (biT) w = pp.x * (1.0f - pp.y);
    if (biU) w = (1.0f - pp.x) * pp.y;
    if (biV) w = pp.x * pp.y;

    float dc = lD - lC;
    float cb = lC - lB;
    float lenX = 1.0f / max(max(abs(dc), abs(cb)), 1e-5f);
    float dirX = lD - lB;
    dir.x += dirX * w;
    lenX = saturate(abs(dirX) * lenX);
    lenX *= lenX;
    len += lenX * w;

    float ec = lE - lC;
    float ca = lC - lA;
    float lenY = 1.0f / max(max(abs(ec), abs(ca)), 1e-5f);
    float dirY = lE - lA;
    dir.y += dirY * w;
    lenY = saturate(abs(dirY) * lenY);
    lenY *= lenY;
    len += lenY * w;
}

inline float fsrApproxLuma2(float3 rgb) {
    return rgb.b * 0.5f + (rgb.r * 0.5f + rgb.g);
}

kernel void fsr1EasuKernel(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant FsrEasuUniforms& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }

    float2 con0_xy = float2(params.con0_x, params.con0_y);
    float2 con0_zw = float2(params.con0_z, params.con0_w);
    float2 pp = float2(gid) * con0_xy + con0_zw;
    float2 fpF = floor(pp);
    pp -= fpF;
    int2 fp = int2(fpF);

    // 12-tap EASU kernel layout:
    //      b c
    //    e f g h
    //    i j k l
    //      n o
    float3 cB = readClamped(inTex, fp + int2( 0, -1)).rgb;
    float3 cC = readClamped(inTex, fp + int2( 1, -1)).rgb;
    float3 cE = readClamped(inTex, fp + int2(-1,  0)).rgb;
    float3 cF = readClamped(inTex, fp + int2( 0,  0)).rgb;
    float3 cG = readClamped(inTex, fp + int2( 1,  0)).rgb;
    float3 cH = readClamped(inTex, fp + int2( 2,  0)).rgb;
    float3 cI = readClamped(inTex, fp + int2(-1,  1)).rgb;
    float3 cJ = readClamped(inTex, fp + int2( 0,  1)).rgb;
    float3 cK = readClamped(inTex, fp + int2( 1,  1)).rgb;
    float3 cL = readClamped(inTex, fp + int2( 2,  1)).rgb;
    float3 cN = readClamped(inTex, fp + int2( 0,  2)).rgb;
    float3 cO = readClamped(inTex, fp + int2( 1,  2)).rgb;

    float lumaB = fsrApproxLuma2(cB);
    float lumaC = fsrApproxLuma2(cC);
    float lumaE = fsrApproxLuma2(cE);
    float lumaF = fsrApproxLuma2(cF);
    float lumaG = fsrApproxLuma2(cG);
    float lumaH = fsrApproxLuma2(cH);
    float lumaI = fsrApproxLuma2(cI);
    float lumaJ = fsrApproxLuma2(cJ);
    float lumaK = fsrApproxLuma2(cK);
    float lumaL = fsrApproxLuma2(cL);
    float lumaN = fsrApproxLuma2(cN);
    float lumaO = fsrApproxLuma2(cO);

    float2 dir = float2(0.0f);
    float len = 0.0f;
    fsrEasuSetF(dir, len, pp, true,  false, false, false, lumaB, lumaE, lumaF, lumaG, lumaJ);
    fsrEasuSetF(dir, len, pp, false, true,  false, false, lumaC, lumaF, lumaG, lumaH, lumaK);
    fsrEasuSetF(dir, len, pp, false, false, true,  false, lumaF, lumaI, lumaJ, lumaK, lumaN);
    fsrEasuSetF(dir, len, pp, false, false, false, true,  lumaG, lumaJ, lumaK, lumaL, lumaO);

    float2 dir2 = dir * dir;
    float dirR = dir2.x + dir2.y;
    bool zro = dirR < (1.0f / 32768.0f);
    dirR = zro ? 1.0f : rsqrt(max(dirR, 1e-8f));
    dir.x = zro ? 1.0f : dir.x;
    dir *= dirR;

    len = len * 0.5f;
    len *= len;

    float stretch = (dir.x * dir.x + dir.y * dir.y) / max(max(abs(dir.x), abs(dir.y)), 1e-5f);
    float2 len2 = float2(1.0f + (stretch - 1.0f) * len, 1.0f - 0.5f * len);
    float lob = 0.5f + ((0.25f - 0.04f) - 0.5f) * len;
    float clp = 1.0f / lob;

    float3 min4 = min(min(cF, cG), min(cJ, cK));
    float3 max4 = max(max(cF, cG), max(cJ, cK));

    float3 aC = float3(0.0f);
    float aW = 0.0f;
    fsrEasuTapF(aC, aW, float2( 0.0f, -1.0f) - pp, dir, len2, lob, clp, cB);
    fsrEasuTapF(aC, aW, float2( 1.0f, -1.0f) - pp, dir, len2, lob, clp, cC);
    fsrEasuTapF(aC, aW, float2(-1.0f,  1.0f) - pp, dir, len2, lob, clp, cI);
    fsrEasuTapF(aC, aW, float2( 0.0f,  1.0f) - pp, dir, len2, lob, clp, cJ);
    fsrEasuTapF(aC, aW, float2( 0.0f,  0.0f) - pp, dir, len2, lob, clp, cF);
    fsrEasuTapF(aC, aW, float2(-1.0f,  0.0f) - pp, dir, len2, lob, clp, cE);
    fsrEasuTapF(aC, aW, float2( 1.0f,  1.0f) - pp, dir, len2, lob, clp, cK);
    fsrEasuTapF(aC, aW, float2( 2.0f,  1.0f) - pp, dir, len2, lob, clp, cL);
    fsrEasuTapF(aC, aW, float2( 2.0f,  0.0f) - pp, dir, len2, lob, clp, cH);
    fsrEasuTapF(aC, aW, float2( 1.0f,  0.0f) - pp, dir, len2, lob, clp, cG);
    fsrEasuTapF(aC, aW, float2( 1.0f,  2.0f) - pp, dir, len2, lob, clp, cO);
    fsrEasuTapF(aC, aW, float2( 0.0f,  2.0f) - pp, dir, len2, lob, clp, cN);

    float3 pix = clamp(aC / max(aW, 1e-6f), min4, max4);
    outTex.write(float4(clamp(pix, 0.0f, 1.0f), 1.0f), gid);
}

// MARK: - 4. AMD FSR 1.0 Pass 2: RCAS (Robust Contrast Adaptive Sharpening with Denoise)

kernel void fsr1RcasKernel(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant float& sharpnessLinear [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }

    int2 sp = int2(gid);
    float3 b = readClamped(inTex, sp + int2( 0, -1)).rgb;
    float3 d = readClamped(inTex, sp + int2(-1,  0)).rgb;
    float3 e = readClamped(inTex, sp).rgb;
    float3 f = readClamped(inTex, sp + int2( 1,  0)).rgb;
    float3 h = readClamped(inTex, sp + int2( 0,  1)).rgb;

    float bL = fsrApproxLuma2(b);
    float dL = fsrApproxLuma2(d);
    float eL = fsrApproxLuma2(e);
    float fL = fsrApproxLuma2(f);
    float hL = fsrApproxLuma2(h);

    // FSR_RCAS_DENOISE prevents amplifying H.264/HEVC compression grain
    float nz = 0.25f * (bL + dL + fL + hL) - eL;
    float maxL = max(max(max(bL, dL), eL), max(fL, hL));
    float minL = min(min(min(bL, dL), eL), min(fL, hL));
    nz = saturate(abs(nz) / max(maxL - minL, 1e-5f));
    nz = -0.5f * nz + 1.0f;

    float3 mn4 = min(min(b, d), min(f, h));
    float3 mx4 = max(max(b, d), max(f, h));

    // Safe division guards against 0/0 NaN on pure-black (0,0,0) or pure-white (1,1,1) pixels
    float hitMinR = min(mn4.r, e.r) / max(4.0f * mx4.r, 1e-6f);
    float hitMinG = min(mn4.g, e.g) / max(4.0f * mx4.g, 1e-6f);
    float hitMinB = min(mn4.b, e.b) / max(4.0f * mx4.b, 1e-6f);

    float hitMaxR = (1.0f - max(mx4.r, e.r)) / min(4.0f * mn4.r - 4.0f, -1e-6f);
    float hitMaxG = (1.0f - max(mx4.g, e.g)) / min(4.0f * mn4.g - 4.0f, -1e-6f);
    float hitMaxB = (1.0f - max(mx4.b, e.b)) / min(4.0f * mn4.b - 4.0f, -1e-6f);

    float lobeR = max(-hitMinR, hitMaxR);
    float lobeG = max(-hitMinG, hitMaxG);
    float lobeB = max(-hitMinB, hitMaxB);

    constexpr float kFsrRcasLimit = 0.25f - (1.0f / 16.0f);
    float lobe = max(-kFsrRcasLimit, min(max(max(lobeR, lobeG), lobeB), 0.0f)) * sharpnessLinear;
    lobe *= nz;

    float rcpL = 1.0f / (4.0f * lobe + 1.0f);
    float3 pix = (lobe * (b + d + h + f) + e) * rcpL;
    outTex.write(float4(clamp(pix, 0.0f, 1.0f), 1.0f), gid);
}

// MARK: - 5. 10-bit Bi-Planar Y'CbCr (x420 / xf20) <-> FP16 Perceptual R'G'B' Kernels

// Apple CoreVideo x420 / xf20 stores 10-bit samples in the UPPER 10 bits of uint16 (val10 << 6).
// When bound to Metal as r16Unorm / rg16Unorm, hardware divides by 65535.0f.
constant float kY10VideoMin   = (64.0f * 64.0f) / 65535.0f;
constant float kY10VideoSpan  = (876.0f * 64.0f) / 65535.0f;
constant float kY10VideoMax   = (940.0f * 64.0f) / 65535.0f;
constant float kUV10Mid       = (512.0f * 64.0f) / 65535.0f;
constant float kUV10VideoSpan = (896.0f * 64.0f) / 65535.0f;
constant float kUV10VideoMin  = (64.0f * 64.0f) / 65535.0f;
constant float kUV10VideoMax  = (960.0f * 64.0f) / 65535.0f;
constant float kVal10FullMax  = (1023.0f * 64.0f) / 65535.0f;

inline float3 ycbcrToPerceptualRgb(float y, float cb, float cr, uint isBT2020) {
    if (isBT2020 != 0u) {
        // ITU-R BT.2020 NCL: Kr = 0.2627, Kg = 0.6780, Kb = 0.0593
        float r = y + 1.4746f * cr;
        float g = y - 0.16455313f * cb - 0.57135313f * cr;
        float b = y + 1.8814f * cb;
        return clamp(float3(r, g, b), 0.0f, 1.0f);
    } else {
        // ITU-R BT.709: Kr = 0.2126, Kg = 0.7152, Kb = 0.0722
        float r = y + 1.5748f * cr;
        float g = y - 0.18732427f * cb - 0.46812427f * cr;
        float b = y + 1.8556f * cb;
        return clamp(float3(r, g, b), 0.0f, 1.0f);
    }
}

inline float3 perceptualRgbToYcbcr(float3 rgb, uint isBT2020) {
    float3 c = clamp(rgb, 0.0f, 1.0f);
    if (isBT2020 != 0u) {
        // ITU-R BT.2020 NCL
        float y  = 0.2627f * c.r + 0.6780f * c.g + 0.0593f * c.b;
        float cb = (c.b - y) / 1.8814f;
        float cr = (c.r - y) / 1.4746f;
        return float3(y, cb, cr);
    } else {
        // ITU-R BT.709
        float y  = 0.2126f * c.r + 0.7152f * c.g + 0.0722f * c.b;
        float cb = (c.b - y) / 1.8556f;
        float cr = (c.r - y) / 1.5748f;
        return float3(y, cb, cr);
    }
}

kernel void yuv10BiPlanarToRgbKernel(
    texture2d<float, access::read> yTex [[texture(0)]],
    texture2d<float, access::read> uvTex [[texture(1)]],
    texture2d<float, access::write> outRgbTex [[texture(2)]],
    constant Yuv10ConvertParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = outRgbTex.get_width();
    uint outH = outRgbTex.get_height();
    if (gid.x >= outW || gid.y >= outH) {
        return;
    }

    float yNorm = readClamped(yTex, int2(gid)).r;
    float2 uvCoord = (float2(gid) + 0.5f) * 0.5f - 0.5f;
    float2 uvNorm = readBilinearClamped(uvTex, uvCoord).rg;

    float y;
    float cb;
    float cr;
    if (params.isFullRange != 0u) {
        y  = yNorm / kVal10FullMax;
        cb = (uvNorm.x - kUV10Mid) / kVal10FullMax;
        cr = (uvNorm.y - kUV10Mid) / kVal10FullMax;
    } else {
        y  = (yNorm - kY10VideoMin) / kY10VideoSpan;
        cb = (uvNorm.x - kUV10Mid) / kUV10VideoSpan;
        cr = (uvNorm.y - kUV10Mid) / kUV10VideoSpan;
    }

    float3 rgb = ycbcrToPerceptualRgb(y, cb, cr, params.isBT2020);
    outRgbTex.write(float4(rgb, 1.0f), gid);
}

kernel void rgbToY10PlaneKernel(
    texture2d<float, access::read> rgbTex [[texture(0)]],
    texture2d<float, access::write> yOutTex [[texture(1)]],
    constant Yuv10ConvertParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = yOutTex.get_width();
    uint outH = yOutTex.get_height();
    if (gid.x >= outW || gid.y >= outH) {
        return;
    }

    float3 rgb = readClamped(rgbTex, int2(gid)).rgb;
    float3 ycbcr = perceptualRgbToYcbcr(rgb, params.isBT2020);

    float yNorm;
    if (params.isFullRange != 0u) {
        yNorm = clamp(ycbcr.x, 0.0f, 1.0f) * kVal10FullMax;
    } else {
        yNorm = clamp(ycbcr.x * kY10VideoSpan + kY10VideoMin, kY10VideoMin, kY10VideoMax);
    }

    yOutTex.write(float4(yNorm, 0.0f, 0.0f, 1.0f), gid);
}

kernel void rgbToUv10PlaneKernel(
    texture2d<float, access::read> rgbTex [[texture(0)]],
    texture2d<float, access::write> uvOutTex [[texture(1)]],
    constant Yuv10ConvertParams& params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint uvW = uvOutTex.get_width();
    uint uvH = uvOutTex.get_height();
    if (gid.x >= uvW || gid.y >= uvH) {
        return;
    }

    // 2x2 chroma box-filter downsampling for 4:2:0 subsampling
    int2 base = int2(gid * 2u);
    float3 c00 = readClamped(rgbTex, base + int2(0, 0)).rgb;
    float3 c10 = readClamped(rgbTex, base + int2(1, 0)).rgb;
    float3 c01 = readClamped(rgbTex, base + int2(0, 1)).rgb;
    float3 c11 = readClamped(rgbTex, base + int2(1, 1)).rgb;
    float3 avgRgb = 0.25f * (c00 + c10 + c01 + c11);

    float3 ycbcr = perceptualRgbToYcbcr(avgRgb, params.isBT2020);

    float cbNorm;
    float crNorm;
    if (params.isFullRange != 0u) {
        cbNorm = clamp(ycbcr.y * kVal10FullMax + kUV10Mid, 0.0f, kVal10FullMax);
        crNorm = clamp(ycbcr.z * kVal10FullMax + kUV10Mid, 0.0f, kVal10FullMax);
    } else {
        cbNorm = clamp(ycbcr.y * kUV10VideoSpan + kUV10Mid, kUV10VideoMin, kUV10VideoMax);
        crNorm = clamp(ycbcr.z * kUV10VideoSpan + kUV10Mid, kUV10VideoMin, kUV10VideoMax);
    }

    uvOutTex.write(float4(cbNorm, crNorm, 0.0f, 1.0f), gid);
}

