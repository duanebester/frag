
// The Tron look: a second way to color every layer, picked by
// `shaders.Style`. Each part below is compiled behind the shader of its layer
// and replaces only the fragment stage. Shapes, motion and shadows stay as
// they are, so nobody can stand somewhere else because of how a player likes
// the game to look.

#if TRON_LAYER == TRON_MAP

constant half3 NIGHT = half3(0.004, 0.008, 0.018);
constant half3 NIGHT_HAZE = half3(0.010, 0.055, 0.085);

// The materials keep their meaning: yellow leads up, blue and red are home.
static half3 neon(uint material) {
    if (material == 1) return half3(1.00, 0.52, 0.04);
    if (material == 2) return half3(0.05, 0.30, 1.00);
    if (material == 3) return half3(1.00, 0.07, 0.03);
    return half3(0.10, 0.80, 1.00);
}

// Light from the nearest of many parallel lines: a hard core and a soft fall.
static float tube(float x, float spacing, float half_width) {
    float pixel = max(fwidth(x), 1e-4);
    float away = abs(fract(x / spacing + 0.5) - 0.5) * spacing;
    // A line thinner than a pixel gets dimmer instead of breaking up.
    float core = saturate((max(half_width, 0.5 * pixel) - away) / pixel + 0.5) * min(1.0, 2.0 * half_width / pixel);
    return core + 0.16 * exp(-7.0 * away);
}

static half3 night_sky(float3 ray, float3 sun) {
    half3 color = NIGHT + NIGHT_HAZE * half(1.6 * exp(-7.0 * abs(ray.z)));
    // The sun is an eclipse, so its shadows still have somewhere to come from.
    float turn = acos(clamp(dot(ray, sun), -1.0, 1.0));
    float ring = abs(turn - 0.085);
    return color + half3(0.30, 0.90, 1.00) * half(smoothstep(0.006, 0.002, ring) + 0.18 * exp(-28.0 * ring));
}

static half3 night_city(SkylineOut in, float3 normal) {
    half3 tone = hash(float2(in.seed, 9)) > 0.72 ? half3(1.00, 0.34, 0.05) : half3(0.06, 0.50, 0.80);
    if (in.material != FACADE) return NIGHT + tone * 0.35h;
    float along = dot(in.world.xy, float2(-normal.y, normal.x));
    float2 cell = float2(along / mix(1.6, 4.2, hash(float2(in.seed, 1))), in.world.z / 3.4);
    float2 width = fwidth(cell);
    float floors = bars(cell.y, 0.05, width.y);
    // Some rooms are lit. From afar they blur into their average.
    float room = mix(step(0.80, hash(floor(cell) + in.seed)), 0.2, saturate(2.5 * max(width.x, width.y)));
    float glass = bars(cell.x, 0.80, width.x) * bars(cell.y - 0.12, 0.62, width.y);
    return NIGHT + tone * half(0.42 * floors + 0.20 * room * glass);
}

static half3 night_roof(SkylineOut in, float3 normal, half direct) {
    half3 light = neon(in.material);
    bool floor_like = normal.z > 0.9;
    // Every box has narrow slanted strips along its edges (`Canvas.bevels`).
    // Nothing else faces halfway between two axes, except a round wall, whose
    // direction changes from pixel to pixel.
    float3 size = abs(normal);
    float3 change = fwidth(normal);
    if (size.x + size.y + size.z > 1.405 && change.x + change.y + change.z < 1e-4) return light + 0.22h;

    // Dark glass. The sun still counts, or players would cast no shadow.
    half3 body = half3(0.010, 0.016, 0.026) * (0.4h + 1.3h * direct) + 0.006h * in.ambient;
    if (in.material >= 1 && in.material <= 3) body += light * (0.10h + 0.10h * direct);
    if (floor_like) {
        float grid = max(tube(in.world.x, 2.0, 0.018), tube(in.world.y, 2.0, 0.018));
        return body + light * half(0.55 * grid);
    }
    // Light pools where a wall meets the floor it stands on.
    return body + light * half(0.10 * exp(-1.6 * max(in.world.z, 0.0)));
}

fragment Surface tron_opaque_fragment(SkylineOut in [[stage_in]], constant FrameUniforms& U [[buffer(2)]],
    depth2d<float> sun_map [[texture(0)]], texture2d<half> sky [[texture(1)]], depth2d<float> figures [[texture(2)]],
    constant uint* near [[buffer(6)]]) {
    float3 sun = -U.sun_dir.xyz;
    if (in.material == SKYBOX) return { float4(float3(night_sky(normalize(in.world), sun)), 1), in.depth };
    if (in.material == GLOW) return { float4(0.55, 0.95, 1.00, 1), in.depth };

    float3 normal = normalize(float3(in.normal));
    bool city = in.material >= FACADE;
    half3 color;
    if (city) {
        color = night_city(in, normal);
    } else {
        half direct = saturate(in.direct);
        if (direct > 0) direct *= half(sunlight(sun_map, figures, near, in.sun_uvz));
        color = night_roof(in, normal, direct);
    }
    half clear = half(exp2((city ? -0.010 : -0.006) * in.depth));
    return { float4(float3(mix(NIGHT_HAZE, color, clear)), 1), in.depth };
}

