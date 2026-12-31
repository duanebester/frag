
// The hog field: one draw for everything solid, the hills and the sky, and an
// instanced one for the wheat. `harvest.metal` comes first. The track and the
// clearing come from `hog_field.zig`, which also keeps the wheat out of them.
// The lanes differ from level to level and come with the mesh.

// In the order of `Paint` in `hog_field.zig`.
constant uint GROUND = 0, HILLS = 10, SKYBOX = 13;
// One row for each land.
constant uint PAINTS[3][13] = {
    { 0, 0x1f6b66, 0x2d827a, 0x5b3a35, 0xc8371f, 0x27434a, 0xfdeecb, 0xfadb76, 0x9a6040, 0xf07c1e, 0x4a9a92, 0x9a8fb4, 0xf0a08e },
    { 0, 0x47694a, 0x71904f, 0x6d5b52, 0x3c7088, 0x573a36, 0xf2e8d0, 0x86664a, 0x9b7650, 0xb9582c, 0x5d8f86, 0x8fa5b5, 0xd0b7b6 },
    { 0, 0x24504f, 0x35695f, 0x4f3a3c, 0x93452f, 0x3f4658, 0xf1f6fa, 0x78809a, 0xb07a4d, 0xf27a2a, 0x6d8aa6, 0x8398ba, 0xa3aed0 },
};
constant uint LEAF_LIGHT = 2, ROOF = 5, STONE = 7;
constant uint GRASS_ROOT = 0x87746d, GRASS_EAR = 0xd8c3a2;
constant uint SNOW = 0xf1f6fa, DRIFT = 0xdde8f2, RUT = 0xaab8cc;
constant uint REED_ROOT = 0x4d6b3f, REED_EAR = 0xb7c269, CATTAIL = 0x7b4a2f;
constant uint WATER = 0x74bdbb, RIPPLE = 0x62aaad, MUD = 0x8d7355, PLANK = 0xb98f62;
constant uint CROP_ROOT = 0xdc8a24, CROP_EAR = 0xf6bd45;
constant uint MOWN_PALE = 0xf4d28c, MOWN_DARK = 0xebc071, DIRT = 0xd99a5b;
constant uint SUN_DISC = 0xfff6dc, MOON = 0xe9eefc;

struct FieldOut {
    float4 position [[position]];
    float3 world;
    float3 sun_uvz;
    float depth;
    float3 normal [[flat]];
    uint paint [[flat]];
    // The middle, half the width and the turn of each lane.
    float3 lane_near [[flat]];
    float3 lane_middle [[flat]];
    float3 lane_far [[flat]];
    // Which land this is (`Land` in `plan.zig`), and how its lanes wind.
    float3 land [[flat]];
};

// The hills and the sky are pushed out of view. Trees outside the map still
// shade it, so whatever is nearer to the sun than the map is laid flat on the
// near side instead of being cut off.
vertex float4 sun_vertex(uint id [[vertex_id]], device const Vertex* vertices [[buffer(0)]],
    constant float4x4& sun_matrix [[buffer(3)]]) {
    if (vertices[id].normal.w >= float(HILLS)) return float4(2, 2, 2, 1);
    float4 place = sun_matrix * float4(vertices[id].position.xyz, 1);
    place.z = max(place.z, 0.0);
    return place;
}

static float pick(float2 cell) { return fract(sin(dot(cell, float2(12.9898, 78.233))) * 43758.5453); }

