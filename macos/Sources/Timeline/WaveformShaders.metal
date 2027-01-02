#include <metal_stdlib>
using namespace metal;

struct ViewportUniforms {
    float2 viewportSize; // width, height in points
};

// Explicit 48-byte layout matching `MetalWaveformBarInstance` in Swift.
struct WaveformBarInstance {
    float x;          // center X in points
    float width;      // bar width in points (typically 1.0 - 1.5)
    float midY;       // waveform lane vertical center in points
    float halfHeight; // half lane height in points
    float minVal;     // peak min in [-1, 1]
    float maxVal;     // peak max in [-1, 1]
    float _pad0;      // explicit alignment padding before float4 (offset 24)
    float _pad1;      // explicit alignment padding before float4 (offset 28)
    float4 color;     // RGBA (16-byte aligned at offset 32)
};

struct VertexOut {
    float4 position [[position]];
    float4 color;
};

// 6-vertex unit quad covering [-0.5..0.5] x [0..1]
constant float2 kUnitQuad[6] = {
    float2(-0.5, 0.0),
    float2( 0.5, 0.0),
    float2(-0.5, 1.0),
    float2( 0.5, 0.0),
    float2( 0.5, 1.0),
    float2(-0.5, 1.0),
};

vertex VertexOut waveform_bar_vertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    constant ViewportUniforms& uniforms [[buffer(0)]],
    constant WaveformBarInstance* bars [[buffer(1)]]
) {
    WaveformBarInstance bar = bars[instanceID];
    float2 q = kUnitQuad[vertexID];

    float clampedMax = clamp(bar.maxVal, -1.0f, 1.0f);
    float clampedMin = clamp(bar.minVal, -1.0f, 1.0f);
    float laneMinY = bar.midY - bar.halfHeight;
    float laneMaxY = bar.midY + bar.halfHeight;
    float yTop = clamp(bar.midY - clampedMax * bar.halfHeight, laneMinY, laneMaxY);
    float yBot = clamp(bar.midY - clampedMin * bar.halfHeight, laneMinY, laneMaxY);
    // Guarantee at least 1pt visibility on quiet sections
    if (abs(yBot - yTop) < 1.0) {
        yTop = bar.midY - 0.5;
        yBot = bar.midY + 0.5;
    }

    float px = bar.x + q.x * bar.width;
    float py = mix(yTop, yBot, q.y);

    // Convert flipped top-left point coordinates to Metal NDC [-1, 1]
    float ndcX = (px / uniforms.viewportSize.x) * 2.0 - 1.0;
    float ndcY = 1.0 - (py / uniforms.viewportSize.y) * 2.0;

    VertexOut out;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.color = bar.color;
    return out;
}

fragment float4 waveform_bar_fragment(VertexOut in [[stage_in]]) {
    return in.color;
}
