
// Skyline: one draw for the rooftop, the city and the sky. Sky light and
// bounced sunlight are baked per vertex. Sun shadows and the sky come from
// two images drawn once at startup (`sun_map.zig`), because neither
// changes unless part of the map slides. Colour is `half`: Apple GPUs run it faster than `float`, and it
// is still far finer than the 8-bit display.

// Paired with SUN, SKY and ALBEDO in `geom/canvas.zig`.
constant half3 SUN = half3(1.95, 1.62, 1.22);
constant half3 SKY = half3(0.40, 0.56, 0.84);
constant half3 PLAIN = half3(0.84, 0.84, 0.82);
constant half3 PAVING = half3(0.62, 0.64, 0.66);
constant half3 HORIZON = half3(0.70, 0.83, 0.95);

constant uint ROOF = 4, FACADE = 5, TRIM = 6, SKYBOX = 7, GLOW = 8;

struct SkylineOut {
    float4 position [[position]];
    float3 world;
    half3 normal;
    half3 ambient; // sky light plus bounced sunlight
    half direct;   // sunlight before shadows
    float3 sun_uvz;
    half4 veil;
    float depth;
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

// Only the rooftop casts baked shadows; scenery is pushed out of view.
vertex float4 sun_vertex(uint id [[vertex_id]], device const Vertex* vertices [[buffer(0)]],
    constant float4x4& sun_matrix [[buffer(3)]], constant float4& motion [[buffer(5)]]) {
    if (vertices[id].normal.w >= 5.0) return float4(2, 2, 2, 1);
    return sun_matrix * float4(vertices[id].position.xyz + motion.xyz, 1);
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

static half3 sky_color(float3 ray, float3 sun) {
    float up = max(ray.z, 0.0);
    float3 color = mix(float3(HORIZON), float3(0.055, 0.25, 0.62), 1.0 - exp(-2.6 * up));
    float toward = saturate(dot(ray, sun));
    color += float3(1.0, 0.80, 0.52) * (0.10 * pow(toward, 5.0) + 0.30 * pow(toward, 48.0));
    return half3(mix(color, float3(HORIZON) * 0.86, saturate(-ray.z * 3.0)));
}

static float clouds(float3 ray) {
    if (ray.z < 0.04) return 0;
    float2 p = ray.xy / (ray.z + 0.12) * float2(1.0, 1.5);
    float shape = 0.55 * noise(p) + 0.29 * noise(p * 2.3 + 7.0) + 0.16 * noise(p * 5.1 + 3.0);
    return smoothstep(0.52, 0.90, shape) * smoothstep(0.06, 0.40, ray.z);
}

// The sky image is an octahedron unfolded onto a square with straight up in
// the middle. Its seams all lie below the horizon, where the sky is flat.
static float2 sky_uv(float3 ray) {
    float2 p = ray.xy / (abs(ray.x) + abs(ray.y) + abs(ray.z));
    if (ray.z < 0) p = (1.0 - abs(p.yx)) * select(float2(-1), float2(1), p >= 0);
    return p * 0.5 + 0.5;
}

struct SkyOut {
    float4 position [[position]];
    float2 p;
};

vertex SkyOut sky_vertex(uint id [[vertex_id]]) {
    SkyOut out;
    out.p = float2(id == 1 ? 3 : -1, id == 2 ? 3 : -1);
    out.position = float4(out.p.x, -out.p.y, 0, 1);
    return out;
}

// Alpha holds the clouds, so reflections can leave them out.
fragment half4 sky_fragment(SkyOut in [[stage_in]], constant float4& sun [[buffer(0)]]) {
    float3 ray = float3(in.p, 1.0 - abs(in.p.x) - abs(in.p.y));
    if (ray.z < 0) ray.xy = (1.0 - abs(ray.yx)) * select(float2(-1), float2(1), ray.xy >= 0);
    ray = normalize(ray);
    return half4(sky_color(ray, sun.xyz), half(0.45 * clouds(ray)));
}

static half4 sky_read(texture2d<half> sky, float3 ray) {
    constexpr sampler smooth(filter::linear, address::clamp_to_edge);
    return sky.sample(smooth, sky_uv(ray), level(0));
}

// Compressing each channel alone turns bright yellow pale. Mostly scale by
// the brightest channel instead, so team colours keep their hue.
static half3 expose(half3 light) {
    half peak = max(max(light.r, light.g), max(light.b, 1e-3h));
    // One exponential per channel plus one for the peak, in a single vector.
    half4 lit = 1.0h - exp2(-1.8034h * half4(light, peak));
    return mix(lit.rgb, light * (lit.a / peak), 0.8h);
}

// Haze, and the sky that smooth concrete reflects at a glancing angle. Both
// change slowly across a surface and the roof has a vertex every 0.4 m, so
// they are worked out here and each pixel only does `color * a + rgb`.
static half4 veil(SkylineOut out, float3 normal, float open, float3 eye, float3 sun, texture2d<half> sky_image) {
    if (out.material >= SKYBOX) return half4(0, 0, 0, 1);
    float3 ray = out.world - eye;
    float distance = length(ray);
    ray /= max(distance, 1e-4);
    bool roof = out.material < FACADE;
    half clear = half(exp2((roof ? -0.00505 : -0.00793) * distance));
    half toward = half(saturate(dot(ray, sun)));
    toward *= toward * toward;
    half3 air = HORIZON + half3(0.22, 0.13, 0.02) * (toward * toward);
    if (!roof) return half4(air * (1.0h - clear), clear);
    half away = half(1.0 - saturate(-dot(ray, normal)));
    half square = away * away;
    half gloss = 0.38h * square * square * away * half(open);
    half3 mirror = sky_read(sky_image, reflect(ray, normal)).rgb;
    return half4(mirror * (gloss * clear) + air * (1.0h - clear), (1.0h - gloss) * clear);
}

static half3 bounce(float packed) {
    uint bits = uint(packed);
    float3 root = float3(bits & 255, (bits >> 8) & 255, (bits >> 16) & 255) / 255.0;
    return half3(2.0 * root * root);
}

// `motion` slides the piece being drawn by xyz. Its w says how far the map is
// through a move, which blends the light baked for either end.
vertex SkylineOut opaque_vertex(uint id [[vertex_id]],
    device const Vertex* vertices [[buffer(0)]], device const packed_float2* light [[buffer(1)]],
    constant FrameUniforms& U [[buffer(2)]], constant float4x4& sun_matrix [[buffer(3)]],
    device const packed_float2* moved [[buffer(4)]], constant float4& motion [[buffer(5)]],
    texture2d<half> sky_image [[texture(1)]]) {
    SkylineOut out;
    float4 packed = vertices[id].position;
    out.world = packed.xyz + motion.xyz;
    float3 normal = vertices[id].normal.xyz;
    out.normal = half3(normal);
    out.material = uint(vertices[id].normal.w);
    out.seed = packed.w;
    float2 here = light[id];
    float open = here.x;
    half3 bounced = bounce(here.y);
    if (motion.w > 0) {
        // A face buried at one end has no light there. It only shows once it
        // is out, so it takes the light of the other end all the way.
        float2 there = moved[id];
        float along = here.x + here.y == 0 ? 1 : there.x + there.y == 0 ? 0 : motion.w;
        open = mix(open, there.x, along);
        bounced = mix(bounced, bounce(there.y), half(along));
    }
    out.ambient = SKY * half(open) + bounced;
    out.direct = half(dot(normal, -U.sun_dir.xyz));
    // Step off the surface by more than the shadow filter's radius, or
    // slanted walls shadow themselves in stripes.
    float4 lit = sun_matrix * float4(out.world + normal * 0.06, 1);
    out.sun_uvz = float3(lit.xy * float2(0.5, -0.5) + 0.5, lit.z);
    out.veil = veil(out, normal, open, camera_position(U.view_proj), -U.sun_dir.xyz, sky_image);
    // Remove camera translation for the sky and pin it behind every building.
    bool sky = out.material == SKYBOX;
    out.position = U.view_proj * float4(out.world, sky ? 0.0 : 1.0);
    if (sky) out.position.z = out.position.w * 0.99999;
    out.depth = sky ? 0.0 : out.position.w;
    return out;
}

static half sunlight(depth2d<float> map, float3 uvz) {
    constexpr sampler near(filter::linear, address::clamp_to_edge, compare_func::less_equal);
    float texel = 1.0 / float(map.get_width());
    float total = 0;
    // Each sample already blends 2x2 texels, so four of them soften an edge
    // almost as far as a 3x3 grid does, for less than half the reads.
    for (int corner = 0; corner < 4; corner++)
        total += map.sample_compare(near, uvz.xy + (float2(corner & 1, corner >> 1) - 0.5) * 1.5 * texel, uvz.z);
    return half(total * 0.25);
}

static half3 city(SkylineOut in, float3 normal, float3 sun, float3 eye, texture2d<half> sky) {
    half3 stone = mix(half3(0.80, 0.82, 0.84), half3(0.62, 0.68, 0.76), half(hash(float2(in.seed, 3))));
    if (hash(float2(in.seed, 9)) > 0.86) stone = half3(0.74, 0.40, 0.28);
    half3 light = SUN * half(saturate(dot(normal, sun))) + SKY * half(0.75 + 0.25 * normal.z);
    half3 color = expose(stone * light);
    if (in.material == FACADE) {
        // Every tower draws its own window rhythm from its number.
        float along = dot(in.world.xy, float2(-normal.y, normal.x));
        float bay = mix(1.6, 4.2, hash(float2(in.seed, 1)));
        float2 cell = float2(along / bay, in.world.z / 3.4);
        float2 width = fwidth(cell);
        float glass = bars(cell.x, mix(0.62, 0.94, hash(float2(in.seed, 5))), width.x)
                    * bars(cell.y, mix(0.50, 0.80, hash(float2(in.seed, 7))), width.y);
        half3 mirror = sky_read(sky, reflect(normalize(in.world - eye), normal)).rgb * half3(0.30, 0.40, 0.50);
        // Blinds and lights differ from room to room, up close.
        float room = mix(0.82 + 0.36 * hash(floor(cell) + in.seed), 1.0, saturate(2.5 * max(width.x, width.y)));
        color = mix(color, mirror * half(room), half(glass));
    }
    return color * in.veil.a + in.veil.rgb;
}

// Paving slabs, and the yellow chevrons that point runners at each ramp.
static half3 paving(float3 world) {
    float2 cell = world.xy / 2.0;
    float2 width = fwidth(cell);
    float joint = max(bars(cell.x, 0.008, width.x), bars(cell.y, 0.008, width.y));
    half3 color = PAVING * half(1.0 - 0.45 * joint);
    float across = abs(abs(world.x) - 12.5);
    // Only Skyline has them, on two short lanes. Set by `engine.zig`.
    if (!RAMP_MARKS || across > 1.0 || world.y > -4.9 || world.y < -9.5) return color;
    float pixel = max(2.0 * (width.x + width.y), 1e-4);
    float lane = saturate((0.9 - across) / pixel) * saturate((world.y + 9.4) / pixel) * saturate((-5.0 - world.y) / pixel);
    float chevron = bars((world.y + across) * 1.1, 0.42, 1.1 * pixel);
    return mix(color, half3(MATERIAL_ALBEDO[1]), half(lane * chevron));
}

// Shadow gaps between cast panels, on flat walls only.
static half panels(float3 world, float3 normal) {
    if (max(abs(normal.x), abs(normal.y)) < 0.999) return 1;
    float2 cell = float2(dot(world.xy, float2(-normal.y, normal.x)) / 2.5, world.z / 1.3);
    float2 width = fwidth(cell);
    float joint = max(bars(cell.x, 0.007, width.x), bars(cell.y, 0.013, width.y));
    return half(1.0 - 0.38 * joint);
}

static half4 shade(SkylineOut in, constant FrameUniforms& U, depth2d<float> sun_map, texture2d<half> sky) {
    float3 sun = -U.sun_dir.xyz;
    if (in.material == SKYBOX) {
        float3 ray = normalize(in.world);
        half4 read = sky_read(sky, ray);
        half3 color = mix(read.rgb, half3(0.97, 0.98, 1.0), read.a);
        // The disc is too sharp for the image, so it is drawn here.
        color += half3(1.0, 0.92, 0.75) * half(smoothstep(0.9992, 0.9996, dot(ray, sun)));
        return half4(color, 1);
    }
    if (in.material == GLOW) return half4(1.0, 0.93, 0.80, 1);

    float3 normal = normalize(float3(in.normal));
    if (in.material >= FACADE) return half4(city(in, normal, sun, camera_position(U.view_proj), sky), 1);

    half3 tint = half3(MATERIAL_ALBEDO[min(in.material, 3u)]);
    if (in.material == 0) tint = PLAIN * panels(in.world, normal);
    if (in.material == ROOF) tint = paving(in.world);
    half direct = saturate(in.direct);
    if (direct > 0) direct *= sunlight(sun_map, in.sun_uvz);
    half3 color = expose(tint * (SUN * direct + in.ambient));
    return half4(color * in.veil.a + in.veil.rgb, 1);
}

fragment Surface opaque_fragment(SkylineOut in [[stage_in]], constant FrameUniforms& U [[buffer(2)]],
    depth2d<float> sun_map [[texture(0)]], texture2d<half> sky [[texture(1)]]) {
    return { float4(shade(in, U, sun_map, sky)), in.depth };
}
