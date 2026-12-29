// Sumi. Keep the darkest ink for figures and the palest paper for the sky.
constant float3 INK = float3(0.005, 0.008, 0.018);
constant float3 SLATE = float3(0.063, 0.107, 0.153);
constant float3 MIST = float3(0.33, 0.52, 0.57);
constant float3 PAPER = float3(0.70, 0.84, 0.85);
constant float3 SEAL = float3(0.79, 0.058, 0.027);
constant float3 INDIGO = float3(0.026, 0.25, 0.76);
constant float3 OCHRE = float3(0.95, 0.48, 0.095);

// Stagger the ends of long strokes. Fade to their average before they shimmer.
static float brush(float2 place) {
    float2 width = fwidth(place);
    float row = floor(place.y);
    float pigment = random(float2(floor(place.x + 0.37 * row), row));
    return (pigment - 0.5) * saturate(1.0 - max(width.x, width.y));
}

float3 paint_sky(SkyPoint p) {
    float2 sheet = p.ray.xy / (1.1 + max(p.ray.z, 0.0));
    float wash = p.cloud + 0.045 * brush(sheet * float2(48, 240));
    float3 sky = mix(MIST, float3(0.10, 0.23, 0.32), saturate(1.6 * p.ray.z));
    float sun = smoothstep(0.997, 0.998, dot(p.ray, p.to_sun));
    return mix(sky, PAPER, saturate(wash + sun));
}

// Distant windows merge into broad silhouettes as the fog thickens.
float3 paint_city(MapPoint p) {
    float along = dot(p.world.xy, float2(-p.normal.y, p.normal.x));
    float stroke = brush(float2(along * 0.21 + p.seed, p.world.z * 3.0));
    float value = p.day.g + 0.08 * stroke;
    float3 tower = mix(INK, SLATE, smoothstep(0.20, 0.36, value));
    tower += float3(0.12, 0.16, 0.19) * smoothstep(0.56, 0.65, value);
    return mix(tower, MIST, 1.0 - exp2(-0.016 * p.distance));
}

// Follow the changing light on sliding walls instead of stamping strokes in
// world space. A narrow dark band follows the bevels of the concrete boxes.
float3 paint_map(MapPoint p) {
    if (p.material == LAMP) return PAPER;
    float light = p.ambient.g * 0.52 + p.sun * 0.62;
    float3 wash = mix(float3(0.025, 0.043, 0.072), SLATE, smoothstep(0.12, 0.20, light));
    wash += float3(0.065, 0.090, 0.11) * smoothstep(0.30, 0.36, light);
    wash += float3(0.20, 0.24, 0.24) * smoothstep(0.57, 0.66, light);
    float3 axis = abs(p.normal);
    // Cylinders pass through the same angles but their normals keep turning.
    float3 turn = fwidth(p.normal);
    float bevel = turn.x + turn.y + turn.z < 1e-4 ? smoothstep(1.38, 1.41, axis.x + axis.y + axis.z) : 0.0;
    float edge = 1.0 - smoothstep(0.02, 0.16, -dot(p.normal, p.view));
    float3 color = wash * (0.72 + 0.48 * p.day.g);
    // The ramp arrows are painted into the paving rather than separate faces.
    bool arrow = p.material == FLOOR && p.day.r > p.day.b * 1.25;
    if (arrow || (p.material >= YELLOW && p.material <= RED)) {
        float3 dye = p.material == RED ? SEAL : p.material == BLUE ? INDIGO : OCHRE;
        color = dye * (0.44 + 0.53 * light);
    }
    color = mix(color, INK, max(0.56 * bevel, 0.76 * edge));
    return mix(color, MIST, 0.32 * smoothstep(6.0, 50.0, p.distance));
}

// Reserve saturated pigment for team plates. Hits, shields and the visor
// remain lighter than the mist, even in a tunnel.
float3 paint_player(PlayerPoint p) {
    float3 dye = p.tint.r > p.tint.b ? SEAL : INDIGO;
    float lit = smoothstep(0.18, 0.28, p.sun);
    float3 coat = mix(INK, SLATE * 0.56, lit);
    if (max(p.tint.r, p.tint.b) > 0.2) coat = dye * (0.60 + 0.40 * lit);
    coat = mix(coat, INK, smoothstep(0.64, 0.84, p.edge));
    coat = mix(coat, PAPER, p.glow);
    return mix(coat, p.shielded ? float3(0.32, 0.90, 1.0) : float3(1.0, 0.54, 0.23), p.hit);
}

float3 paint_gun(GunPoint p) {
    if (p.flash) return mix(OCHRE, PAPER, saturate(1.0 - p.to_muzzle * 8.0));
    float scratches = brush(float2(p.local.x + p.local.y, p.local.z) * float2(14, 390));
    float light = 0.48 * p.up + p.sun + 0.13 * scratches;
    float3 steel = mix(INK, SLATE, smoothstep(-0.1, 0.08, light));
    steel += MIST * 0.48 * smoothstep(0.34, 0.44, light);
    return mix(steel + p.tint * 0.16, INK, smoothstep(0.70, 0.86, p.edge)) + OCHRE * p.shot;
}

// Keep the normal smoke coverage so the look grants no clearer sightline.
float4 paint_smoke(SmokePoint p) {
    float3 ash = mix(INK, SLATE, smoothstep(0.12, 0.18, p.day.g));
    float3 fire = mix(SEAL, OCHRE, smoothstep(0.28, 0.38, p.day.g));
    float3 color = mix(ash, fire, smoothstep(0.35, 0.50, p.day.r));
    return float4(mix(color, PAPER, smoothstep(0.65, 0.80, p.day.g)), p.day.a);
}
