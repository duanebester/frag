
// Players and bots: one instanced draw of the plate figure in
// `geom/bot_proxy.zig`. It runs, aims, jumps, reloads, strikes, throws and
// flies apart here, so the CPU sends only 112 bytes per peer.
// `OUTDOORS` is 1 on maps with a sun map; `sunlight.metal` comes first there.
// `SPECIES` is 1 in a game where some peers are beasts (`peers.zig`). Its own
// shaders follow this file and define the functions declared under it here.

#include <metal_stdlib>
using namespace metal;

struct Vertex {
    float4 position; // w = joint, see `bot_proxy.Joint`
    float4 normal;   // w = material
};

struct PeerInstance {
    float4 centre; // xyz = capsule centre, w = seconds since death, 0 alive
    float4 facing; // cos and sin of yaw times its size, stride angle, stride size
    float4 color;  // rgb = team tint, a = hit flash
    float4 push;   // xyz = velocity a kill gives the pieces, w = 1 if shielded, or a species' dip
    float4 body;   // way the hips turn, lean ahead, lean left, share in the air
    float4 arms;   // aim, kick, reload, swing
    float4 more;   // throw, crouch, breath, 1 for a sniper
};

struct PeerUniforms {
    float4x4 view_proj;
    float4 sun_dir; // xyz = unit direction from the sun, w = ambient floor
    float4 eye;
    float4 lamp;    // x = how bright the player's flashlight is, y = clouds, z = mist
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
#if SPECIES
    float heat [[flat]]; // read by `peer_alpha` alone
#endif
};

#if SPECIES
// Its materials start after the runner's, which people wear there too.
constant float SPECIES_MATERIAL = 3.0;
// Where a point of the standing figure is while it moves.
static float3 gait(float3 p, Vertex v, PeerInstance peer);
// Sets the tint, the heat and the glow of a vertex.
static void wear(thread VsPeerOut& out, float material, PeerInstance peer);
static float3 light_figure(VsPeerOut in, constant PeerUniforms& U, float direct);
// What the frame's alpha says about it, for an overlay to read.
static float peer_alpha(VsPeerOut in);
#endif

constant float GRAVITY = 14.0;
// How warm a person is to a thermal sight (`vision.metal`).
constant float PERSON_HEAT = 0.80;

static float hash(float n) { return fract(sin(n) * 43758.5453); }

// Turn a point about a sideways axis at height `joint`. A positive angle
// swings what hangs below it forward.
static float3 swing(float3 p, float joint, float angle) {
    float c = cos(angle), s = sin(angle);
    float z = p.z - joint;
    return float3(c * p.x - s * z, p.y, s * p.x + c * z + joint);
}

// Turn a point to the left about an upright axis.
static float3 twist(float3 p, float angle) {
    float c = cos(angle), s = sin(angle);
    return float3(c * p.x - s * p.y, s * p.x + c * p.y, p.z);
}

// Up fast and down slowly between `from` and `to`, 0 outside.
static float bump(float t, float from, float peak, float to) {
    return smoothstep(from, peak, t) * (1.0 - smoothstep(peak, to, t));
}

constant float TORSO = 3.0, HEAD = 4.0, RIFLE = 5.0, LEFT_ARM = 6.0, BARREL = 7.0;
constant float THIGH_M = HIP_Z - KNEE_Z;
// Knees are never quite straight, so nobody stands like a post.
constant float READY_RAD = 0.16;

static float3 leg(float3 p, float joint, PeerInstance peer) {
    float side = sign(joint);
    float phase = peer.facing.z + (side > 0.0 ? 0.0 : M_PI_F);
    float run = peer.facing.w * (1.0 - peer.body.w);
    // In the air one knee comes up and the other leg trails.
    float bend = mix(READY_RAD + 0.75 * peer.more.y, side > 0.0 ? 0.75 : 0.25, peer.body.w);
    float fold = mix(2.0 * bend, side > 0.0 ? 1.25 : 0.85, peer.body.w);
    // The knee folds while its leg travels forward.
    if (abs(joint) > 1.5) p = swing(p, KNEE_Z, -fold - 1.15 * run * saturate(cos(phase) + 0.25));
    p = swing(p, HIP_Z, bend + 0.62 * run * sin(phase));
    return twist(p, peer.body.x);
}

