
// Keep the city and sky in the opaque batch so they share early depth rejection.
struct SkylineOut {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float light;
    float depth;
    uint material [[flat]];
};

vertex SkylineOut opaque_vertex(uint id [[vertex_id]],
    device const Vertex* vertices [[buffer(0)]], device const float* light [[buffer(1)]],
    constant FrameUniforms& U [[buffer(2)]]) {
    SkylineOut out;
    out.world = vertices[id].position.xyz;
    out.normal = vertices[id].normal.xyz;
    out.material = uint(vertices[id].normal.w);
    out.light = light[id];
    // Remove camera translation for the sky and pin it behind every building.
    bool sky = out.material == 7;
    out.position = U.view_proj * float4(out.world, sky ? 0.0 : 1.0);
    if (sky) out.position.z = out.position.w * 0.99999;
    out.depth = out.position.w;
    return out;
}

// Keep strong contrast on the playable roof and push distant silhouettes into haze.
fragment float4 opaque_fragment(SkylineOut in [[stage_in]], constant FrameUniforms& U [[buffer(2)]]) {
    float3 horizon = float3(0.86, 0.94, 1.0);
    float3 sun = -U.sun_dir.xyz;
    if (in.material == 7) {
        float3 ray = normalize(in.world);
        float3 sky = mix(horizon, float3(0.035, 0.32, 0.75), saturate(ray.z * 1.35));
        float glare = saturate(dot(ray, sun));
        return float4(sky + float3(1, 0.88, 0.65) * (0.48 * pow(glare, 16.0) + pow(glare, 750.0)), 1);
    }
    float direct = saturate(dot(in.normal, sun));
    if (in.material >= 5) {
        float3 tower = float3(0.31, 0.44, 0.58) + 0.65 * direct;
        if (in.material == 5) {
            float band = fract(in.world.z / 3.4);
            tower *= 1.0 - 0.38 * smoothstep(0.22, 0.27, band) * (1.0 - smoothstep(0.76, 0.81, band));
        }
        return float4(mix(tower, horizon, clamp(in.depth * 0.007, 0.32, 0.87)), 1);
    }
    float3 tint = MATERIAL_ALBEDO[min(in.material, 3u)];
    float ambient = mix(0.48, 1.0, in.light);
    if (in.material == 4) {
        float2 seam = abs(fract(in.world.xy / 2.0 + 0.5) - 0.5);
        float2 pixel = max(fwidth(in.world.xy) * 0.5, 0.001);
        float2 joint = saturate(1.0 - seam / pixel) * saturate(0.006 / pixel);
        tint = float3(0.73, 0.77, 0.8) * (1.0 - 0.22 * max(joint.x, joint.y));
        direct *= in.light;
        ambient = 0.78;
    }
    float3 shade = float3(0.34, 0.46, 0.63) * ambient;
    float3 color = tint * (shade + float3(1.16, 0.97, 0.72) * direct);
    return float4(mix(color, horizon, saturate(in.depth * 0.002)), 1);
}
