
// Skyline: one draw for the rooftop, the city and the sky. Sky light and
// bounced sunlight are baked per vertex; sun shadows come from a depth map
// drawn once at startup. Everything else is computed, not sampled.

// Paired with SUN, SKY and ALBEDO in `geom/canvas.zig`.
constant float3 SUN = float3(1.95, 1.62, 1.22);
constant float3 SKY = float3(0.40, 0.56, 0.84);
constant float3 PLAIN = float3(0.84, 0.84, 0.82);
constant float3 PAVING = float3(0.62, 0.64, 0.66);
constant float3 HORIZON = float3(0.70, 0.83, 0.95);

constant uint ROOF = 4, FACADE = 5, TRIM = 6, SKYBOX = 7, GLOW = 8;

struct SkylineOut {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float3 bounce;
    float3 sun_uvz;
    float sky;
    float3 eye [[flat]];
    float seed [[flat]];
    uint material [[flat]];
};

// The camera is where clip x, y and w are all zero.
static float3 camera_position(float4x4 m) {
    float3 a = float3(m[0].x, m[1].x, m[2].x);
    float3 b = float3(m[0].y, m[1].y, m[2].y);
    float3 c = float3(m[0].w, m[1].w, m[2].w);
    return -(m[3].x * cross(b, c) + m[3].y * cross(c, a) + m[3].w * cross(a, b)) / dot(a, cross(b, c));
}

vertex SkylineOut opaque_vertex(uint id [[vertex_id]],
    device const Vertex* vertices [[buffer(0)]], device const float* light [[buffer(1)]],
    constant FrameUniforms& U [[buffer(2)]], constant float4x4& sun_matrix [[buffer(3)]]) {
    SkylineOut out;
    float4 packed = vertices[id].position;
    out.world = packed.xyz;
    out.normal = vertices[id].normal.xyz;
    out.material = uint(vertices[id].normal.w);
    out.sky = light[id];
    out.seed = packed.w;
    uint bits = uint(packed.w);
    float3 root = float3(bits & 255, (bits >> 8) & 255, (bits >> 16) & 255) / 255.0;
    out.bounce = 2.0 * root * root;
    out.eye = camera_position(U.view_proj);
    // Step off the surface by more than the shadow filter's radius, or
    // slanted walls shadow themselves in stripes.
    float4 lit = sun_matrix * float4(out.world + out.normal * 0.06, 1);
    out.sun_uvz = float3(lit.xy * float2(0.5, -0.5) + 0.5, lit.z);
    // Remove camera translation for the sky and pin it behind every building.
    bool sky = out.material == SKYBOX;
    out.position = U.view_proj * float4(out.world, sky ? 0.0 : 1.0);
    if (sky) out.position.z = out.position.w * 0.99999;
    return out;
}

// Only the rooftop casts baked shadows; scenery is pushed out of view.
vertex float4 sun_vertex(uint id [[vertex_id]], device const Vertex* vertices [[buffer(0)]],
    constant float4x4& sun_matrix [[buffer(3)]]) {
    if (vertices[id].normal.w >= 5.0) return float4(2, 2, 2, 1);
    return sun_matrix * float4(vertices[id].position.xyz, 1);
}

static float hash(float2 p) {
    float3 q = fract(float3(p.xyx) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

static float noise(float2 p) {
    float2 cell = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash(cell), hash(cell + float2(1, 0)), f.x),
               mix(hash(cell + float2(0, 1)), hash(cell + 1.0), f.x), f.y);
}

// Repeating bars, averaged over the pixel so they fade instead of shimmer.
static float bars(float x, float duty, float width) {
    width = max(width, 1e-4);
    float2 edge = float2(x - 0.5 * width, x + 0.5 * width);
    float2 area = floor(edge) * duty + min(fract(edge), duty);
    return saturate((area.y - area.x) / width);
}

static float3 sky_color(float3 ray, float3 sun) {
    float up = max(ray.z, 0.0);
    float3 color = mix(HORIZON, float3(0.055, 0.25, 0.62), 1.0 - exp(-2.6 * up));
    float toward = saturate(dot(ray, sun));
    color += float3(1.0, 0.80, 0.52) * (0.10 * pow(toward, 5.0) + 0.30 * pow(toward, 48.0));
    return mix(color, HORIZON * 0.86, saturate(-ray.z * 3.0));
}

static float clouds(float3 ray) {
    if (ray.z < 0.04) return 0;
    float2 p = ray.xy / (ray.z + 0.12) * float2(1.0, 1.5);
    float shape = 0.55 * noise(p) + 0.29 * noise(p * 2.3 + 7.0) + 0.16 * noise(p * 5.1 + 3.0);
    return smoothstep(0.52, 0.90, shape) * smoothstep(0.06, 0.40, ray.z);
}

// Compressing each channel alone turns bright orange yellow. Mostly scale by
// the brightest channel instead, so team colours keep their hue.
static float3 expose(float3 light) {
    float peak = max(max(light.r, light.g), max(light.b, 1e-4));
    float3 scaled = light * ((1.0 - exp(-1.25 * peak)) / peak);
    return mix(1.0 - exp(-1.25 * light), scaled, 0.8);
}

static float3 haze(float3 color, float3 ray, float3 sun, float amount) {
    float3 air = HORIZON + float3(0.22, 0.13, 0.02) * pow(saturate(dot(ray, sun)), 6.0);
    return mix(color, air, amount);
}