// One star at most in each cell of a grid whose rows get shorter toward the
// top, so that they are no closer together there.
static float stars(float3 ray, float night) {
    float row = floor(asin(clamp(ray.z, -1.0, 1.0)) * 24.0);
    float around = floor(2.0 * M_PI_F * 24.0 * cos((row + 0.5) / 24.0)) + 1.0;
    float turn = (atan2(ray.y, ray.x) / (2.0 * M_PI_F) + 0.5) * around;
    float2 cell = float2(floor(turn), row);
    float luck = pick(cell);
    if (luck > 0.34 || ray.z < 0.0) return 0.0;
    float up = (row + 0.25 + 0.5 * pick(cell + 7.0)) / 24.0;
    float side = ((cell.x + 0.25 + 0.5 * pick(cell + 3.0)) / around - 0.5) * 2.0 * M_PI_F;
    float away = length(ray - float3(cos(side) * cos(up), sin(side) * cos(up), sin(up)));
    // Never less than a pixel wide, or they flicker as the view turns.
    float pixel = length(fwidth(ray));
    float size = max(0.0011 + 0.0060 * luck * luck, 0.6 * pixel);
    return saturate((size - away) / pixel + 0.5) * smoothstep(0.5 + luck, 0.65 + luck, night);
}

// A sky before dusk. Blue mixed with orange is mud, so the afternoon, when the
// second level starts, has colors of its own.
static float3 before_dusk(float3 day, float3 afternoon, float3 dusk, float night) {
    float early = saturate(-night) * 3.0;
    return early < 1.0 ? mix(dusk, afternoon, early) : mix(afternoon, day, (early - 1.0) * 0.5);
}

// Bands instead of a gradient, a flat sun or moon, and clouds cut from paper.
static float3 field_sky(float3 ray, float3 to_sun, float night, float2 air) {
    float up = saturate(ray.z * 1.9);
    float3 low = through(ink(0xdff1ee), ink(0xfbdcae), ink(0xf09a90), ink(0x2d3b6b), night);
    float3 high = through(ink(0x63b4cf), ink(0xf3a65a), ink(0x6c4f90), ink(0x0a1130), night);
    if (night < 0.0) {
        low = before_dusk(ink(0xdff1ee), ink(0xfdebc8), ink(0xfbdcae), night);
        high = before_dusk(ink(0x63b4cf), ink(0x8fc3cf), ink(0xf3a65a), night);
    }
    float3 color = mix(low, high, floor(pow(up, 0.8) * 7.0 + 0.5) / 7.0);
    color = mix(color, ink(MOON), stars(ray, night) * (1.0 - air.x));
    // The sun sinks. The moon comes out where the light has been from all along.
    float3 to_disc = night < 0.5 ? normalize(to_sun - float3(0, 0, 1.6 * max(night, 0.0))) : to_sun;
    float there = (1.0 - air.x) * (night < 0.5 ? 1.0 : smoothstep(0.55, 0.75, night));
    float size = night < 0.5 ? 0.07 : 0.045;
    float turn = acos(clamp(dot(ray, to_disc), -1.0, 1.0));
    float3 disc = ink(night < 0.5 ? SUN_DISC : MOON);
    color = mix(color, disc, 0.28 * there * edge(size * 1.8 - turn));
    color = mix(color, disc, there * edge(size - turn));
    // An overcast sky is all one cloud, with darker ones cut out before it.
    float3 haze = haze_ink(night, air.x);
    color = mix(color, haze * (1.0 - 0.16 * floor(up * 4.0 + 0.5) / 4.0), air.x);
    float3 cloud = mix(through(ink(0xffffff), ink(0xfdeecb), ink(0xf9b9ac), ink(0x35457a), night), haze * 0.80, air.x);
    float2 place = float2(atan2(ray.x, ray.y) * 3.2, ray.z * 8.0);
    for (int i = 0; i < 9; i++) {
        float f = float(i);
        float2 off = place - float2(fmod(f * 2.33 + 0.55, 20.1) - 10.05, 2.0 + 1.5 * fract(f * 0.618));
        off.x -= 20.1 * floor(off.x / 20.1 + 0.5);
        float size = 0.55 + 0.5 * fract(f * 0.37);
        float away = 1e3;
        for (int j = 0; j < 3; j++) {
            float g = float(j);
            float2 puff = off - float2((g - 1.0) * 0.55 * size + 0.1, 0.2 * g * (2.0 - g) * size);
            away = min(away, length(float2(max(abs(puff.x) - 0.5 * size, 0.0), puff.y)) - (0.17 + 0.06 * g) * size);
        }
        away = max(away, -(off.y + 0.1 * size)); // Flat undersides.
        // Behind the viewer the angle jumps, which would draw a line.
        if (fwidth(away) < 0.3) color = mix(color, cloud, edge(-away));
    }
    // Mist lies on the ground, and is thinner overhead.
    return mix(color, haze, air.y * (1.0 - 0.4 * up));
}

