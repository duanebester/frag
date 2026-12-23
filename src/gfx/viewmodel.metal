// The local player's rifle. The CPU sends one matrix that already holds the
// recoil and sway, plus the lights turned into the rifle's own space.
// Constants above this file's text come from `geom/rifle.zig`.

#include <metal_stdlib>
using namespace metal;

struct Vertex {
    float4 position; // w = joint: 1 bolt, 2 flash, 3 magazine
    float4 normal;   // w = material
};

struct ViewmodelUniforms {
    float4x4 clip;
    float4 sun;   // xyz = unit direction from the sun, w = ambient floor
    float4 up;    // xyz = world up, w = magazine travel in metres
    float4 eye;   // xyz = camera position
    float4 state; // flash size, flash roll, bolt travel in metres, rounds
};

struct Surface {
    float4 color [[color(0)]];
    float depth [[color(1)]];
};

struct VsRifleOut {
    float4 position [[position]];
    float3 local;
    float3 normal;
    float3 tint [[flat]];
    float glow [[flat]]; // 1 flash, 2 ammo display
};

constant float3 TINT[7] = {
    float3(0.050, 0.056, 0.070), // metal
    float3(0.78, 0.80, 0.83),    // shell
    float3(0.04, 0.24, 0.80),    // accent, the blue team's
    float3(0.010, 0.014, 0.020), // display, behind the digits
    float3(1.00, 0.62, 0.18),    // flash
    float3(0.19, 0.235, 0.29),   // steel
    float3(0.020, 0.070, 0.130), // glass
};

// Which bars of a seven-segment digit are lit. Bit 0 is the top bar, then
// clockwise, and bit 6 is the middle one.
constant uint SEGMENTS[10] = { 0x3F, 0x06, 0x5B, 0x4F, 0x66, 0x6D, 0x7D, 0x07, 0x7F, 0x6F };
// Both ends of each bar, in a digit one unit wide and two tall.
constant float4 BARS[7] = {
    float4(-0.5, 1, 0.5, 1),  float4(0.5, 1, 0.5, 0),   float4(0.5, 0, 0.5, -1), float4(-0.5, -1, 0.5, -1),
    float4(-0.5, 0, -0.5, -1), float4(-0.5, 1, -0.5, 0), float4(-0.5, 0, 0.5, 0),
};

// 1 on a lit bar, a trace on a dark one so the digit's shape stays visible.
static float digit_light(uint digit, float2 p, float soft) {
    float light = 0.0;
    for (uint i = 0; i < 7; i++) {
        // Bars stop short of the corners, which leaves the gaps between them.
        float2 middle = (BARS[i].xy + BARS[i].zw) * 0.5;
        float2 reach = abs(BARS[i].zw - BARS[i].xy) * 0.5;
        float2 off = max(abs(p - middle) - max(reach - 0.13, 0.0), 0.0);
        float lit = 1.0 - smoothstep(-soft, soft, off.x + off.y - 0.12);
        light = max(light, lit * ((SEGMENTS[digit] >> i & 1) != 0 ? 1.0 : 0.05));
    }
    return light;
}

static float3 display_color(float3 local, float rounds, float3 dark) {
    // The shooter looks along +X, so the display's right is -Y.
    float2 at = float2(-local.y, local.z - DISPLAY_Z) / DISPLAY_HALF.y;
    float2 p = at / 0.62;
    // Leaning digits read faster than upright ones.
    p.x -= 0.10 * p.y;
    float soft = max(fwidth(p.y), 0.001);
    uint count = min(uint(rounds + 0.5), 99u);
    float light = p.x < 0.0 ? digit_light(count / 10, p + float2(0.86, 0.0), soft) : digit_light(count % 10, p - float2(0.86, 0.0), soft);
    // Red for the last two bursts.
    float3 glow = count > 6 ? float3(0.80, 0.95, 1.00) : float3(1.00, 0.10, 0.06);
    return mix(dark, glow, light);
}

vertex VsRifleOut viewmodel_vertex(
    uint vid [[vertex_id]],
    device const Vertex* vertices [[buffer(0)]],
    constant ViewmodelUniforms& U [[buffer(2)]])
{
    Vertex v = vertices[vid];
    float3 p = v.position.xyz;
    if (v.position.w == 1.0) p.x -= U.state.z;
    if (v.position.w == 2.0) {
        // At size 0 the whole star is one point, which draws nothing.
        float c = cos(U.state.y), s = sin(U.state.y);
        p.yz = float2(c * p.y - s * p.z, s * p.y + c * p.z);
        p.yz *= U.state.x;
        p.x = MUZZLE_X + (p.x - MUZZLE_X) * U.state.x;
    }
    if (v.position.w == 3.0) p.z -= U.up.w;
    uint material = uint(v.normal.w);
    VsRifleOut out;
    out.position = U.clip * float4(p, 1.0);
    out.local = p;
    out.normal = v.normal.xyz;
    out.tint = TINT[material];
    out.glow = material == 3 ? 2.0 : material == 4 ? 1.0 : 0.0;
    return out;
}

fragment Surface viewmodel_fragment(VsRifleOut in [[stage_in]], constant ViewmodelUniforms& U [[buffer(2)]]) {
    float3 to_muzzle = float3(MUZZLE_X, 0, 0) - in.local;
    float reach = length(to_muzzle);
    // Depth 0 keeps holes in the wall from painting the rifle.
    if (in.glow > 1.0) return { float4(display_color(in.local, U.state.w, in.tint), 1.0), 0.0 };
    if (in.glow > 0.0) {
        // The flash is white at the muzzle and cools along each spike.
        float heat = in.local.x >= MUZZLE_X ? saturate(1.0 - 12.0 * reach) : 0.0;
        return { float4(mix(in.tint, float3(1.0, 0.97, 0.88), heat), 1.0), 0.0 };
    }
    float3 n = normalize(in.normal);
    float edge = 1.0 - saturate(dot(n, normalize(U.eye.xyz - in.local)));
    float ambient = U.sun.w * (1.4 + 0.6 * dot(n, U.up.xyz));
    float3 lit = in.tint * (ambient + (1.0 - U.sun.w) * saturate(dot(n, -U.sun.xyz)));
    // The same sky-coloured edge the runners have, for dark on dark.
    lit += float3(0.10, 0.15, 0.22) * edge * edge * edge;
    // Each shot lights the front of the gun, strongest near the muzzle.
    float flash = U.state.x * (0.35 + 0.65 * saturate(dot(n, to_muzzle) / max(reach, 0.01)));
    lit += (0.08 + in.tint) * float3(1.0, 0.55, 0.20) * flash * saturate(0.09 / (reach * reach + 0.04));
    return { float4(lit, 1.0), 0.0 };
}
