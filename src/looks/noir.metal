// Black and white, but for what matters in a fight: the teams, the yellow
// ways up and fire. A small look to start from, because it only changes the
// usual colors (`day`). Layers it leaves out, such as the gun, stay as usual.

static float3 gray(float3 color) {
    float light = dot(color, float3(0.21, 0.72, 0.07));
    // More contrast than daylight, with the black slightly blue.
    return mix(float3(0.010, 0.011, 0.014), float3(1.0), smoothstep(0.03, 0.95, light));
}

float3 paint_map(MapPoint p) {
    if (p.material >= YELLOW && p.material <= RED) return p.day;
    return gray(p.day);
}

float3 paint_city(MapPoint p) { return 0.8 * gray(p.day); }

float3 paint_sky(SkyPoint p) { return 0.7 * gray(p.day); }