// `sun_map.zig` makes a sky image for looks that reflect it. This one draws
// its sky directly, because an image would blur the edges in the scope.
vertex float4 sky_vertex(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
}

fragment half4 sky_fragment() { return half4(0); }

vertex FieldOut opaque_vertex(uint id [[vertex_id]], device const Vertex* vertices [[buffer(0)]],
    device const packed_float3* lanes [[buffer(1)]],
    constant FrameUniforms& U [[buffer(2)]], constant float4x4& sun_matrix [[buffer(3)]]) {
    FieldOut out;
    out.lane_near = lanes[0];
    out.lane_middle = lanes[1];
    out.lane_far = lanes[2];
    out.land = lanes[3];
    out.world = vertices[id].position.xyz;
    out.normal = vertices[id].normal.xyz;
    out.paint = uint(vertices[id].normal.w);
    out.sun_uvz = sun_place(sun_matrix, out.world, out.normal);
    // Remove camera translation for the sky and pin it behind the hills.
    bool sky = out.paint == SKYBOX;
    out.position = U.view_proj * float4(out.world, sky ? 0.0 : 1.0);
    if (sky) out.position.z = out.position.w * 0.99999;
    out.depth = sky ? 0.0 : out.position.w;
    return out;
}

// Whether `p` is in a lane, at least `rim` from its side.
static float mown(float2 p, float3 lane, float3 land, float rim) {
    return edge(lane.y - rim - abs(p.y - lane.x - land.y * sin(p.x * land.z + lane.z)));
}

static float in_lanes(float2 p, FieldOut in, float rim) {
    return max(mown(p, in.lane_near, in.land, rim), max(mown(p, in.lane_middle, in.land, rim), mown(p, in.lane_far, in.land, rim)));
}

// Creeks with muddy banks and flat ripples, and a boardwalk over them where
// the farm has its track.
static float3 marsh_ground(float2 p, FieldOut in) {
    float3 color = ink(REED_ROOT) * 0.80;
    float bank = max(edge(CLEARING.y - length(p - float2(0, CLEARING.x))), in_lanes(p, in, 0.0));
    color = mix(color, ink(MUD), bank);
    float ripple = edge(abs(fract((p.y + 0.5 * sin(p.x * 0.7)) / 1.7) - 0.5) * 1.7 - 0.55);
    color = mix(color, mix(ink(WATER), ink(RIPPLE), ripple), in_lanes(p, in, 0.55));
    float track = abs(p.x - 3.5 * sin(p.y * 0.05 + 0.6) + 2.0);
    float inside = edge(60.0 - abs(p.y - 20.0));
    // Far off the gaps between the planks are finer than a pixel.
    float gap = edge(abs(fract(p.y / 0.55) - 0.5) * 0.55 - 0.235) * saturate(1.5 - 6.0 * fwidth(p.y));
    return mix(color, ink(PLANK) * (1.0 - 0.35 * gap), edge(1.05 - track) * inside);
}

