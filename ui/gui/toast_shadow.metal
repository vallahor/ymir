#include <metal_stdlib>
using namespace metal;

// The viewport is the clipped shadow bounds. A single triangle covers it.
vertex float4 toast_vertex(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
}

struct Shadow {
    float4 shape; // center.xy, half size.xy
    float4 style; // radius, sigma, unused, unused
    float4 color; // unassociated RGB and opacity in units of 1/255
};

fragment float4 toast_fragment(float4 pixel [[position]], constant Shadow &shadow [[buffer(0)]]) {
    float radius = shadow.style.x;
    float2 edge = abs(pixel.xy - shadow.shape.xy) - shadow.shape.zw + radius;
    float distance = length(max(edge, 0.0f)) + min(max(edge.x, edge.y), 0.0f) - radius;
    // Same Gaussian CDF and erfc approximation as the software path in toast_shadow.zig.
    float z = distance * (-0.7071067811865475f / shadow.style.y);
    float a = abs(z);
    float t = 1.0f / (1.0f + 0.3275911f * a);
    float polynomial = ((((1.061405429f * t - 1.453152027f) * t + 1.421413741f) * t -
        0.284496736f) * t + 0.254829592f) * t;
    float tail = 0.5f * polynomial * exp(-a * a);
    float coverage = z < 0 ? tail : 1.0f - tail;
    float alpha = floor(shadow.color.a * coverage + 0.5f) / 255.0f;
    return float4(shadow.color.rgb / 255.0f, alpha);
}