static float sunlight(depth2d<float> map, float3 uvz) {
    constexpr sampler near(filter::linear, address::clamp_to_edge, compare_func::less_equal);
    float texel = 1.0 / float(map.get_width());
    float total = 0;
    // Each sample already blends 2x2 texels, so four of them soften an edge
    // almost as far as a 3x3 grid does, for less than half the reads.
    for (int corner = 0; corner < 4; corner++)
        total += map.sample_compare(near, uvz.xy + (float2(corner & 1, corner >> 1) - 0.5) * 1.5 * texel, uvz.z);
    return total / 4.0;
}

static float3 city(SkylineOut in, float3 normal, float3 ray, float3 sun, float distance) {
    float3 stone = mix(float3(0.80, 0.82, 0.84), float3(0.62, 0.68, 0.76), hash(float2(in.seed, 3)));
    if (hash(float2(in.seed, 9)) > 0.86) stone = float3(0.74, 0.40, 0.28);
    float3 light = SUN * saturate(dot(normal, sun)) + SKY * (0.75 + 0.25 * normal.z);
    float3 color = expose(stone * light);
    if (in.material == FACADE) {
        // Every tower draws its own window rhythm from its number.
        float along = dot(in.world.xy, float2(-normal.y, normal.x));
        float bay = mix(1.6, 4.2, hash(float2(in.seed, 1)));
        float2 cell = float2(along / bay, in.world.z / 3.4);
        float2 width = fwidth(cell);
        float glass = bars(cell.x, mix(0.62, 0.94, hash(float2(in.seed, 5))), width.x)
                    * bars(cell.y, mix(0.50, 0.80, hash(float2(in.seed, 7))), width.y);
        float3 bounced = reflect(ray, normal);
        float3 mirror = sky_color(bounced, sun) * float3(0.30, 0.40, 0.50);
        // Blinds and lights differ from room to room, up close.
        float room = mix(0.82 + 0.36 * hash(floor(cell) + in.seed), 1.0, saturate(2.5 * max(width.x, width.y)));
        color = mix(color, mirror * room, glass);
    }
    return haze(color, ray, sun, 1.0 - exp(-0.0055 * distance));
}

// Paving slabs, and the red chevrons that point runners at each ramp.
static float3 paving(float3 world) {
    float2 cell = world.xy / 2.0;
    float2 width = fwidth(cell);
    float joint = max(bars(cell.x, 0.008, width.x), bars(cell.y, 0.008, width.y));
    float fade = saturate(1.0 - 2.0 * max(width.x, width.y));
    float3 color = PAVING * (1.0 + 0.09 * (hash(floor(cell)) - 0.5) * fade) * (1.0 - 0.45 * joint);
    float across = abs(abs(world.x) - 12.5);
    float pixel = max(fwidth(world.x) + fwidth(world.y), 1e-4);
    float lane = saturate((0.9 - across) / pixel) * saturate((world.y + 9.4) / pixel) * saturate((-5.0 - world.y) / pixel);
    float chevron = bars((world.y + across) * 1.1, 0.42, 1.1 * pixel);
    return mix(color, MATERIAL_ALBEDO[1], lane * chevron);
}

// Shadow gaps between cast panels, on flat walls only.
static float panels(float3 world, float3 normal) {
    if (max(abs(normal.x), abs(normal.y)) < 0.999) return 1;
    float2 cell = float2(dot(world.xy, float2(-normal.y, normal.x)) / 2.5, world.z / 1.3);
    float2 width = fwidth(cell);
    float joint = max(bars(cell.x, 0.007, width.x), bars(cell.y, 0.013, width.y));
    float fade = saturate(1.0 - 2.0 * max(width.x, width.y));
    return (1.0 - 0.38 * joint) * (1.0 + 0.05 * (hash(floor(cell) + 11.0) - 0.5) * fade);
}

fragment float4 opaque_fragment(SkylineOut in [[stage_in]], constant FrameUniforms& U [[buffer(2)]],
    depth2d<float> sun_map [[texture(0)]]) {
    float3 sun = -U.sun_dir.xyz;
    if (in.material == SKYBOX) {
        float3 ray = normalize(in.world);
        float3 color = sky_color(ray, sun);
        color = mix(color, float3(0.97, 0.98, 1.0), 0.45 * clouds(ray));
        color += float3(1.0, 0.92, 0.75) * smoothstep(0.9992, 0.9996, dot(ray, sun));
        return float4(color, 1);
    }
    if (in.material == GLOW) return float4(1.0, 0.93, 0.80, 1);

    float3 ray = in.world - in.eye;
    float distance = length(ray);
    ray /= distance;
    float3 normal = normalize(in.normal);
    if (in.material >= FACADE) return float4(city(in, normal, ray, sun, distance), 1);

    float3 tint = MATERIAL_ALBEDO[min(in.material, 3u)];
    if (in.material == 0) tint = PLAIN * panels(in.world, normal);
    if (in.material == ROOF) tint = paving(in.world);
    float direct = saturate(dot(normal, sun));
    if (direct > 0) direct *= sunlight(sun_map, in.sun_uvz);
    float3 color = expose(tint * (SUN * direct + SKY * in.sky + in.bounce));
    // Smooth concrete picks up the sky at a glancing angle.
    float glance = pow(1.0 - saturate(-dot(ray, normal)), 5.0);
    color = mix(color, sky_color(reflect(ray, normal), sun), 0.38 * glance * in.sky);
    return float4(haze(color, ray, sun, 1.0 - exp(-0.0035 * distance)), 1);
}