// Snow with flat drifts, and two ruts where a sled went. It lies between the
// grass as well, but thinner, so the lanes stay plain to see.
static float3 snow_ground(float2 p, FieldOut in) {
    float drift = edge(abs(fract((p.y + 0.6 * sin(p.x * 0.35) + 0.2 * p.x) / 3.6) - 0.5) * 3.6 - 1.1);
    float3 snow = mix(ink(SNOW), ink(DRIFT), drift);
    float grown = edge(50.0 - abs(p.x)) * edge(44.0 - abs(p.y - 30.0));
    float open = max(edge(CLEARING.y - length(p - float2(0, CLEARING.x))), in_lanes(p, in, 0.0));
    float3 color = mix(snow, mix(ink(GRASS_ROOT), ink(DRIFT), 0.35), grown * (1.0 - open));
    float track = abs(p.x - 3.5 * sin(p.y * 0.05 + 0.6) + 2.0);
    float inside = edge(60.0 - abs(p.y - 20.0));
    color = mix(color, ink(SNOW), edge(TRACK_HALF - track) * inside);
    return mix(color, ink(RUT), edge(0.22 - abs(track - 0.75)) * inside);
}

// Mown stripes in the lanes, two ruts along the track, and bare earth in the
// color of roots under the wheat.
static float3 ground(float2 p, FieldOut in) {
    if (in.land.x > 1.5) return snow_ground(p, in);
    if (in.land.x > 0.5) return marsh_ground(p, in);
    float stripe = edge(abs(fract((p.y + 0.12 * p.x) / 3.0) - 0.5) * 3.0 - 0.75);
    float3 stubble = mix(ink(MOWN_PALE), ink(MOWN_DARK), stripe);
    float open = edge(CLEARING.y - length(p - float2(0, CLEARING.x)));
    open = max(open, in_lanes(p, in, 0.0));
    float3 color = mix(ink(CROP_ROOT) * 0.86, stubble, open);
    float track = abs(p.x - 3.5 * sin(p.y * 0.05 + 0.6) + 2.0);
    // Past the hedge there is no track.
    float inside = edge(60.0 - abs(p.y - 20.0));
    color = mix(color, ink(MOWN_PALE), edge(TRACK_HALF - track) * inside);
    return mix(color, ink(DIRT), edge(0.34 - abs(track - 0.85)) * inside);
}

// The color of whatever is not ground. In the snow it lies on every facet of
// leaves, roofs and boulders that faces up enough, and on the mountains above
// a jagged line.
static float3 painted(FieldOut in) {
    float3 color = ink(PAINTS[uint(in.land.x)][in.paint]);
    if (in.land.x < 1.5) return color;
    if (in.paint >= HILLS) {
        float around = atan2(in.world.y - 30.0, in.world.x) * 20.0;
        float line = 5.0 + 4.0 * float(in.paint - HILLS) + 3.0 * abs(fract(around) - 0.5) + 1.6 * abs(fract(around * 2.3) - 0.5);
        return mix(color, ink(in.paint == HILLS ? DRIFT : SNOW), edge(in.world.z - line));
    }
    bool holds = in.paint <= LEAF_LIGHT || in.paint == ROOF || in.paint == STONE;
    return holds && in.normal.z > 0.5 ? ink(SNOW) : color;
}

fragment Surface opaque_fragment(FieldOut in [[stage_in]], constant FrameUniforms& U [[buffer(2)]],
    depth2d<float> sun_map [[texture(0)]], depth2d<float> figures [[texture(2)]], constant uint* near [[buffer(6)]]) {
    float3 to_sun = -U.sun_dir.xyz;
    float night = U.sun_dir.w;
    if (in.paint == SKYBOX) return { float4(to_light(field_sky(normalize(in.world), to_sun, night, U.air.xy)), 1), in.depth };
    // The hills are outside the shadow map.
    float sun = beam(night, in.paint >= HILLS ? 1.0 : sunlight(sun_map, figures, near, in.sun_uvz), U.air.x);
    float3 color;
    if (in.paint == GROUND) {
        // Level ground is always fully lit. By its angle it would be grey.
        color = ground(in.world.xy, in) * mix(SHADE_INK * 1.03, float3(1.0), 0.90 * sun);
    } else {
        color = print(painted(in), in.normal, to_sun, sun);
    }
    float3 eye = camera_position(U.view_proj);
    float lamp = lamplight(in.world, eye, U.view_proj, U.ground.w);
    return { float4(to_light(hazed(color, distance(in.world, eye), night, lamp, U.air.xy)), 1), in.depth };
}

