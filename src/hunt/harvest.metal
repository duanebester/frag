
// The Harvest look: low-poly shapes in few colors, with one flat tone for each
// facet, tinted shade and a haze that glows. The field, its wheat and the boars
// all share it.
//
// `night` goes from 0 at the start of a round to 1. The sun is gone half way,
// and the moon takes its place after that, in the same part of the sky, so the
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

// From the first color over the second, when the sun is gone, to the third.
static float3 through(float3 dusk, float3 sunset, float3 dark, float night) {
    return night < 0.5 ? mix(dusk, sunset, night * 2.0) : mix(sunset, dark, night * 2.0 - 1.0);
}

// How strong the sun or the moon is. In between there are no shadows.
static float beam(float night) {
    return 1.0 - smoothstep(0.15, 0.5, night) + 0.6 * smoothstep(0.55, 0.9, night);
}

// One tone for each facet. Sides that face different ways differ in the shade
// too, or a dark shape would lose its form.
static float3 print(float3 base, float3 normal, float3 to_sun, float sun) {
    float facing = saturate(1.35 * sqrt(max(dot(normal, to_sun), 0.0)) - 0.1);
    float3 shade = SHADE_INK * (0.93 + 0.14 * normal.z + 0.07 * normal.x - 0.05 * normal.y);
    float3 lit = float3(1.03, 1.0, 0.95) * (0.94 + 0.09 * normal.z - 0.06 * normal.x);
    return base * mix(shade, lit, facing * sun);
}

// The time of day and the distance, over a color that is lit already.
static float3 hazed(float3 color, float distance, float night) {
    float3 haze = through(ink(0xf9d3a4), ink(0xe08f9c), ink(0x27345f), night);
    // Moonlight takes most of the color out of things.
    color = mix(color, float3(dot(color, float3(0.30, 0.59, 0.11))), 0.6 * smoothstep(0.5, 1.0, night));
    color *= through(float3(1.0), float3(0.80, 0.62, 0.80), float3(0.23, 0.31, 0.50), night);
    return mix(haze, color, exp(-0.0042 * max(distance - 14.0, 0.0)));
}

// 0 to 1 across the pixel in which `d` passes zero.
static float edge(float d) {
    return saturate(d / max(fwidth(d), 1e-4) + 0.5);
}
