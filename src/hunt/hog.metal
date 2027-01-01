
// The hog (`hog.zig`), for `gfx/peers.metal`, which declares the functions
// here and comes first. `harvest.metal` comes before both.

// A hog's materials start after the runner's.
constant float HOG_HIDE = 3.0, HOG_TUSK = 6.0, HOG_EYE = 7.0, HOG_HEAD_JOINT = 11.0;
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

// `facing` comes scaled by the size, and only the boss is this large.
static float size_of(PeerInstance peer) { return length(peer.facing.xy); }
static bool is_boss(PeerInstance peer) { return size_of(peer) > HOG_BOSS_SIZE - 0.1; }

// Zombies fly apart in green (`hunt.zig`).
static bool is_undead(PeerInstance peer) { return peer.color.g > peer.color.r; }

// `push.w` is how far the head is turned down to graze.
static float3 gait(float3 p, Vertex v, PeerInstance peer) {
    float joint = v.position.w;
    // The boss has had years to grow its tusks. They get longer from the jaw,
    // and stay inside what a bullet can hit.
    if (v.normal.w == HOG_TUSK && is_boss(peer)) {
        float3 jaw = float3(HOG_JAW.x, copysign(HOG_JAW.y, v.position.y), HOG_JAW.z);
        p = jaw + (p - jaw) * 2.0;
    }
    float angle = peer.facing.z;
    float run = smoothstep(0.35, 0.75, peer.facing.w);
    bool undead = is_undead(peer);
    if (joint == HOG_HEAD_JOINT) {
        p = hinge(p, HOG_NECK, -peer.push.w);
        // Its neck is broken, so the head hangs to one side.
        if (undead) p.yz = float2(0, HOG_NECK.y) + float2x2(0.88, 0.48, -0.48, 0.88) * (p.yz - float2(0, HOG_NECK.y));
    } else if (joint > 0.0) {
        uint part = uint(joint) - 3, leg = part / 2;
        float2 hip = leg < 2 ? HOG_FRONT_HIP : HOG_REAR_HIP;
        float phase = angle + mix(WALK[leg], GALLOP[leg], run);
        float reach = 0.8 * sqrt(peer.facing.w);
        // One hind leg only drags along.
        if (undead && leg == 3) reach *= 0.2;
        // The knee folds while its leg travels forward.
        if (part & 1) p = hinge(p, float2(hip.x, HOG_KNEE_Z), -1.3 * reach * max(cos(phase), 0.0));
        p = hinge(p, hip, reach * sin(phase));
    }
    // A gallop bounces and rocks.
    p.z += run * (0.06 * abs(sin(angle)) + 0.07 * sin(angle + 0.8) * p.x);
    // It lurches from side to side over its feet.
    if (undead) p.y += 0.10 * sqrt(peer.facing.w) * sin(angle) * (p.z - HOG_GROUND_Z);
    // `pose` turns it with `facing`, which also scales what is level. The rest
    // grows from the ground up, so that every hog stands on it.
    p.z = HOG_GROUND_Z + (p.z - HOG_GROUND_Z) * size_of(peer);
    return p;
}

// Hide, bristle, snout, tusk, eye and hoof.
constant uint HOG_INKS[6] = { 0x34454f, 0xd9391e, 0xd98b84, 0xfff6e2, 0xffc83d, 0x1d1d22 };
// The boss is old: a nearly black hide, a ridge gone white, and red eyes.
constant uint BOSS_INKS[6] = { 0x352e33, 0xf3e7cf, 0x9c5a57, 0xfff6e2, 0xff2a12, 0x0e0d10 };
// Rotten: a hide like moss, a spine laid bare, and eyes that glow.
constant uint ZOMBIE_INKS[6] = { 0x5a6a48, 0xe6dfc4, 0x7a3436, 0xcfc49a, 0xa8ff3c, 0x24261d };
// The dead are as cold as the field, so a thermal sight hardly shows them.
constant float ZOMBIE_HEAT = 0.03;
// How warm each of them is to a thermal sight (`vision.metal`).
constant float HOG_HEAT[6] = { 0.72, 0.50, 0.95, 0.45, 1.00, 0.55 };

// Another hunter: a dark suit, plates in a color of their own and a visor.
static void wear_suit(thread VsPeerOut& out, float material, float3 color, float dead) {
    // Below the suit are the lights and the metal of `bot_proxy.Material`.
    bool visor = material == 2.0, light = material == -1.0;
    // `ink` colors are what a screen shows, and the tint is light.
    float3 plates = pow(color, 1.0 / 2.2);
    out.tint = material == 0.0 ? ink(0x26343d) : material == -2.0 ? ink(0x56636b) : visor ? ink(0xfff6e2) : plates;
    out.heat = visor ? 0.95 : 0.80;
    out.glow = dead > 0.0 ? 0.9 * exp(-9.0 * dead) : visor || light ? 1.0 : 0.0;
}

static void wear(thread VsPeerOut& out, float material, PeerInstance peer) {
    float dead = peer.centre.w;
    if (material < HOG_HIDE) return wear_suit(out, material, peer.color.rgb, dead);
    uint part = uint(max(material - HOG_HIDE, 0.0));
    bool undead = is_undead(peer);
    out.tint = ink(undead ? ZOMBIE_INKS[part] : is_boss(peer) ? BOSS_INKS[part] : HOG_INKS[part]);
    out.heat = undead ? ZOMBIE_HEAT : HOG_HEAT[part];
    out.glow = dead > 0.0 ? 0.9 * exp(-9.0 * dead) : material == HOG_EYE ? 1.0 : 0.0;
}

// Flat inks in the sun or out of it. Eyes keep their color in the shade and
// shine at night, and a hit turns the whole hog to paper for a moment.
static float3 light_figure(VsPeerOut in, constant PeerUniforms& U, float direct) {
    float sun = direct > 0.0 ? saturate(direct / max(dot(normalize(in.normal), -U.sun_dir.xyz), 1e-3)) : 0.0;
    float night = U.eye.w;
    float3 color = print(in.tint, normalize(in.normal), -U.sun_dir.xyz, beam(night, sun, U.lamp.y));
    color = hazed(mix(color, in.tint, in.glow), distance(in.world, U.eye.xyz), night, lamplight(in.world, U.eye.xyz, U.view_proj, U.lamp.x), U.lamp.yz);
    color = mix(color, in.tint, in.glow * max(night, 0.0));
    return to_light(mix(color, float3(1.0, 0.96, 0.84), 0.85 * in.flash));
}

// The belly is warmer than the back.
static float peer_alpha(VsPeerOut in) {
    return 1.0 - in.heat * (0.92 - 0.10 * normalize(in.normal).z);
}
