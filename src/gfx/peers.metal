
// Players and bots: one instanced draw of the plate figure in
// `geom/bot_proxy.zig`. Legs run, hits flare, and a killed figure flies
// apart here, so the CPU sends only 64 bytes per peer.
// `OUTDOORS` is 1 on maps with a sun map; `sunlight.metal` comes first there.
// `FIELD` is 1 on the hog field, where `harvest.metal` comes first as well and
// everyone but the hunter is a boar (`geom/hog.zig`).

#include <metal_stdlib>
using namespace metal;

struct Vertex {
    float4 position; // w = leg joint: 1 thigh, 2 shin, signed by side
    float4 normal;   // w = material
};

struct PeerInstance {
    float4 centre; // xyz = capsule centre, w = seconds since death, 0 alive
    float4 facing; // cos yaw, sin yaw, stride angle, stride size
    float4 color;  // rgb = team tint, a = hit flash
    float4 push;   // xyz = velocity a kill gives the pieces, w = 1 if shielded, or a boar's dip
};

struct PeerUniforms {
    float4x4 view_proj;
    float4 sun_dir; // xyz = unit direction from the sun, w = ambient floor
    float4 eye;
};

struct Surface {
    float4 color [[color(0)]];
    float depth [[color(1)]];
};

struct VsPeerOut {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float3 tint;
#if OUTDOORS
    float3 sun_uvz;
#endif
    float flash [[flat]];
    float shielded [[flat]];
    float glow [[flat]];
#if FIELD
    float heat [[flat]];
#endif
};

constant float GRAVITY = 14.0;

static float hash(float n) { return fract(sin(n) * 43758.5453); }

// Turn a point about a sideways axis at height `joint`. A positive angle
// swings what hangs below it forward.
static float3 swing(float3 p, float joint, float angle) {
    float c = cos(angle), s = sin(angle);
    float z = p.z - joint;
    return float3(c * p.x - s * z, p.y, s * p.x + c * z + joint);
}

static float3 stride(float3 p, float joint, float4 facing) {
    if (joint == 0.0) return p;
    float phase = facing.z + (joint > 0.0 ? 0.0 : M_PI_F);
    // The knee folds while its leg travels forward.
    if (abs(joint) > 1.5) p = swing(p, KNEE_Z, -0.9 * facing.w * saturate(cos(phase) + 0.2));
    return swing(p, HIP_Z, 0.42 * facing.w * sin(phase));
}

// A boar's materials start after the runner's.
constant float HOG_HIDE = 3.0, HOG_EYE = 7.0, HOG_HEAD_JOINT = 11.0;
// When each leg swings: front left, front right, rear left, rear right.
// Walking, opposite corners go together. Galloping, front and rear take turns.
constant float WALK[4] = { 0.0, M_PI_F, M_PI_F, 0.0 };
constant float GALLOP[4] = { 0.0, 0.6, 2.9, 3.5 };

// `swing`, about an axis that is not in the middle of the body.
static float3 hinge(float3 p, float2 pivot, float angle) {
    p.x -= pivot.x;
    p = swing(p, pivot.y, angle);
    p.x += pivot.x;
    return p;
}

// `push.w` is how far the head is turned down to graze.
static float3 gait(float3 p, float joint, PeerInstance peer) {
    float angle = peer.facing.z;
    float run = smoothstep(0.35, 0.75, peer.facing.w);
    if (joint == HOG_HEAD_JOINT) {
        p = hinge(p, HOG_NECK, -peer.push.w);
    } else if (joint > 0.0) {
        uint part = uint(joint) - 3, leg = part / 2;
        float2 hip = leg < 2 ? HOG_FRONT_HIP : HOG_REAR_HIP;
        float phase = angle + mix(WALK[leg], GALLOP[leg], run);
        float reach = 0.8 * sqrt(peer.facing.w);
        // The knee folds while its leg travels forward.
        if (part & 1) p = hinge(p, float2(hip.x, HOG_KNEE_Z), -1.3 * reach * max(cos(phase), 0.0));
        p = hinge(p, hip, reach * sin(phase));
    }
    // A gallop bounces and rocks.
    p.z += run * (0.06 * abs(sin(angle)) + 0.07 * sin(angle + 0.8) * p.x);
    return p;
}

