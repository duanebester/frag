// The local player's rifle. The CPU sends one matrix that already holds the
// recoil and sway, plus the lights turned into the rifle's own space.
// Constants above this file's text come from `geom/rifle.zig`.

#include <metal_stdlib>
using namespace metal;

struct Vertex {
    float4 position; // w = joint: 1 bolt, 2 flash
    float4 normal;   // w = material
};

struct ViewmodelUniforms {
    float4x4 clip;
    float4 sun;   // xyz = unit direction from the sun, w = ambient floor
    float4 up;    // xyz = world up
    float4 eye;   // xyz = camera position
    float4 state; // flash size, flash roll, bolt travel in metres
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
    float glow [[flat]];
};

constant float3 TINT[5] = {
    float3(0.050, 0.056, 0.070), // metal
    float3(0.78, 0.80, 0.83),    // shell
    float3(0.80, 0.035, 0.025),  // accent
    float3(0.10, 0.85, 1.00),    // lens
    float3(1.00, 0.62, 0.18),    // flash
};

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
    uint material = uint(v.normal.w);
    VsRifleOut out;
    out.position = U.clip * float4(p, 1.0);
    out.local = p;
    out.normal = v.normal.xyz;
    out.tint = TINT[material];
    out.glow = material >= 3 ? 1.0 : 0.0;
    return out;
}

fragment Surface viewmodel_fragment(VsRifleOut in [[stage_in]], constant ViewmodelUniforms& U [[buffer(2)]]) {
    float3 to_muzzle = float3(MUZZLE_X, 0, 0) - in.local;
    float reach = length(to_muzzle);
    // Depth 0 keeps holes in the wall from painting the rifle.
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