#elif TRON_LAYER == TRON_FIGURES

// A black suit with the outline and the armor of its team lit up.
fragment Surface tron_peer_fragment(VsPeerOut in [[stage_in]], constant PeerUniforms& U [[buffer(2)]]) {
    float3 n = normalize(in.normal);
    float edge = 1.0 - saturate(dot(n, normalize(U.eye.xyz - in.world)));
    float strongest = max(in.tint.r, max(in.tint.g, in.tint.b));
    bool armor = strongest > 0.2;
    float3 light = armor ? in.tint / strongest : float3(0.10, 0.45, 0.60);
    float3 lit = float3(0.006, 0.009, 0.014) + light * (armor ? 0.55 + 1.2 * edge * edge : 0.03 + 0.35 * edge * edge * edge * edge);
    lit = mix(lit, mix(light, float3(1.0), 0.55), in.glow);
    float3 flare = in.shielded > 0.5 ? float3(0.40, 0.95, 1.0) * (0.35 + 1.2 * edge) : float3(1.0, 0.55, 0.20);
    lit = mix(lit, flare, in.flash * (in.shielded > 0.5 ? 0.35 + 0.6 * edge : 0.75));
    return { float4(lit, 1.0), -1.0 / in.position.w };
}

#elif TRON_LAYER == TRON_GUN

fragment Surface tron_viewmodel_fragment(VsRifleOut in [[stage_in]], constant ViewmodelUniforms& U [[buffer(2)]]) {
    if (in.glow > 1.0) return { float4(display_color(in.local, U.display, U.state.w, U.eye.w, float3(0.0)), 1.0), -1.0 / in.position.w };
    float3 to_muzzle = U.muzzle.xyz - in.local;
    float reach = length(to_muzzle);
    if (in.glow > 0.0) return { float4(mix(float3(0.15, 0.80, 1.0), float3(1.0), saturate(1.0 - 9.0 * reach)), 1.0), -1.0 / in.position.w };
    float3 n = normalize(in.normal);
    float edge = 1.0 - saturate(dot(n, normalize(U.eye.xyz - in.local)));
    // Whatever part of a gun has a color of its own is a light on it.
    float strongest = max(in.tint.r, max(in.tint.g, in.tint.b));
    float weakest = min(in.tint.r, min(in.tint.g, in.tint.b));
    float vivid = smoothstep(0.35, 0.70, (strongest - weakest) / max(strongest, 0.05));
    float3 body = in.tint * (0.05 + 0.10 * saturate(dot(n, U.up.xyz)));
    float3 lit = body + float3(0.03, 0.30, 0.42) * edge * edge * edge * edge + vivid * in.tint / max(strongest, 0.05) * 0.8;
    float flash = U.state.x * (0.35 + 0.65 * saturate(dot(n, to_muzzle) / max(reach, 0.01)));
    lit += float3(0.10, 0.45, 0.60) * flash * saturate(0.09 / (reach * reach + 0.04));
    return { float4(lit, 1.0), -1.0 / in.position.w };
}

#elif TRON_LAYER == TRON_SMOKE

// A blast that breaks up into cells, which go out one after another.
fragment SmokeOut tron_smoke_fragment(VsFxOut in [[stage_in]]) {
    constexpr float CELLS = 7.0;
    float2 place = in.place.xy * CELLS;
    float2 cell = (floor(place) + 0.5) / CELLS;
    float r = length(cell);
    if (r >= 1.0) return SmokeOut{ float4(0.0), float4(0.0) };
    float heat = in.color.r;
    float pick = fx_hash(floor(place) + floor(in.color.g * 91.0));
    float body = 1.0 - r + 0.7 * (pick - 0.5);
    float2 inside = abs(fract(place) - 0.5);
    float rim = smoothstep(0.34, 0.44, max(inside.x, inside.y));
    float3 light = mix(float3(0.02, 0.30, 0.45), float3(1.0, 0.36, 0.04), saturate(2.5 * heat));
    light = mix(light, float3(1.0, 0.95, 0.85), smoothstep(0.55, 0.95, heat * (0.5 + body)));
    float3 color = light * (0.18 + 0.9 * rim + 0.8 * heat);
    float alpha = in.color.a * step(0.18, body) * step(pick, 0.25 + in.color.a) * (0.35 + 0.65 * rim);
    float height = in.color.b + in.ray.z - in.hole.z;
    alpha *= smoothstep(0.0, 0.4, height);
    return SmokeOut{ float4(color * alpha, alpha), float4(in.depth * alpha, in.depth * in.depth * alpha, 0.0, alpha) };
}

#endif