// Where a point of the standing figure is while it moves.
static float3 limb(float3 p, Vertex v, PeerInstance peer) {
    return v.normal.w >= HOG_HIDE ? gait(p, v.position.w, peer) : stride(p, v.position.w, peer.facing);
}

static float3 spin(float3 p, float3 axis, float angle) {
    float c = cos(angle);
    return p * c + cross(axis, p) * sin(angle) + axis * dot(axis, p) * (1.0 - c);
}

#if FIELD
// Hide, bristle, snout, tusk, eye and hoof.
constant uint HOG_INKS[6] = { 0x34454f, 0xd9391e, 0xd98b84, 0xfff6e2, 0xffc83d, 0x1d1d22 };
// How warm each of them is to a thermal sight (`vision.metal`).
constant float HOG_HEAT[6] = { 0.72, 0.50, 0.95, 0.45, 1.00, 0.55 };
#endif

struct Flight { float3 offset; float turn; };

// A thrown piece: one arc to the floor, one low hop, a short slide.
static Flight fly(float3 velocity, float height, float time) {
    float land = (velocity.z + sqrt(velocity.z * velocity.z + 2.0 * GRAVITY * height)) / GRAVITY;
    float air = min(time, land);
    float after = max(time - land, 0.0);
    float slide = 0.35 * (1.0 - exp(-4.0 * after)) / 4.0;
    float hop = 0.3 * (GRAVITY * land - velocity.z);
    Flight out;
    out.offset = velocity * air + float3(velocity.xy * slide * 4.0 * 0.3, 0);
    out.offset.z += max(hop * after - 0.5 * GRAVITY * after * after, 0.0) - 0.5 * GRAVITY * air * air;
    out.turn = air + slide;
    return out;
}

struct Posed { float3 world; float3 normal; };

// Where a vertex is this frame: running, standing or flying off. The figure
// and its shadow both come from here, so they cannot part.
static Posed pose(uint vid, device const Vertex* vertices, PeerInstance peer) {
    Vertex v = vertices[vid];
    float3 p = limb(v.position.xyz, v, peer);
    float3 n = limb(v.position.xyz + v.normal.xyz, v, peer) - p;
    float2x2 yaw = float2x2(peer.facing.xy, float2(-peer.facing.y, peer.facing.x));
    p.xy = yaw * p.xy;
    n.xy = yaw * n.xy;

    float dead = peer.centre.w;
    if (dead > 0.0) {
        uint first = vid / PIECE_VERTS * PIECE_VERTS;
        float3 pivot = 0.5 * (vertices[first].position.xyz + vertices[first + 6].position.xyz);
        pivot = limb(pivot, v, peer);
        pivot.xy = yaw * pivot.xy;
        float seed = float(first) + 0.37 * peer.centre.x + 0.71 * peer.centre.y;
        float3 r = float3(hash(seed), hash(seed + 1.7), hash(seed + 4.3));
        float3 velocity = peer.push.xyz * (0.5 + r.x)
                        + float3(normalize(pivot.xy + (r.yz - 0.5) * 0.3) * (0.6 + 2.2 * r.y), 1.0 + 3.6 * r.z);
        Flight flight = fly(velocity, max(pivot.z + 0.86, 0.02), dead);
        float3 axis = normalize(r - 0.5 + float3(0.01, 0, 0));
        float turn = (6.0 + 12.0 * r.y) * flight.turn;
        float size = 1.0 - smoothstep(1.1, 1.6, dead);
        p = pivot + flight.offset + spin(p - pivot, axis, turn) * size;
        n = spin(n, axis, turn);
    }
    return { p + peer.centre.xyz, n };
}

vertex float4 peer_shadow_vertex(
    uint vid [[vertex_id]], uint iid [[instance_id]],
    device const Vertex* vertices [[buffer(0)]],
    device const PeerInstance* instances [[buffer(1)]],
    constant float4x4& sun_matrix [[buffer(3)]])
{
    return sun_matrix * float4(pose(vid, vertices, instances[iid]).world, 1.0);
}

