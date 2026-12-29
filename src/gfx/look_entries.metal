
// The entry points around a look file's functions. They alone decide where a
// pixel is and how far away, so a look can color things but not hide them.
//
// `DAY` is the usual color, or black for a look that never reads it. Metal
// does not leave the work out by itself, and it cost Tron half as much again.

#if READS_DAY
#define DAY(color) (color)
#else
#define DAY(color) 0
#endif

#if LOOK_LAYER == LOOK_MAP
fragment Surface look_map_fragment(SkylineOut in [[stage_in]], constant FrameUniforms& U [[buffer(2)]],
    depth2d<float> sun_map [[texture(0)]], texture2d<half> sky [[texture(1)]], depth2d<float> figures [[texture(2)]],
    constant uint* near [[buffer(6)]]) {
    if (in.material == SKYBOX) {
#if PAINTS_SKY
        float3 ray = normalize(in.world);
        look::SkyPoint point = { ray, -U.sun_dir.xyz, float(sky_read(sky, ray).a), DAY(float3(shade(in, U, 0, sky).rgb)) };
        return { float4(look::paint_sky(point), 1), in.depth };
#else
        return { float4(shade(in, U, 0, sky)), in.depth };
#endif
    }
    bool city = in.material == FACADE || in.material == TRIM;
    half direct = direct_sun(in, sun_map, figures, near);
    look::MapPoint point;
    point.world = in.world;
    point.normal = normalize(float3(in.normal));
    point.view = normalize(in.world - camera_position(U.view_proj));
    point.distance = in.depth;
    point.sun = city ? saturate(dot(point.normal, -U.sun_dir.xyz)) : float(direct);
    point.ambient = float3(in.ambient);
    point.material = in.material;
    point.seed = in.seed;
    point.day = DAY(float3(shade(in, U, direct, sky).rgb));
    point.to_sun = -U.sun_dir.xyz;
    point.arrow = in.material == ROOF ? float(ramp_marks(in.world, fwidth(in.world.xy * 0.5))) : 0.0;
    point.rest = in.rest;
#if PAINTS_CITY
    if (city) return { float4(look::paint_city(point), 1), in.depth };
#endif
#if PAINTS_MAP
    if (!city) return { float4(look::paint_map(point), 1), in.depth };
#endif
    return { float4(shade(in, U, direct, sky)), in.depth };
}

#elif LOOK_LAYER == LOOK_PLAYER
fragment Surface look_player_fragment(VsPeerOut in [[stage_in]], constant PeerUniforms& U [[buffer(2)]]
#if OUTDOORS
    , depth2d<float> level [[texture(0)]], depth2d<float> figures [[texture(2)]], constant uint* near [[buffer(6)]]
#endif
    )
{
    look::PlayerPoint point;
    point.world = in.world;
    point.normal = normalize(in.normal);
    point.view = normalize(in.world - U.eye.xyz);
    point.to_sun = -U.sun_dir.xyz;
    point.edge = 1.0 - saturate(-dot(point.normal, point.view));
    point.sun = saturate(dot(point.normal, -U.sun_dir.xyz));
#if OUTDOORS
    if (point.sun > 0.0) point.sun *= sunlight(level, figures, near, in.sun_uvz);
#endif
    point.tint = in.tint;
    point.glow = in.glow;
    point.hit = in.flash;
    point.shielded = in.shielded > 0.5;
    point.day = DAY(light_figure(in, U, point.sun));
    return { float4(look::paint_player(point), 1.0), -1.0 / in.position.w };
}

#elif LOOK_LAYER == LOOK_GUN
fragment Surface look_gun_fragment(VsRifleOut in [[stage_in]], constant ViewmodelUniforms& U [[buffer(2)]]) {
    // Everyone needs to read their rounds, so the display stays as it is.
    if (in.glow > 1.0) return { float4(light_rifle(in, U), 1.0), -1.0 / in.position.w };
    float3 to_muzzle = U.muzzle.xyz - in.local;
    look::GunPoint point;
    point.local = in.local;
    point.normal = normalize(in.normal);
    point.view = normalize(in.local - U.eye.xyz);
    point.to_sun = -U.sun.xyz;
    point.open = U.muzzle.w;
    point.edge = 1.0 - saturate(-dot(point.normal, point.view));
    point.up = dot(point.normal, U.up.xyz);
    point.sun = U.muzzle.w * saturate(dot(point.normal, -U.sun.xyz));
    point.tint = in.tint;
    point.flash = in.glow > 0.0;
    point.to_muzzle = length(to_muzzle);
    point.shot = U.state.x * (0.35 + 0.65 * saturate(dot(point.normal, to_muzzle) / max(point.to_muzzle, 0.01)))
        * saturate(0.09 / (point.to_muzzle * point.to_muzzle + 0.04));
    point.day = DAY(light_rifle(in, U));
    return { float4(look::paint_gun(point), 1.0), -1.0 / in.position.w };
}

#elif LOOK_LAYER == LOOK_SMOKE
fragment SmokeOut look_smoke_fragment(VsFxOut in [[stage_in]]) {
    look::SmokePoint point;
    point.place = in.place.xy;
    point.heat = in.color.r;
    point.seed = in.color.g;
    point.opacity = in.color.a;
    point.height = in.color.b + in.ray.z - in.hole.z;
    point.day = DAY(puff_color(in));
    float4 color = look::paint_smoke(point);
    return smoke_out(color.rgb, saturate(color.a), in.depth);
}
#endif
