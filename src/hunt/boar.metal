
// The boar (`hog.zig`), for `gfx/peers.metal`, which declares the functions
// here and comes first. `harvest.metal` comes before both.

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

// Hide, bristle, snout, tusk, eye and hoof.
constant uint HOG_INKS[6] = { 0x34454f, 0xd9391e, 0xd98b84, 0xfff6e2, 0xffc83d, 0x1d1d22 };
// How warm each of them is to a thermal sight (`vision.metal`).
constant float HOG_HEAT[6] = { 0.72, 0.50, 0.95, 0.45, 1.00, 0.55 };

// The hunter is only drawn as a shadow, so what gets here is a boar.
static void wear(thread VsPeerOut& out, float material, float dead) {
    uint part = uint(max(material - HOG_HIDE, 0.0));
    out.tint = ink(HOG_INKS[part]);
    out.heat = HOG_HEAT[part];
    out.glow = dead > 0.0 ? 0.9 * exp(-9.0 * dead) : material == HOG_EYE ? 1.0 : 0.0;
}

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

// The belly is warmer than the back.
static float peer_alpha(VsPeerOut in) {
    return 1.0 - in.heat * (0.92 - 0.10 * normalize(in.normal).z);
}
