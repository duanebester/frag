
// Rain, in the box of air around the eye. `harvest.metal` comes first.

constant float3 AIR = float3(20, 20, 14);
// Metres a second, with the wind that also bends the wheat.
constant float3 FALL = float3(1.6, 0.6, -13);
constant float STREAK_M = 0.5;

struct RainOut {
    float4 position [[position]];
    float3 world [[flat]];
};

static float chance(uint which, float salt) {
    return fract(sin(float(which) * 12.9898 + salt * 78.233) * 43758.5453);
}

vertex RainOut rain_vertex(uint id [[vertex_id]], uint which [[instance_id]],
    constant FrameUniforms& U [[buffer(2)]], constant float& time_s [[buffer(4)]]) {
    float3 eye = camera_position(U.view_proj);
    // The box repeats without end, so a drop that leaves it on one side is one
    // that comes in on the other.
    float3 start = float3(chance(which, 1.0), chance(which, 2.0), chance(which, 3.0));
    float3 away = (fract(start + (time_s * FALL - eye) / AIR) - 0.5) * AIR;
    RainOut out;
    out.world = eye + away;
    float far = length(away);
    // Any nearer, one drop would be a bar across the screen.
    if (far < 1.2) {
        out.position = float4(2, 2, 2, 1);
        return out;
    }
    float3 down = normalize(FALL);
    // Far drops get wider, or they would be thinner than a pixel and flicker.
    float3 side = normalize(cross(down, away)) * max(0.004, 0.0009 * far);
    float3 corner = id == 2 ? -down * STREAK_M : (id == 0 ? side : -side);
    out.position = U.view_proj * float4(out.world + corner, 1.0);
    return out;
}

// A flat streak a little brighter than the haze behind it. A negative depth
// keeps bullet holes off it, as on the wheat.
fragment Surface rain_fragment(RainOut in [[stage_in]], constant FrameUniforms& U [[buffer(2)]]) {
    float3 eye = camera_position(U.view_proj);
    float lamp = lamplight(in.world, eye, U.view_proj, U.ground.w);
    float3 color = hazed(ink(0xeef6f8), distance(in.world, eye), U.sun_dir.w, lamp, U.air.xy);
    color = mix(haze_ink(U.sun_dir.w, U.air.x), color, 0.6);
    return { float4(to_light(color), 1), -1.0 / in.position.w };
}
