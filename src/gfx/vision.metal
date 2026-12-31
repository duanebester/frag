// Night vision and thermal sight: one triangle over the finished scene and
// under the HUD, so the score and the crosshair keep their colors.
//
// Night vision reads the scene from tile memory, sample by sample, so the
// picture never leaves the tile and edges stay smooth. The thermal sight shows
// a small picture taken a moment ago. In the scene's alpha, 1 is cold and
// less is warm. Everything that knows nothing of heat writes 1.

#include <metal_stdlib>
using namespace metal;

// Mirrors `Uniforms` in `vision.zig`.
struct VisionUniforms {
    float gain;   // how much brighter than the eye sees it
    float seed;   // moves the grain
    float aspect; // width over height
    int picture;  // the layer to show, or -1 while there is none
};

struct VisionOut {
    float4 position [[position]];
    float2 place; // y from -1 to 1, and x as far as the screen is wide
};

vertex VisionOut vision_vertex(uint id [[vertex_id]], constant VisionUniforms& U [[buffer(0)]]) {
    float2 corner = float2(id == 1 ? 3 : -1, id == 2 ? 3 : -1);
    return { float4(corner, 0, 1), corner * float2(U.aspect, 1) };
}

static float grain(float2 cell, float seed) {
    return fract(52.9829 * fract(dot(cell + seed * 61.7, float2(0.06711, 0.00584)))) - 0.5;
}

// Cold to hot.
constant float3 STOPS[6] = {
    float3(0.04, 0.03, 0.14), float3(0.20, 0.10, 0.42), float3(0.52, 0.14, 0.52),
    float3(0.95, 0.38, 0.22), float3(1.00, 0.76, 0.24), float3(1.00, 0.98, 0.86),
};

static float3 heat_color(float heat) {
    float at = saturate(heat) * 5.0;
    uint low = min(uint(at), 4u);
    return mix(STOPS[low], STOPS[low + 1], at - float(low));
}

static float brightness(float3 light) {
    // As bright as it looks, not as much light as it is.
    return dot(pow(saturate(light), 1.0 / 2.2), float3(0.30, 0.59, 0.11));
}

fragment float4 night_fragment(VisionOut in [[stage_in]], float4 scene [[color(0)]], constant VisionUniforms& U [[buffer(0)]]) {
    float bright = saturate(brightness(scene.rgb) * U.gain);
    float noise = grain(floor(in.position.xy * 0.5), U.seed);
    float level = saturate(bright + 0.09 * noise);
    float3 color = mix(float3(0.01, 0.08, 0.05), float3(0.42, 0.98, 0.50), level);
    color = mix(color, float3(0.92, 1.0, 0.88), smoothstep(0.82, 1.0, level));
    color *= 1.0 - 0.55 * smoothstep(0.75, 1.9, length(in.place));
    return float4(pow(color, 2.2), 1.0);
}

// The picture has as many rows as a sensor would, and is stretched smoothly over
// the screen. It is sharp enough to aim by. The lag is what makes that hard.
fragment float4 thermal_fragment(VisionOut in [[stage_in]], texture2d_array<float> past [[texture(0)]], constant VisionUniforms& U [[buffer(0)]]) {
    constexpr sampler smooth(filter::linear, address::clamp_to_edge);
    float2 size = float2(past.get_width(), past.get_height());
    float2 at = float2(in.place.x / U.aspect, -in.place.y) * 0.5 + 0.5;
    float warmth = 0.0;
    if (U.picture >= 0) {
        float4 seen = past.sample(smooth, at, uint(U.picture));
        float heat = saturate(1.0 - seen.a);
        // What is cold keeps to the blue end, so nothing there looks alive.
        warmth = mix(0.36 * saturate(brightness(seen.rgb) * U.gain), 0.5 + 0.5 * heat, saturate(heat * 4.0));
    }
    // As coarse as the sensor.
    warmth += 0.04 * grain(floor(at * size), U.seed);
    return float4(pow(heat_color(warmth), 2.2), 1.0);
}
