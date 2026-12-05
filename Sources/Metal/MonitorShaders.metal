#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

/// Estructura alineada a 16 bytes (8 x float4 = 128 bytes) idéntica a Swift.
struct MonitorUniforms {
    /// x = scaleX, y = scaleY, z = zoom, w = mirrorBits (bit0 = H, bit1 = V)
    float4 geometry;
    /// x = lutEnabled (0/1), y = lutIntensity (0..1), z = lutSize, w = splitScreen (0/1)
    float4 lutParams;
    /// x = peakingEnabled (0/1), y = peakingThreshold, z = texelW, w = texelH
    float4 peakingParams;
    /// r, g, b, a del Focus Peaking
    float4 peakingColor;
    /// x = falseColorEnabled, y = zebrasEnabled, z = zebraThreshold, w = monochromeEnabled
    float4 exposureParams;
    /// x = timeSeconds
    float4 miscParams;
    /// Ajuste de LUT en vivo A: x = exposure, y = contrast, z = highlights, w = shadows
    float4 colorGradeA;
    /// Ajuste de LUT en vivo B: x = whites, y = blacks, z = saturation, w = temperature
    float4 colorGradeB;
};

vertex VertexOut monitorVertexShader(uint vertexID [[vertex_id]]) {
    constexpr float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    constexpr float2 uvs[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    VertexOut out;
    out.position = float4(positions[vertexID], 0.0, 1.0);
    out.texCoord = uvs[vertexID];
    return out;
}

inline float rec709Luma(float3 c) {
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

inline float3 falseColorMap(float luma) {
    if (luma < 0.05) {
        return float3(0.45, 0.00, 0.78);
    } else if (luma < 0.15) {
        return float3(0.05, 0.30, 0.95);
    } else if (luma < 0.38) {
        return float3(luma * 0.85);
    } else if (luma < 0.48) {
        return float3(0.12, 0.82, 0.25);
    } else if (luma < 0.58) {
        return float3(luma * 0.90);
    } else if (luma < 0.70) {
        return float3(1.00, 0.48, 0.68);
    } else if (luma < 0.85) {
        return float3(luma);
    } else if (luma < 0.94) {
        return float3(1.00, 0.88, 0.10);
    } else {
        return float3(0.98, 0.08, 0.08);
    }
}

inline float3 apply3DLUT(float3 color, texture3d<float> lutTex, sampler lutSampler, float lutSize) {
    float3 clamped = clamp(color, 0.0, 1.0);
    float3 coord = (clamped * (lutSize - 1.0) + 0.5) / lutSize;
    return lutTex.sample(lutSampler, coord).rgb;
}

/// Etalonaje en vivo en GPU: Iluminación/Exposición, Contraste, Altas luces, Sombras, Blancos, Negros, Saturación y Temperatura.
inline float3 applyLiveColorGrade(float3 rgb, float4 gradeA, float4 gradeB) {
    float exposure    = gradeA.x;
    float contrast    = gradeA.y;
    float highlights  = gradeA.z;
    float shadows     = gradeA.w;
    float whites      = gradeB.x;
    float blacks      = gradeB.y;
    float saturation  = gradeB.z;
    float temperature = gradeB.w;

    float3 c = rgb * exp2(exposure);

    // Temperatura (frío ↔ cálido)
    float tempShift = temperature * 0.14;
    c += float3(tempShift, tempShift * 0.15, -tempShift);

    // Sombras y Altas Luces ponderadas por luminancia
    float luma = rec709Luma(clamp(c, 0.0, 1.0));
    float shadowMask = (1.0 - luma) * (1.0 - luma);
    float highlightMask = luma * luma;
    c += float3(shadows * 0.25 * shadowMask);
    c += float3(highlights * 0.25 * highlightMask);

    // Blancos y Negros
    float blackPt = -blacks * 0.15;
    float whitePt = 1.0 - whites * 0.15;
    c = (c - float3(blackPt)) / max(whitePt - blackPt, 0.1);

    // Contraste sobre gris medio 0.5
    c = (c - 0.5) * contrast + 0.5;
    c = clamp(c, 0.0, 1.0);

    // Saturación
    float g = rec709Luma(c);
    c = mix(float3(g), c, saturation);
    return clamp(c, 0.0, 1.0);
}

fragment float4 monitorFragmentShader(
    VertexOut in [[stage_in]],
    texture2d<float> videoTex [[texture(0)]],
    texture3d<float> lutTex [[texture(1)]],
    constant MonitorUniforms& u [[buffer(0)]]
) {
    constexpr sampler linearSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    // 1. Transformación geométrica (Fit/Fill + Anamorphic + Zoom + Mirror)
    float2 centered = in.texCoord - 0.5;
    int mirrorBits = int(u.geometry.w + 0.5);
    if ((mirrorBits & 1) != 0) centered.x = -centered.x;
    if ((mirrorBits & 2) != 0) centered.y = -centered.y;

    float zoom = max(u.geometry.z, 1.0);
    float2 uv = (centered / (u.geometry.xy * zoom)) + 0.5;

    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }

    float3 rgb = videoTex.sample(linearSampler, uv).rgb;
    float rawLuma = rec709Luma(rgb);

    // 2. 3D LUT + Ajuste de color en vivo (con Split-Screen Antes / Después)
    bool splitActive = u.lutParams.w > 0.5;
    bool onGradedSide = !splitActive || in.texCoord.x >= 0.5;

    if (onGradedSide) {
        if (u.lutParams.x > 0.5 && u.lutParams.z >= 2.0) {
            float3 graded = apply3DLUT(rgb, lutTex, linearSampler, u.lutParams.z);
            rgb = mix(rgb, graded, clamp(u.lutParams.y, 0.0, 1.0));
        }
        rgb = applyLiveColorGrade(rgb, u.colorGradeA, u.colorGradeB);
    }

    if (splitActive && abs(in.texCoord.x - 0.5) < 0.0018) {
        return float4(1.0, 0.85, 0.1, 1.0);
    }

    float displayLuma = rec709Luma(rgb);

    // 3. Monocromo
    if (u.exposureParams.w > 0.5) {
        rgb = float3(displayLuma);
    }

    // 4. False Color (IRE)
    if (u.exposureParams.x > 0.5) {
        rgb = falseColorMap(rawLuma);
    }

    // 5. Zebras
    if (u.exposureParams.y > 0.5 && rawLuma >= u.exposureParams.z) {
        float stripePos = (in.position.x + in.position.y) * 0.25 + u.miscParams.x * 12.0;
        float stripe = fract(stripePos);
        rgb = (stripe < 0.45) ? mix(rgb, float3(0.05), 0.78) : mix(rgb, float3(1.0), 0.72);
    }

    // 6. Focus Peaking (Sobel 3x3 en GPU)
    if (u.peakingParams.x > 0.5) {
        float2 dx = float2(u.peakingParams.z, 0.0);
        float2 dy = float2(0.0, u.peakingParams.w);

        float tl = rec709Luma(videoTex.sample(linearSampler, uv - dx - dy).rgb);
        float tc = rec709Luma(videoTex.sample(linearSampler, uv - dy).rgb);
        float tr = rec709Luma(videoTex.sample(linearSampler, uv + dx - dy).rgb);
        float ml = rec709Luma(videoTex.sample(linearSampler, uv - dx).rgb);
        float mr = rec709Luma(videoTex.sample(linearSampler, uv + dx).rgb);
        float bl = rec709Luma(videoTex.sample(linearSampler, uv - dx + dy).rgb);
        float bc = rec709Luma(videoTex.sample(linearSampler, uv + dy).rgb);
        float br = rec709Luma(videoTex.sample(linearSampler, uv + dx + dy).rgb);

        float gx = -tl - 2.0 * ml - bl + tr + 2.0 * mr + br;
        float gy = -tl - 2.0 * tc - tr + bl + 2.0 * bc + br;
        float edge = length(float2(gx, gy));

        if (edge > u.peakingParams.y) {
            float strength = clamp((edge - u.peakingParams.y) * 2.5, 0.55, 1.0);
            rgb = mix(rgb, u.peakingColor.rgb, strength);
        }
    }

    return float4(rgb, 1.0);
}