vertex VsPeerOut peer_vertex(
    uint vid [[vertex_id]], uint iid [[instance_id]],
    device const Vertex* vertices [[buffer(0)]],
    device const PeerInstance* instances [[buffer(1)]],
    constant PeerUniforms& U [[buffer(2)]]
#if OUTDOORS
    , constant float4x4& sun_matrix [[buffer(3)]]
#endif
    )
{
    Vertex v = vertices[vid];
    PeerInstance peer = instances[iid];
    Posed posed = pose(vid, vertices, peer);
    float dead = peer.centre.w;
    VsPeerOut out;
    out.world = posed.world;
    out.position = U.view_proj * float4(out.world, 1.0);
    out.normal = posed.normal;
#if OUTDOORS
    out.sun_uvz = sun_place(sun_matrix, posed.world, normalize(posed.normal));
#endif
#if FIELD
    // The hunter is only drawn as a shadow, so what gets here is a boar.
    uint part = uint(max(v.normal.w - HOG_HIDE, 0.0));
    out.tint = ink(HOG_INKS[part]);
    out.heat = HOG_HEAT[part];
    out.glow = dead > 0.0 ? 0.9 * exp(-9.0 * dead) : v.normal.w == HOG_EYE ? 1.0 : 0.0;
#else
    // Charcoal suit, team-coloured armour, bright visor.
    bool visor = v.normal.w == 2.0;
    out.tint = v.normal.w == 0.0 ? float3(0.055, 0.06, 0.075) : peer.color.rgb;
    out.glow = visor ? 1.0 : 0.0;
    if (dead > 0.0) {
        // Pieces leave white-hot and cool through the team colour.
        out.glow = 0.9 * exp(-9.0 * dead);
        out.tint = mix(out.tint, peer.color.rgb, exp(-3.0 * dead));
    }
#endif
    out.flash = peer.color.a;
    out.shielded = peer.push.w;
    return out;
}

#if FIELD
// Flat inks in the sun or out of it. Eyes keep their color in the shade and
// shine at night, and a hit turns the whole boar to paper for a moment.
static float3 light_figure(VsPeerOut in, constant PeerUniforms& U, float direct) {
    float sun = direct > 0.0 ? saturate(direct / max(dot(normalize(in.normal), -U.sun_dir.xyz), 1e-3)) : 0.0;
    float night = U.eye.w;
    float3 color = print(in.tint, normalize(in.normal), -U.sun_dir.xyz, sun * beam(night));
    color = hazed(mix(color, in.tint, in.glow), distance(in.world, U.eye.xyz), night);
    color = mix(color, in.tint, in.glow * night);
    return to_light(mix(color, float3(1.0, 0.96, 0.84), 0.85 * in.flash));
}
#else
static float3 light_figure(VsPeerOut in, constant PeerUniforms& U, float direct) {
    float3 n = normalize(in.normal);
    float3 view = normalize(U.eye.xyz - in.world);
    float edge = 1.0 - saturate(dot(n, view));
    float ambient = U.sun_dir.w * (1.4 + 0.5 * n.z);
    // Shade takes only the sun, never the ambient floor, so a runner in a
    // tunnel is as easy to make out as the dark side of one outdoors.
    float3 lit = in.tint * (ambient + (1.0 - U.sun_dir.w) * direct);
    // A thin sky-coloured edge separates the dark suit from dark ground.
    lit += float3(0.10, 0.15, 0.22) * edge * edge * edge;
    lit = mix(lit, mix(in.tint, float3(1.0), 0.55), in.glow);
    // Shields light up along the outline; bare armour burns all over.
    float3 flare = in.shielded > 0.5 ? float3(0.25, 0.75, 1.0) * (0.35 + 1.2 * edge) : float3(1.0, 0.45, 0.15);
    return mix(lit, flare, in.flash * (in.shielded > 0.5 ? 0.35 + 0.6 * edge : 0.75));
}
#endif

fragment Surface peer_fragment(VsPeerOut in [[stage_in]], constant PeerUniforms& U [[buffer(2)]]
#if OUTDOORS
    , depth2d<float> level [[texture(0)]], depth2d<float> figures [[texture(2)]], constant uint* near [[buffer(6)]]
#endif
    )
{
    float direct = saturate(dot(normalize(in.normal), -U.sun_dir.xyz));
#if OUTDOORS
    if (direct > 0.0) direct *= sunlight(level, figures, near, in.sun_uvz);
#endif
    // A negative depth keeps holes in the wall from painting a passing player,
    // and still tells the smoke how far away they are.
#if FIELD
    // The belly is warmer than the back.
    float alpha = 1.0 - in.heat * (0.92 - 0.10 * normalize(in.normal).z);
#else
    float alpha = 1.0;
#endif
    return { float4(light_figure(in, U, direct), alpha), -1.0 / in.position.w };
}