// What the arms do besides aiming. The rifle stays in the right hand.
static float3 hands(float3 p, float joint, PeerInstance peer) {
    float reload = peer.arms.z, strike = peer.arms.w, toss = peer.more.x;
    if (joint == LEFT_ARM) {
        // Down to the belt for a magazine, up to the rifle, and home. A throw
        // goes back over the shoulder and then forward.
        float reach = bump(reload, 0.08, 0.35, 0.72) * 1.0;
        float wind = 2.3 * bump(toss, 0.0, 0.32, 0.62) - 0.7 * bump(toss, 0.45, 0.65, 1.0);
        p.y -= SHOULDER_Y;
        p = twist(p, 0.9 * saturate(reach + 0.8 * saturate(wind)));
        p = swing(p, SHOULDER_Z, wind - 0.9 * reach);
        p.y += SHOULDER_Y;
    } else {
        if (joint == BARREL && peer.more.w > 0.5) p.x = p.x > 0.33 ? p.x + 0.16 : p.x;
        // Tip the rifle to get at it.
        float tip = bump(reload, 0.0, 0.2, 1.0);
        p = swing(p, SHOULDER_Z, 0.30 * tip);
        p.y += 0.25 * tip * (p.z - SHOULDER_Z);
        p = swing(p, SHOULDER_Z, -0.45 * bump(toss, 0.0, 0.25, 1.0));
    }
    p.x -= 0.030 * peer.arms.y;
    p = swing(p, SHOULDER_Z, 0.85 * peer.arms.x + 0.07 * peer.arms.y);
    // The butt of the rifle comes round from the right.
    float draw = bump(strike, 0.0, 0.05, 0.14), hit = bump(strike, 0.05, 0.17, 0.75);
    return twist(p, 1.15 * hit - 0.5 * draw);
}

// The whole runner, moving. It leans about its head, so the feet go out and
// the head stays in the narrow volume that bullets test.
static float3 stride(float3 p, float joint, PeerInstance peer) {
    float4 body = peer.body;
    float run = peer.facing.w * (1.0 - body.w);
    float phase = peer.facing.z;
    if (joint != 0.0 && abs(joint) < 2.5) {
        p = leg(p, joint, peer);
    } else if (joint == 0.0) {
        p = twist(p, 0.6 * body.x + 0.12 * run * sin(phase));
    } else {
        if (joint == HEAD) p = swing(p, NECK_Z, 0.55 * peer.arms.x);
        if (joint >= RIFLE) p = hands(p, joint, peer);
        // The shoulders work against the hips, but the aim holds still.
        if (joint == TORSO) p = twist(p, 0.15 * body.x - 0.14 * run * sin(phase) + 0.45 * bump(peer.arms.w, 0.05, 0.17, 0.75));
        p.z += 0.006 * peer.more.z * saturate(1.0 - run);
        // A hit shakes everything over the belt.
        p = swing(p, WAIST_Z, 0.10 * peer.color.a);
    }
    // Bent knees bring everything over them down.
    float bend = READY_RAD + 0.75 * peer.more.y;
    p.z -= (1.0 - body.w) * 2.0 * THIGH_M * (1.0 - cos(bend));
    p.z += 0.028 * run * (abs(sin(phase)) - 0.5);
    p = swing(p, NECK_Z, -body.y);
    float c = cos(body.z), s = sin(body.z), z = p.z - NECK_Z;
    return float3(p.x, c * p.y + s * z, c * z - s * p.y + NECK_Z);
}

// Where a point of the standing figure is while it moves.
static float3 limb(float3 p, Vertex v, PeerInstance peer) {
#if SPECIES
    if (v.normal.w >= SPECIES_MATERIAL) return gait(p, v, peer);
#endif
    return stride(p, v.position.w, peer);
}

static float3 spin(float3 p, float3 axis, float angle) {
    float c = cos(angle);
    return p * c + cross(axis, p) * sin(angle) + axis * dot(axis, p) * (1.0 - c);
}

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
#if SPECIES
    wear(out, v.normal.w, peer);
#else
    // Charcoal suit, gunmetal fittings, team-coloured armour, bright visor
    // and lights. A broken shield puts the lights out, until it is back.
    float material = v.normal.w;
    out.tint = material == 0.0 ? float3(0.045, 0.05, 0.065) : material == -2.0 ? float3(0.12, 0.13, 0.15) : peer.color.rgb;
    out.glow = material == 2.0 ? 1.0 : material == -1.0 ? 0.15 + 0.85 * peer.push.w : 0.0;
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

#if !SPECIES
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
    // Painted and bare metal both catch the sun.
    float across = saturate(dot(n, normalize(view - U.sun_dir.xyz)));
    lit += direct * 0.30 * pow(across, 48.0) * float3(1.0, 0.95, 0.85);
    // Lamps keep their team's color. Only what flies off a kill burns white.
    lit = mix(lit, mix(in.tint, float3(1.0), 0.32), in.glow);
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
#if SPECIES
    float alpha = peer_alpha(in);
#else
    float alpha = 1.0 - PERSON_HEAT;
#endif
    return { float4(light_figure(in, U, direct), alpha), -1.0 / in.position.w };
}