// Mirrors `Tuft` in `hog_field.zig`.
struct Tuft {
    float2 place;
    float size;
    float turn;
};

struct CropOut {
    float4 position [[position]];
    float3 world;
    float rise; // 0 at the root, about 1 at the ear
    float3 sun_uvz [[flat]];
    float tone [[flat]];
    float land [[flat]];
};

// Six stalks lean out of each tuft, each one triangle. They need no mesh: a
// stalk's number says where it stands. `time_s` moves them in the wind.
vertex CropOut crop_vertex(uint id [[vertex_id]], uint which [[instance_id]],
    device const Tuft* tufts [[buffer(0)]], device const packed_float3* lanes [[buffer(1)]], constant FrameUniforms& U [[buffer(2)]],
    constant float4x4& sun_matrix [[buffer(3)]], constant float& time_s [[buffer(4)]]) {
    Tuft tuft = tufts[which];
    uint stalk = id / 3, corner = id % 3;
    float angle = float(stalk) * 1.05 + tuft.turn;
    float2 out_way = float2(cos(angle), sin(angle));
    float spread = 0.10 + 0.09 * float(stalk % 3);
    float3 p = float3(out_way * spread, 0);
    if (corner == 2) p = float3(out_way * spread * 1.9, 0.78 + 0.11 * float(stalk % 3));
    else p.xy += float2(-out_way.y, out_way.x) * (corner == 0 ? -0.05 : 0.05);
    p *= tuft.size;

    float wind = sin(time_s * 1.3 + tuft.place.x * 0.22 + tuft.place.y * 0.13) + 0.5 * sin(time_s * 2.7 + tuft.place.y * 0.5);
    p.xy += float2(0.075, 0.03) * wind * p.z * p.z;
    CropOut out;
    out.rise = p.z / tuft.size;
    out.tone = fract(tuft.turn * 7.13);
    out.land = float3(lanes[3]).x;
    out.world = p + float3(tuft.place, 0);
    // One reading for the whole tuft keeps each stalk a single flat shape.
    out.sun_uvz = sun_place(sun_matrix, float3(tuft.place, 0.7), float3(0));
    out.position = U.view_proj * float4(out.world, 1.0);
    return out;
}

// Three flat colors from root to ear. A negative depth keeps the ground's
// bullet holes off the wheat, as it does for whatever else moves.
fragment Surface crop_fragment(CropOut in [[stage_in]], constant FrameUniforms& U [[buffer(2)]],
    depth2d<float> sun_map [[texture(0)]], depth2d<float> figures [[texture(2)]], constant uint* near [[buffer(6)]]) {
    float band = floor(clamp(in.rise * 1.15 + in.tone * 0.5 - 0.12, 0.0, 0.99) * 3.0) / 2.0;
    float sun = beam(U.sun_dir.w, sunlight(sun_map, figures, near, in.sun_uvz), U.air.x);
    float3 plant = mix(ink(CROP_ROOT), ink(CROP_EAR), band);
    if (in.land > 1.5) plant = band > 0.9 && in.tone > 0.5 ? ink(SNOW) : mix(ink(GRASS_ROOT), ink(GRASS_EAR), band);
    else if (in.land > 0.5) plant = band > 0.9 && in.tone > 0.72 ? ink(CATTAIL) : mix(ink(REED_ROOT), ink(REED_EAR), band);
    float3 color = plant * mix(SHADE_INK, float3(1.0), 0.25 + 0.75 * sun);
    float3 eye = camera_position(U.view_proj);
    float lamp = lamplight(in.world, eye, U.view_proj, U.ground.w);
    return { float4(to_light(hazed(color, distance(in.world, eye), U.sun_dir.w, lamp, U.air.xy)), 1), -1.0 / in.position.w };
}
