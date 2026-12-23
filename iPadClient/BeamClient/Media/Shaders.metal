#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct ViewportUniforms {
    // scaleXY fits video aspect ratio into MTKView and applies pinch zoom; offsetXY applies pan
    float2 scale;
    float2 offset;
};

vertex VertexOut beamVideoVertex(
    uint vertexID [[vertex_id]],
    constant ViewportUniforms &uniforms [[buffer(0)]]
) {
    const float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    const float2 texCoords[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    VertexOut out;
    float2 pos = positions[vertexID] * uniforms.scale + uniforms.offset;
    out.position = float4(pos, 0.0, 1.0);
    out.texCoord = texCoords[vertexID];
    return out;
}

/// Zero-copy BT.709 Video-Range NV12 (Y + CbCr) -> RGB conversion directly on iPad GPU.
fragment float4 beamVideoFragment(
    VertexOut in [[stage_in]],
    texture2d<float, access::sample> lumaTexture [[texture(0)]],
    texture2d<float, access::sample> chromaTexture [[texture(1)]]
) {
    constexpr sampler linearSampler(
        coord::normalized,
        address::clamp_to_edge,
        filter::linear
    );

    // BT.709 video-range matrix (matches macOS ScreenCaptureKit + VideoToolbox kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    float y = lumaTexture.sample(linearSampler, in.texCoord).r;
    float2 cbcr = chromaTexture.sample(linearSampler, in.texCoord).rg;

    float yScaled = (y - (16.0 / 255.0)) * (255.0 / 219.0);
    float cb = (cbcr.x - 0.5) * (255.0 / 224.0);
    float cr = (cbcr.y - 0.5) * (255.0 / 224.0);

    float r = yScaled + 1.5748 * cr;
    float g = yScaled - 0.187324 * cb - 0.468124 * cr;
    float b = yScaled + 1.8556 * cb;

    return float4(saturate(float3(r, g, b)), 1.0);
}
