// Zenith keeps Day's panel joints, ramp markings and moving shadows. Push
// shaded concrete toward skylight and let direct sun bring it back to white.
float3 paint_map(MapPoint p) {
    if (p.material >= YELLOW && p.material <= RED) return p.day;
    if (p.material == LAMP) return float3(1.0, 0.97, 0.89);

    float sun = smoothstep(0.0, 0.55, p.sun);
    float3 shade = float3(0.48, 0.78, 1.12);
    float3 porcelain = p.day * mix(shade, float3(1.12, 1.10, 1.08), sun);
    // Keep the walking surface a step darker than the cover standing on it.
    if (p.material == FLOOR) return porcelain * float3(0.87, 0.91, 0.96);
    float edge = 1.0 - saturate(-dot(p.normal, p.view));
    return porcelain + float3(0.08, 0.12, 0.16) * edge * edge * p.ambient.b;
}

// Day already reflects the sky in each pane. Tint the dark glass more than
// the frames and wash distant towers into the same air as the horizon.
constant float3 AIR = float3(0.74, 0.91, 1.0);

float3 paint_city(MapPoint p) {
    float3 color = p.day * mix(float3(0.28, 0.67, 1.08), float3(1.10), smoothstep(0.28, 0.78, p.day.r));
    return mix(color, AIR, smoothstep(45.0, 220.0, p.distance));
}

float3 paint_sky(SkyPoint p) {
    float high = saturate(p.ray.z * 1.6);
    float3 blue = mix(float3(0.015, 0.40, 0.88), float3(0.006, 0.12, 0.52), high);
    float3 sky = mix(blue, AIR, exp2(-10.0 * max(p.ray.z, 0.0)));
    float facing = dot(p.ray, p.to_sun);
    float glare = 0.36 * smoothstep(0.90, 1.0, facing) + smoothstep(0.9992, 0.9996, facing);
    return mix(sky, float3(1.0), p.cloud) + float3(1.0, 0.95, 0.80) * glare;
}
