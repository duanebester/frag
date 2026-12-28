// The Tron look: black glass with neon edges. It changes every layer, so it
// is also the one to copy for a look of your own (`--look my_look.metal`).
// `src/gfx/look_types.metal` lists what each function is given.

constant float3 NIGHT = float3(0.004, 0.008, 0.018);
constant float3 NIGHT_HAZE = float3(0.010, 0.055, 0.085);

// The materials keep their meaning: yellow leads up, blue and red are home.
static float3 neon(uint material) {
    if (material == YELLOW) return float3(1.00, 0.52, 0.04);
    if (material == BLUE) return float3(0.05, 0.30, 1.00);
    if (material == RED) return float3(1.00, 0.07, 0.03);
    return float3(0.10, 0.80, 1.00);
}

// Light from the nearest of many parallel lines: a hard core and a soft fall.
static float tube(float x, float spacing, float half_width) {
    float pixel = max(fwidth(x), 1e-4);
    float away = abs(fract(x / spacing + 0.5) - 0.5) * spacing;
    // A line thinner than a pixel gets dimmer instead of breaking up.
    float core = saturate((max(half_width, 0.5 * pixel) - away) / pixel + 0.5) * min(1.0, 2.0 * half_width / pixel);
    return core + 0.16 * exp(-7.0 * away);
}

float3 paint_sky(SkyPoint p) {
    float3 color = NIGHT + NIGHT_HAZE * 1.6 * exp(-7.0 * abs(p.ray.z));
    // The sun is an eclipse, so its shadows still have somewhere to come from.
    float turn = acos(clamp(dot(p.ray, p.to_sun), -1.0, 1.0));
    float ring = abs(turn - 0.085);
    return color + float3(0.30, 0.90, 1.00) * (smoothstep(0.006, 0.002, ring) + 0.18 * exp(-28.0 * ring));
}

float3 paint_city(MapPoint p) {
    float3 tone = random(float2(p.seed, 9)) > 0.72 ? float3(1.00, 0.34, 0.05) : float3(0.06, 0.50, 0.80);
    float clear = exp2(-0.010 * p.distance);
    if (p.material != WINDOWS) return mix(NIGHT_HAZE, NIGHT + tone * 0.35, clear);
    float along = dot(p.world.xy, float2(-p.normal.y, p.normal.x));
    float2 cell = float2(along / mix(1.6, 4.2, random(float2(p.seed, 1))), p.world.z / 3.4);
    float2 width = fwidth(cell);
    float floors = bars(cell.y, 0.05, width.y);
    // Some rooms are lit. From afar they blur into their average.
    float room = mix(step(0.80, random(floor(cell) + p.seed)), 0.2, saturate(2.5 * max(width.x, width.y)));
    float glass = bars(cell.x, 0.80, width.x) * bars(cell.y - 0.12, 0.62, width.y);
    return mix(NIGHT_HAZE, NIGHT + tone * (0.42 * floors + 0.20 * room * glass), clear);
}

static float3 roof(MapPoint p) {
    float3 light = neon(p.material);
    // Every box has narrow slanted strips along its edges. Nothing else faces
    // halfway between two axes, except a round wall, whose direction changes
    // from pixel to pixel.
    float3 size = abs(p.normal);
    float3 change = fwidth(p.normal);
    if (size.x + size.y + size.z > 1.405 && change.x + change.y + change.z < 1e-4) return light + 0.22;

    // Dark glass. The sun still counts, or players would cast no shadow.
    float3 body = float3(0.010, 0.016, 0.026) * (0.4 + 1.3 * p.sun) + 0.006 * p.ambient;
    if (p.material >= YELLOW && p.material <= RED) body += light * (0.10 + 0.10 * p.sun);
    if (p.normal.z > 0.9) {
        float grid = max(tube(p.world.x, 2.0, 0.018), tube(p.world.y, 2.0, 0.018));
        return body + light * 0.55 * grid;
    }
    // Light pools where a wall meets the floor it stands on.
    return body + light * 0.10 * exp(-1.6 * max(p.world.z, 0.0));
}

float3 paint_map(MapPoint p) {
    if (p.material == LAMP) return float3(0.55, 0.95, 1.00);
    return mix(NIGHT_HAZE, roof(p), exp2(-0.006 * p.distance));
}

// A black suit with the outline and the armor of its team lit up.
float3 paint_player(PlayerPoint p) {
    float strongest = max(p.tint.r, max(p.tint.g, p.tint.b));
    bool armor = strongest > 0.2;
    float3 light = armor ? p.tint / strongest : float3(0.10, 0.45, 0.60);
    float3 lit = float3(0.006, 0.009, 0.014) + light * (armor ? 0.55 + 1.2 * p.edge * p.edge : 0.03 + 0.35 * pow(p.edge, 4.0));
    lit = mix(lit, mix(light, float3(1.0), 0.55), p.glow);
    float3 flare = p.shielded ? float3(0.40, 0.95, 1.0) * (0.35 + 1.2 * p.edge) : float3(1.0, 0.55, 0.20);
    return mix(lit, flare, p.hit * (p.shielded ? 0.35 + 0.6 * p.edge : 0.75));
}

float3 paint_gun(GunPoint p) {
    if (p.flash) return mix(float3(0.15, 0.80, 1.0), float3(1.0), saturate(1.0 - 9.0 * p.to_muzzle));
    // Whatever part of a gun has a color of its own is a light on it.
    float strongest = max(p.tint.r, max(p.tint.g, p.tint.b));
    float weakest = min(p.tint.r, min(p.tint.g, p.tint.b));
    float vivid = smoothstep(0.35, 0.70, (strongest - weakest) / max(strongest, 0.05));
    float3 body = p.tint * (0.05 + 0.10 * saturate(p.up));
    float3 lit = body + float3(0.03, 0.30, 0.42) * pow(p.edge, 4.0) + vivid * p.tint / max(strongest, 0.05) * 0.8;
    return lit + float3(0.10, 0.45, 0.60) * p.shot;
}

// A blast that breaks up into cells, which go out one after another.
float4 paint_smoke(SmokePoint p) {
    constexpr float CELLS = 7.0;
    float2 place = p.place * CELLS;
    float r = length((floor(place) + 0.5) / CELLS);
    if (r >= 1.0) return float4(0.0);
    float pick = random(floor(place) + floor(p.seed * 91.0));
    float body = 1.0 - r + 0.7 * (pick - 0.5);
    float2 inside = abs(fract(place) - 0.5);
    float rim = smoothstep(0.34, 0.44, max(inside.x, inside.y));
    float3 light = mix(float3(0.02, 0.30, 0.45), float3(1.0, 0.36, 0.04), saturate(2.5 * p.heat));
    light = mix(light, float3(1.0, 0.95, 0.85), smoothstep(0.55, 0.95, p.heat * (0.5 + body)));
    float alpha = p.opacity * step(0.18, body) * step(pick, 0.25 + p.opacity) * (0.35 + 0.65 * rim);
    return float4(light * (0.18 + 0.9 * rim + 0.8 * p.heat), alpha * smoothstep(0.0, 0.4, p.height));
}
