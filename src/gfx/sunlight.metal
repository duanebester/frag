// How much sun reaches a point, from the two depth images of `sun_map.zig`.
// Shared by the outdoor level and the figures standing in it.

#include <metal_stdlib>
using namespace metal;

// Step off the surface by more than the filter's radius, or slanted walls
// shadow themselves in stripes.
constant float SUN_STEP = 0.06;

static float3 sun_place(float4x4 sun_matrix, float3 world, float3 normal) {
    float4 lit = sun_matrix * float4(world + normal * SUN_STEP, 1);
    return float3(lit.xy * float2(0.5, -0.5) + 0.5, lit.z);
}

static float sun_through(depth2d<float> map, float3 uvz) {
    constexpr sampler near(filter::linear, address::clamp_to_edge, compare_func::less_equal);
    float texel = 1.0 / float(map.get_width());
    float total = 0;
    // Each sample already blends 2x2 texels, so four of them soften an edge
    // almost as far as a 3x3 grid does, for less than half the reads.
    for (int corner = 0; corner < 4; corner++)
        total += map.sample_compare(near, uvz.xy + (float2(corner & 1, corner >> 1) - 0.5) * 1.5 * texel, uvz.z);
    return total * 0.25;
}

// The same for the figures' coarser image. A player looks at their own shadow
// from up close, where its texels show as steps, so this one fades in a
// straight line over three of them. Each sample blends 2x2 texels by where it
// lands, so four well-placed ones with the right weights are enough.
static float figure_through(depth2d<float> map, float3 uvz) {
    constexpr sampler near(filter::linear, address::clamp_to_edge, compare_func::less_equal);
    float2 place = uvz.xy * float(FIGURE_MAP_SIZE) + 0.5;
    float2 corner = floor(place) - 0.5;
    float2 part = fract(place);
    float2 weights[2] = { 3.0 - 2.0 * part, 1.0 + 2.0 * part };
    float2 offsets[2] = { (2.0 - part) / weights[0] - 1.0, part / weights[1] + 1.0 };
    float total = 0;
    for (int tap = 0; tap < 4; tap++) {
        int x = tap & 1, y = tap >> 1;
        float2 at = (corner + float2(offsets[x].x, offsets[y].y)) / float(FIGURE_MAP_SIZE);
        total += weights[x].x * weights[y].y * map.sample_compare(near, at, uvz.z);
    }
    return total / 16.0;
}

// Whether anyone is close enough to shade this place: one bit per cell. Few
// pixels are, and finding that out here costs a fraction of four samples.
static bool figure_near(constant uint* near, float2 uv) {
    uint2 cell = uint2(saturate(uv) * (float(FIGURE_CELLS) - 0.01));
    uint bit = cell.y * FIGURE_CELLS + cell.x;
    return (near[bit >> 5] >> (bit & 31) & 1) != 0;
}

static float sunlight(depth2d<float> level, depth2d<float> figures, constant uint* near, float3 uvz) {
    // Below the map, where people only fall, nothing was drawn to shade them.
    uvz.z = min(uvz.z, 1.0);
    float lit = sun_through(level, uvz);
    if (lit > 0.0 && figure_near(near, uvz.xy)) lit = min(lit, figure_through(figures, uvz));
    return lit;
}
