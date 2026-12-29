
// The Harvest look: low-poly shapes in few colors, with one flat tone for each
// facet, tinted shade and a haze that glows. The field, its wheat and the hogs
// all share it.
//
// `night` goes from -1 by day through 0 at dusk to 1. The sun is gone half way
// from dusk, and the moon takes its place after that, in the same part of the sky, so the
// shadow map stays right without being drawn again.
//
// Colors are mixed as they look on the screen (sRGB) and only turned into
// light at the very end, because a print mixes inks and not light. Mixed as
// light, the shaded side of everything would come out too dark.

constant float3 SHADE_INK = float3(0.58, 0.50, 0.66);

static float3 ink(uint hex) {
    return float3(hex >> 16 & 255, hex >> 8 & 255, hex & 255) / 255.0;
}

static float3 to_light(float3 color) {
    return select(pow((color + 0.055) / 1.055, 2.4), color / 12.92, color <= 0.04045);
}

// From day to dusk, on to when the sun is gone, and to the night.
static float3 through(float3 day, float3 dusk, float3 sunset, float3 dark, float night) {
    if (night < 0.0) return mix(dusk, day, -night);
    return night < 0.5 ? mix(dusk, sunset, night * 2.0) : mix(sunset, dark, night * 2.0 - 1.0);
}

// The camera is where clip x, y and w are all zero.
static float3 camera_position(float4x4 m) {
    float3 a = float3(m[0].x, m[1].x, m[2].x);
    float3 b = float3(m[0].y, m[1].y, m[2].y);
    float3 c = float3(m[0].w, m[1].w, m[2].w);
    return -(m[3].x * cross(b, c) + m[3].y * cross(c, a) + m[3].w * cross(a, b)) / dot(a, cross(b, c));
}

// How much of the sun or the moon falls on something, where `open` is how much
// of the way to it is free. In between them there are no shadows, and neither
// are there under clouds, through which everything gets about half.
static float beam(float night, float open, float cloud) {
    return (1.0 - smoothstep(0.15, 0.5, night) + 0.6 * smoothstep(0.55, 0.9, night)) * mix(open, 0.55, cloud);
}

// What the distance fades into. Clouds take most of its color.
static float3 haze_ink(float night, float cloud) {
    float3 haze = through(ink(0xd3e9ec), ink(0xf9d3a4), ink(0xe08f9c), ink(0x27345f), night);
    return mix(haze, dot(haze, float3(0.30, 0.59, 0.11)) * float3(0.86, 0.91, 0.95), 0.75 * cloud);
}

// One tone for each facet. Sides that face different ways differ in the shade
// too, or a dark shape would lose its form.
static float3 print(float3 base, float3 normal, float3 to_sun, float sun) {
    float facing = saturate(1.35 * sqrt(max(dot(normal, to_sun), 0.0)) - 0.1);
    float3 shade = SHADE_INK * (0.93 + 0.14 * normal.z + 0.07 * normal.x - 0.05 * normal.y);
    float3 lit = float3(1.03, 1.0, 0.95) * (0.94 + 0.09 * normal.z - 0.06 * normal.x);
    return base * mix(shade, lit, facing * sun);
}

// 0 to 1 across the pixel in which `d` passes zero.
static float edge(float d) {
    return saturate(d / max(fwidth(d), 1e-4) + 0.5);
}

// How much of the hunter's flashlight falls on a point: a bright disc in a
// wider dim one, cut from paper like everything here, that fades with the
// distance. It casts no shadows, because he looks from where it shines, and so
// would never see one. The way he looks is the row that makes clip w.
static float lamplight(float3 world, float3 eye, float4x4 view_proj, float on) {
    float3 way = world - eye;
    float away = length(way);
    float turn = acos(clamp(dot(way, normalize(float3(view_proj[0].w, view_proj[1].w, view_proj[2].w))) / max(away, 1e-3), -1.0, 1.0));
    float disc = 0.45 * edge(0.36 - turn) + 0.55 * edge(0.24 - turn);
    return on * disc * (1.0 - smoothstep(14.0, 48.0, away));
}

// The time of day, the weather, the flashlight and the distance, over a color
// that is lit already. By day the flashlight adds nothing. `air` is how clouded
// it is and how thick the mist.
static float3 hazed(float3 color, float distance, float night, float lamp, float2 air) {
    float3 haze = haze_ink(night, air.x);
    // Moonlight takes most of the color out of things, and clouds some.
    float pale = max(0.6 * smoothstep(0.5, 1.0, night), 0.25 * air.x);
    color = mix(color, float3(dot(color, float3(0.30, 0.59, 0.11))), pale * (1.0 - lamp));
    color *= max(lamp * float3(1.0, 0.96, 0.84), through(float3(1.0, 1.04, 1.06), float3(1.0), float3(0.80, 0.62, 0.80), float3(0.23, 0.31, 0.50), night));
    // In the thickest mist a third is left of a hog 60 m away.
    return mix(haze, color, exp(-mix(0.0042, 0.020, air.y) * max(distance - mix(14.0, 5.0, air.y), 0.0)));
}
