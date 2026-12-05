enum ShaderSource {
    /// Compiled at runtime with `MTLDevice.makeLibrary(source:)` so the build
    /// does not need the separately-downloaded Metal Toolchain.
    static let video = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

/// Draws a quad covering `rect` (x0, y0, x1, y1 in NDC). The quad is the
/// aspect-fit area; the rest of the drawable stays cleared to black.
vertex VertexOut videoVertex(uint vid [[vertex_id]],
                             constant float4 &rect [[buffer(0)]]) {
    const float2 positions[4] = {
        float2(rect.x, rect.y), float2(rect.z, rect.y),
        float2(rect.x, rect.w), float2(rect.z, rect.w)
    };
    // Texture origin is top-left, NDC origin is bottom-left.
    const float2 uvs[4] = { float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0) };
    VertexOut out;
    out.position = float4(positions[vid], 0, 1);
    out.uv = uvs[vid];
    return out;
}

struct ColorParams {
    float3x3 matrix;   // Y'CbCr -> R'G'B'
    float3 offset;     // subtracted before scaling
    float3 scale;      // range expansion (video -> full)
};

fragment float4 videoFragmentYUV(VertexOut in [[stage_in]],
                                 texture2d<float> lumaTex [[texture(0)]],
                                 texture2d<float> chromaTex [[texture(1)]],
                                 constant ColorParams &params [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 ycc = float3(lumaTex.sample(s, in.uv).r, chromaTex.sample(s, in.uv).rg);
    float3 rgb = params.matrix * ((ycc - params.offset) * params.scale);
    return float4(saturate(rgb), 1.0);
}

fragment float4 videoFragmentRGB(VertexOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return float4(tex.sample(s, in.uv).rgb, 1.0);
}
"""
}
