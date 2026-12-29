// Harvest's flat inks in Sumi's winter palette. Mix the printed colors in
// sRGB first, then convert once for the framebuffer. No bounced light or gloss.
constant float3 MIST = float3(0.67, 0.81, 0.83);
constant float3 PAPER = float3(0.92, 0.95, 0.92);
constant float3 SEAL = float3(0.96, 0.29, 0.19);
constant float3 INDIGO = float3(0.22, 0.60, 0.98);
constant float3 OCHRE = float3(1.0, 0.73, 0.28);

static float3 to_light(float3 color) {
    return select(pow((color + 0.055) / 1.055, 2.4), color / 12.92, color <= 0.04045);
}

// Let the shaded faces differ by orientation too, so a corner stays legible
// when both sides are in shadow. Keep the sunlit faces slightly warm.
static float3 print_face(float3 ink, float3 normal, float sun) {
    float3 shade = float3(0.44, 0.53, 0.66) * (0.93 + 0.14 * normal.z + 0.07 * normal.x - 0.05 * normal.y);
    float3 lit = float3(1.03, 1.0, 0.95) * (0.94 + 0.09 * normal.z - 0.06 * normal.x);
    return ink * mix(shade, lit, sun);
}

float3 paint_map(MapPoint p) {
    // Recover each triangle's plane even where Day smooths the normals across
    // a curved wall. Orient it with the mesh normal on either side of a face.
    float3 plane = cross(dfdx(p.world), dfdy(p.world));
    float3 face = normalize(dot(plane, p.normal) < 0.0 ? -plane : plane);
    float visible = saturate(p.sun / max(dot(p.normal, p.to_sun), 0.001));
    float facing = saturate(1.35 * sqrt(saturate(dot(face, p.to_sun))) - 0.1);
    if (p.material == LAMP) return to_light(PAPER);
    float3 base = float3(0.80, 0.86, 0.88);
    if (p.material == FLOOR) base = mix(float3(0.61, 0.70, 0.75), OCHRE, p.arrow);
    if (p.material == YELLOW) base = OCHRE;
    if (p.material == RED) base = SEAL;
    if (p.material == BLUE) base = INDIGO;
    float3 color = print_face(base, face, facing * visible);
    return to_light(mix(MIST, color, exp2(-0.009 * max(p.distance - 14.0, 0.0))));
}

// The city plays the part of the field's distant hills. Group towers in
// layers of mist, leaving their silhouettes free of windows and reflections.
float3 paint_city(MapPoint p) {
    float3 ink = mix(float3(0.29, 0.40, 0.50), float3(0.52, 0.63, 0.69), step(0.5, random(float2(p.seed, 7))));
    float3 color = print_face(ink, p.normal, saturate(1.35 * sqrt(p.sun) - 0.1));
    return to_light(mix(MIST, color, exp2(-0.018 * p.distance)));
}

// Cut clouds out of the existing sky mask and leave a pale winter disc.
float3 paint_sky(SkyPoint p) {
    float band = floor(saturate(p.ray.z * 1.9) * 7.0 + 0.5) / 7.0;
    float3 sky = mix(MIST, float3(0.24, 0.39, 0.52), band);
    float disc = dot(p.ray, p.to_sun) - 0.9976;
    sky = mix(sky, PAPER, saturate(disc / max(fwidth(disc), 1e-6) + 0.5));
    return to_light(mix(sky, float3(0.82, 0.88, 0.87), smoothstep(0.20, 0.22, p.cloud)));
}

float3 paint_player(PlayerPoint p) {
    float3 team = p.tint.r > p.tint.b ? SEAL : INDIGO;
    bool armor = max(p.tint.r, p.tint.b) > 0.2;
    float3 coat = print_face(armor ? team : float3(0.14, 0.19, 0.26), p.normal, p.sun);
    if (armor) coat = mix(coat, team, 0.53);
    float3 flash = p.shielded ? float3(0.52, 0.91, 1.0) : PAPER;
    return to_light(mix(mix(coat, PAPER, p.glow), flash, p.hit));
}

float3 paint_gun(GunPoint p) {
    if (p.flash) return to_light(mix(OCHRE, PAPER, saturate(1.0 - 8.0 * p.to_muzzle)));
    float3 steel = float3(0.21, 0.28, 0.36) + 0.38 * p.tint;
    float3 color = print_face(steel, p.normal, p.sun);
    return to_light(color + 0.16 * PAPER * step(0.7, p.up) + OCHRE * p.shot);
}
