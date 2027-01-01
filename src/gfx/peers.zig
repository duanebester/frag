//! Peer-capsule render pass producer + GPU buffer ring -- Phase 7 Pass 7.7.
//!
//! What this file is
//! -----------------
//! The render-side complement to `geom/bot_proxy.zig`. The
//! engine owns:
//!
//!   * One **static plate-figure mesh** uploaded once at init
//!     (the vertex + index buffers live inside `PeerBuffers`).
//!   * One **ring with one `MTLBuffer` per in-flight frame**
//!     holding `PeerInstance[]` -- one slot per inflight drawable so
//!     the GPU can be reading slot N while the CPU writes slot N+1
//!     (mirrors `gfx/fx.zig:FxBuffers`). `PEER_INFLIGHT_SLOTS =
//!     MAX_DRAWABLES = 3`, so the ring is triple-buffered.
//!   * One **CPU-side staging frame** (`PeerFrame`) that `produce`
//!     populates each frame from the latest published snapshot.
//!
//! Producer contract
//! -----------------
//! `produce()` walks `WorldSnapshot.players[1..player_count]`,
//! skipping `players[0]` (the local viewer; first-person, never
//! drawn) and any inactive trailing slots. For each peer it builds
//! one `PeerInstance` carrying:
//!
//!   * `centre = transform.position` (capsule centre in world
//!     space; the player code keeps this at `PLAYER_HEIGHT/2`
//!     above the floor when grounded).
//!   * `facing` = cos and sin of yaw, then the running stride.
//!   * `body`, `arms` and `more` = what the rest of the figure does, eased
//!     here from frame to frame (`Motion`) and posed in `peers.metal`.
//!   * `push` and the `.w` lanes = how it reacts to hits and death,
//!     worked out from changes in `health` between frames.
//!   * `color` from a small palette indexed by `player_ids[i]`, so
//!     each connection slot reads as a distinct silhouette.
//!
//! The producer never allocates and never touches the GPU -- it
//! writes into `PeerFrame.instances[0..instance_count]` only.
//! `peerBuffersUpload` is the second half of the upload: it picks
//! the frame's in-flight buffer slot and memcpies the staged
//! instances in.
//!
//! Allocation discipline
//! ---------------------
//! Everything in this file runs **after** the sentinel allocator
//! is armed. `peerBuffersInitInPlace` is the only function that
//! touches Metal; it's called from engine init exactly once. The
//! per-frame path is pure data-plane: walk the snapshot, fill the
//! frame, memcpy. CLAUDE rule 8 -- control plane (init) is
//! assertion-rich; data plane (produce + upload) is tight.

const std = @import("std");
const assert = std.debug.assert;

const bot_proxy = @import("../geom/bot_proxy.zig");
const grenade = @import("../sim/systems/grenade.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const gfx_camera = @import("camera.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const plates = @import("../geom/plates.zig");
const shaders = @import("shaders.zig");
const snapshot = @import("../core/snapshot.zig");
const teams = @import("../sim/teams.zig");

// =============================================================================
// Constants
// =============================================================================

/// One instance per snapshot player slot, minus the local viewer
/// at slot 0. The producer never emits more than this, asserted at
/// the bottom of `produce`.
pub const MAX_PEER_INSTANCES: u32 = limits.MAX_PLAYERS - 1;
/// Everyone drawn, and the local viewer's shadow.
const MAX_CASTERS: u32 = MAX_PEER_INSTANCES + 1;

/// MTLBuffer ring depth: one slot per inflight drawable so the GPU
/// read of slot N can overlap with the CPU write of slot N+1. Same
/// value `gfx/fx.zig` uses for its own
/// ring; pinned here rather than reaching into `gfx/fx.zig` so a
/// future divergence (e.g. higher inflight count just for peers)
/// is a local edit.
pub const PEER_INFLIGHT_SLOTS: u32 = limits.MAX_DRAWABLES;

// =============================================================================
// PeerFrame -- CPU-side per-frame staging
// =============================================================================

/// Staged instance list for the current frame. Sized at
/// `MAX_CASTERS * sizeof(PeerInstance)` =
/// 32 * 112 B = 3.5 KiB -- inline-OK (CLAUDE rule 14, < 50 KiB cap).
pub const PeerFrame = struct {
    instances: [MAX_CASTERS]shaders.PeerInstance,
    /// The beasts of a game that has some come first, as they are drawn with
    /// another mesh.
    beast_count: u32,
    instance_count: u32,
    /// `instance_count`, plus one while the local viewer is alive. They come
    /// after everyone drawn, so the draw leaves them out and the shadows
    /// do not.
    caster_count: u32,
    /// The viewer's own stride. Kept apart from `reactions` because an online
    /// player's slot there is not known to this file.
    own: Reaction,
    /// Indexed by connection slot, with the host last.
    reactions: [limits.MAX_NET_PLAYERS + 1]Reaction,
    last_ns: u64,
};

/// What one peer was last seen doing. Render-only: hits and deaths are
/// read from changes in snapshot health, so this works the same for bots
/// and for players seen over the network.
const Reaction = struct {
    health: u16,
    shielded: bool,
    /// Last living pose. A kill plays out here, wherever the slot goes.
    pose: Pose,
    push: math.Vec3,
    /// 0 for never.
    hit_ns: u64,
    /// 0 while alive, or if the peer was already dead when first seen.
    death_ns: u64,
    /// When one that is undead got up again, or 0.
    rise_ns: u64,
    stride_angle: f32,
    stride_size: f32,
    motion: Motion,
    /// Always 1 for people.
    size: f32,
    /// How far a species' head is down. Null for people.
    dip: ?f32,
};

/// What a figure does besides running, eased so that nothing snaps. All of it
/// comes from snapshots, so bots and people over the network move alike.
const Motion = struct {
    /// Which way the feet point, in the world.
    feet_yaw: f32,
    /// Stepping round after the chest turned too far for them.
    feet_follow: bool,
    /// Ahead and to the left, in radians.
    lean: [2]f32,
    air: f32,
    /// How deep the knees give after a landing.
    crouch: f32,
    fall_speed: f32,
    kick: f32,
    shots_fired: u32,
    grenades: u8,
    /// When each began. 0 while it is not going on.
    reload_ns: u64,
    swing_ns: u64,
    toss_ns: u64,
    sniper: bool,
    /// Where in a breath this life began, so that nobody breathes in step.
    breath: f32,

    const still: Motion = .{ .breath = 0, .feet_yaw = 0, .feet_follow = false, .lean = .{ 0, 0 }, .air = 0, .crouch = 0, .fall_speed = 0, .kick = 0, .shots_fired = 0, .grenades = 0, .reload_ns = 0, .swing_ns = 0, .toss_ns = 0, .sniper = false };
};

/// Initialise an empty peer frame. Out-pointer per CLAUDE rule 13.
pub fn peerFrameInitInPlace(self: *PeerFrame) void {
    self.beast_count = 0;
    self.instance_count = 0;
    self.caster_count = 0;
    self.last_ns = 0;
    self.own = .{
        .health = 0,
        .shielded = false,
        .pose = .{ .position = math.Vec3.zero, .yaw = 0, .pitch = 0 },
        .push = math.Vec3.zero,
        .hit_ns = 0,
        .death_ns = 0,
        .rise_ns = 0,
        .stride_angle = 0,
        .stride_size = 0,
        .motion = .still,
        .size = 1,
        .dip = null,
    };
    self.reactions = @splat(self.own);
    // `instances` left undefined -- `produce` overwrites every slot
    // it uses before bumping the count.
}

// =============================================================================
// PeerBuffers -- triple-buffered GPU ring + the shared static mesh
// =============================================================================

/// Bundles the static plate-figure mesh handles and the triple-
/// buffered instance MTLBuffer ring. The mesh's vertex/index buffers
/// are uploaded once at init from `bot_proxy.bake()`; the instance
/// ring is re-written every frame.
///
/// We keep the mesh handles inside this struct (rather than a
/// `StaticMesh` lifted from `gfx/buffers.zig`) so the peer-pass
/// implementation is self-contained. The vertex/index/instance
/// buffers are bound at MSL slots 0/(index buffer arg)/1
/// respectively -- the dispatch is
/// `drawIndexedPrimitives:indexCount:...:instanceCount:`.
pub const PeerBuffers = struct {
    /// `MTLBuffer` of `[mesh.Vertex]` -- bind at MSL `[[buffer(0)]]`.
    /// Lives for the engine's lifetime; never re-uploaded.
    vertex_buffer: objc.Id,
    /// `MTLBuffer` of `[u32]` -- passed to
    /// `drawIndexedPrimitives:`. Lives for the engine's lifetime.
    index_buffer: objc.Id,
    /// What the beasts look like, empty in a game without any.
    beast: Figure,
    /// Triple-buffered ring of instance buffers, one per inflight
    /// drawable. Each is sized at
    /// `MAX_CASTERS * sizeof(PeerInstance)` = 3.5 KiB.
    instance_buffers: [PEER_INFLIGHT_SLOTS]objc.Id,
    /// Bytes per instance buffer; pinned at init, asserted by the
    /// per-frame upload.
    instance_capacity_bytes: u32,
};

/// The indices of one of the figures in the shared mesh.
pub const Figure = struct { first_index: u32, index_count: u32 };

const runner_mesh = bot_proxy.bake();
pub const RUNNER: Figure = .{ .first_index = 0, .index_count = runner_mesh.indices.len };

/// What the peers in the first slots are in a game where people hunt beasts.
pub const Species = struct {
    /// How many slots are theirs, as in the game's `Rules`.
    slots: u32,
    /// Made by `besideRunner`.
    mesh: plates.Mesh,
    /// What flies off one that is hit for good, and the same of one that is
    /// undead. Its shader tells the two apart by this.
    tint: [3]f32,
    undead_tint: [3]f32,
    /// Ground covered by one full stride at a walk and at a full run.
    step_m: f32,
    bound_m: f32,
    /// How far down the head is of one that looks along `pitch`.
    dipOf: *const fn (pitch: f32) f32,
};

/// The runner and then `other`, so that the player and a peer can cast shadows
/// in one frame with the same buffers. `peers.metal` finds a vertex's plate by
/// dividing its number, which still works because every plate has as many.
pub fn besideRunner(comptime other: plates.Mesh) plates.Mesh {
    @setEvalBranchQuota(20_000);
    comptime assert(runner_mesh.vertices.len % bot_proxy.PIECE_VERTS == 0);
    comptime assert(other.vertices.len % bot_proxy.PIECE_VERTS == 0);
    comptime var indices: [other.indices.len]u32 = undefined;
    inline for (&indices, other.indices) |*index, own| index.* = own + runner_mesh.vertices.len;
    return comptime .{ .vertices = runner_mesh.vertices ++ other.vertices, .indices = runner_mesh.indices ++ indices };
}

/// Allocate the static figure mesh on the GPU + the triple-
/// buffered instance ring. Out-pointer per CLAUDE rule 13;
/// `noinline` per CLAUDE rule 14 -- we pull in several `objc_msgSend`
/// trampolines and the inlined version would bloat engine init.
///
/// The mesh data comes from `bot_proxy.bake()` (comptime), so
/// the source slices live in `.rodata` and the upload is a single
/// `newBufferWithBytes:` call per buffer. Same `StorageModeShared`
/// the level mesh uses (Apple Silicon unified memory; no separate
/// CPU/GPU copy).
pub noinline fn peerBuffersInitInPlace(self: *PeerBuffers, device: objc.Id, species: ?*const Species) void {
    assert(device != null);

    const mesh_data = if (species) |own| own.mesh else runner_mesh;
    self.beast = if (species == null) .{ .first_index = 0, .index_count = 0 } else .{ .first_index = RUNNER.index_count, .index_count = @intCast(mesh_data.indices.len - RUNNER.index_count) };

    // CLAUDE rule 3 -- split assertions for each precondition.
    assert(mesh_data.vertices.len > 0);
    assert(mesh_data.indices.len > 0);
    assert(mesh_data.indices.len % 3 == 0);

    const new_buffer_with_bytes = objc.sel("newBufferWithBytes:length:options:");
    const new_buffer_with_length = objc.sel("newBufferWithLength:options:");
    const shared: c_ulong = @backingInt(metal_api.MTLResourceOptions.storage_mode_shared);

    const vertex_bytes: c_ulong = @intCast(
        mesh_data.vertices.len * @sizeOf(@TypeOf(mesh_data.vertices[0])),
    );
    self.vertex_buffer = objc.msg(objc.Id, device, new_buffer_with_bytes, .{
        @as(?*const anyopaque, @ptrCast(mesh_data.vertices.ptr)),
        vertex_bytes,
        shared,
    });
    assert(self.vertex_buffer != null);

    const index_bytes: c_ulong = @intCast(mesh_data.indices.len * @sizeOf(u32));
    self.index_buffer = objc.msg(objc.Id, device, new_buffer_with_bytes, .{
        @as(?*const anyopaque, @ptrCast(mesh_data.indices.ptr)),
        index_bytes,
        shared,
    });
    assert(self.index_buffer != null);

    const cap: u32 = MAX_CASTERS * @sizeOf(shaders.PeerInstance);
    self.instance_capacity_bytes = cap;

    var i: u32 = 0;
    while (i < PEER_INFLIGHT_SLOTS) : (i += 1) {
        self.instance_buffers[i] = objc.msg(objc.Id, device, new_buffer_with_length, .{
            @as(c_ulong, cap),
            shared,
        });
        assert(self.instance_buffers[i] != null);
    }
}

/// Pick the GPU instance buffer for this frame and memcpy the
/// staged instances in. Returns the buffer the caller should bind
/// via `setVertexBuffer:` at MSL slot 1, or `null` when the frame
/// has nobody in it.
///
/// Same triple-buffer rotation strategy as `gfx/fx.zig`'s
/// `fxBuffersUpload`. The frame_index is incremented once per
/// rendered frame, so the slot rotates 0 -> 1 -> 2 -> 0 ..., matching
/// the drawable rotation Apple's CAMetalLayer manages internally.
pub fn peerBuffersUpload(
    self: *const PeerBuffers,
    frame_index: u64,
    frame: *const PeerFrame,
) ?objc.Id {
    if (frame.caster_count == 0) return null;
    assert(frame.instance_count <= frame.caster_count);
    assert(frame.caster_count <= MAX_CASTERS);

    const slot: u32 = @intCast(frame_index % @as(u64, PEER_INFLIGHT_SLOTS));
    const buffer = self.instance_buffers[slot];
    assert(buffer != null);

    const bytes_to_copy: usize = @as(usize, frame.caster_count) *
        @sizeOf(shaders.PeerInstance);
    assert(bytes_to_copy <= self.instance_capacity_bytes);

    const contents: ?*anyopaque = objc.msg0(?*anyopaque, buffer, objc.sel("contents"));
    assert(contents != null);

    const dst_bytes: [*]u8 = @ptrCast(contents.?);
    const src_bytes: [*]const u8 = @ptrCast(&frame.instances);
    @memcpy(dst_bytes[0..bytes_to_copy], src_bytes[0..bytes_to_copy]);

    return buffer;
}

// =============================================================================
// Produce -- walk the snapshot and stage one instance per peer
// =============================================================================

/// How long a killed figure's pieces stay. `peers.metal` shrinks them
/// away by the end, and no one respawns sooner.
const WRECK_SECONDS: f32 = 1.6;
/// How long the pieces of one that gets up take to find each other.
pub const RISE_SECONDS: f32 = 1.2;
const HIT_FLASH_SECONDS: f32 = 0.18;
/// Speed a kill throws the pieces away from the viewer, in m/s.
const KILL_PUSH_MPS: f32 = 4.5;
/// A blast throws harder, and upwards.
const BLAST_PUSH_MPS: f32 = 9;
const BLAST_LIFT_MPS: f32 = 5;
/// A few frames, in case one was dropped.
const BLAST_FRESH_TICKS: u32 = limits.SIM_HZ / 20;
/// Ground covered by one full left-right stride.
const STRIDE_LENGTH_M: f32 = 2.6;
/// Speed at which the legs swing fully; about a normal run.
const FULL_STRIDE_MPS: f32 = 6.0;

pub const ProduceInputs = struct {
    prev: *const snapshot.WorldSnapshot,
    snap: *const snapshot.WorldSnapshot,
    /// Blend from `prev` to `snap`, the same one the camera uses.
    alpha: f32,
    own: Own,
    now_ns: u64,
    eye: math.Vec3,
    /// Health at or below this means the shield is gone.
    body_hp: u16,
    /// Null while everyone fights for themselves.
    teams: ?*const teams.Teams,
    /// Null while all peers are people.
    species: ?*const Species,
    /// From the rules in force, which know how large each of the species is.
    sizeOf: ?*const fn (slot: u32) f32,
    /// Whether the species is, by the same rules.
    undead: bool,
};

/// The local viewer, always from this machine's own simulation: online the
/// others are shown a little in the past, and a shadow must stay underfoot.
pub const Own = struct {
    before: *const snapshot.PlayerSnapshot,
    latest: *const snapshot.PlayerSnapshot,
    alpha: f32,
};

/// Stage one instance per living peer, and one per recently killed peer.
/// Skips `players[0]`, the local viewer, who only adds a shadow.
///
/// Peers are drawn between their poses in `prev` and `snap`. Without
/// that they jump by however many ticks ran this frame: at 60 Hz that
/// alternates 2 and 3 ticks (128 / 60), so moving players visibly lurch.
/// A peer is matched across snapshots by `player_ids`, because slot
/// indices shift when players join or leave; one missing from `prev`,
/// dead in `prev`, or teleported (respawn) is drawn without blending.
pub fn produce(frame: *PeerFrame, inputs: ProduceInputs) void {
    assert(inputs.alpha >= 0.0);
    assert(inputs.alpha <= 1.0);
    assert(inputs.snap.player_count <= limits.MAX_PLAYERS);
    frame.instance_count = 0;
    // A stall must not whirl the legs, so one frame counts for 0.1 s at most.
    const step_s = @min(secondsSince(frame.last_ns, inputs.now_ns), 0.1);
    frame.last_ns = inputs.now_ns;

    if (inputs.species) |beasts| appendPeers(frame, &inputs, beasts, step_s);
    frame.beast_count = frame.instance_count;
    appendPeers(frame, &inputs, null, step_s);
    assert(frame.instance_count <= MAX_PEER_INSTANCES);
    frame.caster_count = frame.instance_count;
    if (inputs.own.latest.health == 0) return;
    frame.own.pose = between(inputs.own.before, inputs.own.latest, inputs.own.alpha);
    run(&frame.own, inputs.own.latest.velocity.linear, step_s, STRIDE_LENGTH_M);
    move(&frame.own, inputs.own.latest, step_s, inputs.now_ns);
    frame.instances[frame.caster_count] = instanceOf(&frame.own, .{ 0, 0, 0 }, inputs.now_ns);
    frame.caster_count += 1;
}

// =============================================================================
// Internals
// =============================================================================

/// Stage the peers that are of `species`, or those that are people.
fn appendPeers(frame: *PeerFrame, inputs: *const ProduceInputs, species: ?*const Species, step_s: f32) void {
    assert(step_s >= 0);
    assert(species == null or species == inputs.species);
    const beast_slots = if (inputs.species) |beasts| beasts.slots else 0;
    var i: u32 = 1;
    while (i < inputs.snap.player_count) : (i += 1) {
        const player = &inputs.snap.players[i];
        const id: u8 = inputs.snap.player_ids[i];
        // The writer pins only trailing slots to NONE; a stale one in
        // range must not draw.
        if (id == snapshot.PLAYER_ID_NONE) continue;
        if ((id < beast_slots) != (species != null)) continue;
        const fighter = if (id == snapshot.PLAYER_ID_HOST) limits.MAX_NET_PLAYERS else id;
        const reaction = &frame.reactions[fighter];
        const born = reaction.health == 0 and player.health > 0;
        if (species != null and inputs.undead and reaction.death_ns != 0 and player.health > 0) reaction.rise_ns = inputs.now_ns;
        observe(reaction, player, inputs);
        if (player.health > 0) {
            reaction.pose = blendedPose(inputs.prev, player, id, inputs.alpha);
            if (born) reaction.motion = motionAtBirth(reaction.pose.yaw, player);
            if (species) |own| {
                reaction.size = inputs.sizeOf.?(id);
                reaction.dip = own.dipOf(player.look_pitch);
            }
            // Longer legs take longer steps, or their feet would slide.
            const stride_m = if (species) |own| reaction.size * std.math.lerp(own.step_m, own.bound_m, @min(reaction.stride_size, 1)) else STRIDE_LENGTH_M;
            run(reaction, player.velocity.linear, step_s, stride_m);
            if (species == null) move(reaction, player, step_s, inputs.now_ns);
        } else {
            if (reaction.death_ns == 0) continue;
            if (secondsSince(reaction.death_ns, inputs.now_ns) >= WRECK_SECONDS) continue;
        }
        const tint = if (species) |own| (if (inputs.undead) own.undead_tint else own.tint) else if (inputs.teams) |table| sideColor(table.sides[fighter]) else colorForId(id);
        appendPeer(frame, reaction, tint, inputs.now_ns);
    }
}

fn secondsSince(then_ns: u64, now_ns: u64) f32 {
    const elapsed: f32 = @floatFromInt(now_ns -| then_ns);
    assert(elapsed >= 0);
    return elapsed / std.time.ns_per_s;
}

/// Turn a change in health since the last frame into a flash or a death.
fn observe(reaction: *Reaction, player: *const snapshot.PlayerSnapshot, inputs: *const ProduceInputs) void {
    assert(inputs.eye.isFinite());
    const before = reaction.health;
    reaction.health = player.health;
    if (player.health > 0) {
        reaction.death_ns = 0;
        if (player.health < before) reaction.hit_ns = inputs.now_ns;
        reaction.shielded = player.health > inputs.body_hp;
    } else {
        if (before == 0) return;
        assert(reaction.death_ns == 0);
        reaction.death_ns = inputs.now_ns;
        reaction.rise_ns = 0;
        reaction.shielded = false;
        // The snapshot does not say who fired. Away from the viewer is
        // right for the viewer's own kills, the ones they watch closely.
        if (blastPush(inputs.snap, reaction.pose.position)) |push| {
            reaction.push = push;
            return;
        }
        const away = reaction.pose.position.sub(inputs.eye);
        const flat = math.Vec3.init(away.x(), away.y(), 0);
        const push = if (flat.length() > 0.01) flat.normalize().scale(KILL_PUSH_MPS) else math.Vec3.zero;
        reaction.push = push.add(player.velocity.linear.scale(0.5));
    }
}

/// The throw a body gets from a blast that has only just gone off next to
/// it, or null without one. A bullet in the same moment loses to it.
fn blastPush(snap: *const snapshot.WorldSnapshot, body: math.Vec3) ?math.Vec3 {
    assert(body.isFinite());
    assert(snap.projectile_count <= limits.MAX_PROJECTILES);
    for (snap.projectiles[0..snap.projectile_count]) |*shown| {
        if (shown.state != .burst or shown.ticks > BLAST_FRESH_TICKS) continue;
        const away = body.sub(shown.position);
        if (away.length() > grenade.BLAST_RADIUS_M + 1) continue;
        const flat = math.Vec3.init(away.x(), away.y(), 0);
        const out = if (flat.length() > 0.01) flat.normalize().scale(BLAST_PUSH_MPS) else math.Vec3.zero;
        return out.add(math.Vec3.init(0, 0, BLAST_LIFT_MPS));
    }
    return null;
}

/// Longest lean at a full run. The head stays where it is and the feet go
/// out, and they may not leave the body's hit volume.
const LEAN_AHEAD_RAD: f32 = 0.15;
const LEAN_ASIDE_RAD: f32 = 0.09;
/// How far the hips turn from the chest, and how far the chest turns before
/// the feet of someone who stands still step after it.
const HIPS_MAX_RAD: f32 = 1.05;
const FEET_LAG_RAD: f32 = 0.6;
/// A fall at this speed buckles the knees all the way.
const HARD_LANDING_MPS: f32 = 9;
/// As long as the hands really are busy (`sim/weapons.zig`, `game/player.zig`).
const RELOAD_SECONDS: f32 = 1.5;
const SWING_SECONDS: f32 = 0.7;
const TOSS_SECONDS: f32 = 0.55;

fn motionAtBirth(yaw: f32, player: *const snapshot.PlayerSnapshot) Motion {
    assert(std.math.isFinite(yaw));
    assert(player.health > 0);
    var motion: Motion = .still;
    motion.feet_yaw = yaw;
    motion.breath = yaw * 7;
    motion.shots_fired = player.shots_fired;
    motion.grenades = snapshot.unpackGrenades(player.flags);
    return motion;
}

/// Ease the figure toward what its player does now.
fn move(reaction: *Reaction, player: *const snapshot.PlayerSnapshot, step_s: f32, now_ns: u64) void {
    assert(step_s >= 0);
    const motion = &reaction.motion;
    const velocity = player.velocity.linear;
    assert(velocity.isFinite());
    turnFeet(motion, reaction.pose.yaw, velocity, step_s);

    const cos_yaw = @cos(reaction.pose.yaw);
    const sin_yaw = @sin(reaction.pose.yaw);
    const ahead = std.math.clamp((velocity.x() * cos_yaw + velocity.y() * sin_yaw) / FULL_STRIDE_MPS, -1, 1);
    const left = std.math.clamp((velocity.y() * cos_yaw - velocity.x() * sin_yaw) / FULL_STRIDE_MPS, -1, 1);
    motion.lean[0] += (ahead * LEAN_AHEAD_RAD - motion.lean[0]) * eased(9, step_s);
    motion.lean[1] += (left * LEAN_ASIDE_RAD - motion.lean[1]) * eased(9, step_s);

    const grounded = player.flags & snapshot.PLAYER_FLAG_ON_GROUND != 0;
    if (grounded) {
        motion.crouch = @max(motion.crouch, @min(motion.fall_speed / HARD_LANDING_MPS, 1));
        motion.fall_speed = 0;
    } else motion.fall_speed = @max(-velocity.z(), 0);
    motion.crouch -= motion.crouch * eased(7, step_s);
    motion.air += (@as(f32, if (grounded) 0 else 1) - motion.air) * eased(if (grounded) 22 else 11, step_s);

    motion.kick -= motion.kick * eased(16, step_s);
    if (player.shots_fired != motion.shots_fired) motion.kick = 1;
    motion.shots_fired = player.shots_fired;
    const grenades = snapshot.unpackGrenades(player.flags);
    if (grenades < motion.grenades) motion.toss_ns = now_ns;
    motion.grenades = grenades;
    motion.sniper = snapshot.unpackWeapon(player.flags) == .sniper;
    noteStart(&motion.reload_ns, player.flags & snapshot.PLAYER_FLAG_RELOADING != 0, now_ns);
    noteStart(&motion.swing_ns, player.flags & snapshot.PLAYER_FLAG_SWINGING != 0, now_ns);
}

/// Point the feet the way the body goes, or straight back from it. On the
/// spot they stay where they are until the chest has turned too far.
fn turnFeet(motion: *Motion, yaw: f32, velocity: math.Vec3, step_s: f32) void {
    assert(std.math.isFinite(yaw));
    const speed = @sqrt(velocity.x() * velocity.x() + velocity.y() * velocity.y());
    assert(std.math.isFinite(speed));
    const behind = angleBetween(motion.feet_yaw, yaw);
    if (speed > 1) {
        const along: f32 = if (backsAway(velocity, yaw)) -1 else 1;
        const way = std.math.atan2(velocity.y() * along, velocity.x() * along);
        const turned = std.math.clamp(angleBetween(yaw, way), -HIPS_MAX_RAD, HIPS_MAX_RAD);
        // Round the front. The short way may lead through the back.
        motion.feet_yaw = yaw - std.math.clamp(behind, -HIPS_MAX_RAD, HIPS_MAX_RAD);
        motion.feet_yaw += (turned - (motion.feet_yaw - yaw)) * eased(12, step_s);
        motion.feet_follow = false;
        return;
    }
    if (@abs(behind) > FEET_LAG_RAD) motion.feet_follow = true;
    if (@abs(behind) < 0.05) motion.feet_follow = false;
    if (motion.feet_follow) motion.feet_yaw += behind * eased(10, step_s);
}

/// Share of the way to go in `step_s`, the same at any frame rate.
fn eased(per_second: f32, step_s: f32) f32 {
    assert(per_second > 0);
    assert(step_s >= 0);
    return 1 - @exp(-per_second * step_s);
}

/// The shorter turn from one yaw to the other.
fn angleBetween(from: f32, to: f32) f32 {
    const turn = 2.0 * std.math.pi;
    const way = to - from;
    assert(std.math.isFinite(way));
    const shorter = way - turn * @round(way / turn);
    assert(@abs(shorter) <= std.math.pi + 1e-3);
    return shorter;
}

fn noteStart(began_ns: *u64, busy: bool, now_ns: u64) void {
    if (!busy) began_ns.* = 0 else if (began_ns.* == 0) began_ns.* = now_ns;
    if (busy) assert(began_ns.* <= now_ns);
    if (!busy) assert(began_ns.* == 0);
}

/// How much of something that takes `seconds` is over, 0 once it is.
fn progress(began_ns: u64, seconds: f32, now_ns: u64) f32 {
    assert(seconds > 0);
    if (began_ns == 0) return 0;
    const share = secondsSince(began_ns, now_ns) / seconds;
    assert(share >= 0);
    return if (share < 1) share else 0;
}

/// Whether legs that move like this run backwards.
fn backsAway(velocity: math.Vec3, yaw: f32) bool {
    assert(velocity.isFinite());
    assert(std.math.isFinite(yaw));
    const speed = @sqrt(velocity.x() * velocity.x() + velocity.y() * velocity.y());
    return velocity.x() * @cos(yaw) + velocity.y() * @sin(yaw) < -0.1 * speed;
}

/// Advance the running stride by the ground covered this frame.
fn run(reaction: *Reaction, velocity: math.Vec3, step_s: f32, stride_m: f32) void {
    assert(step_s >= 0);
    assert(stride_m > 0);
    assert(velocity.isFinite());
    const speed = @sqrt(velocity.x() * velocity.x() + velocity.y() * velocity.y());
    // Backing away runs the stride in reverse.
    const signed = if (backsAway(velocity, reaction.pose.yaw)) -speed else speed;
    const turn = 2.0 * std.math.pi;
    reaction.stride_angle = @mod(reaction.stride_angle + signed * step_s / stride_m * turn, turn);
    const target = @min(speed / FULL_STRIDE_MPS, 1.0);
    // Ease in and out, so starting and stopping do not snap the legs.
    reaction.stride_size += (target - reaction.stride_size) * eased(12, step_s);
}

/// A peer's drawn position and facing for this frame.
const Pose = struct { position: math.Vec3, yaw: f32, pitch: f32 };

/// Farther than any player moves in one tick (walking is ~7 m/s, so
/// ~5 cm per tick; a fall is well under 1 m). A larger jump between
/// snapshots is a respawn or a correction, so it snaps instead of
/// sliding across the map.
const MAX_BLEND_DISTANCE_M: f32 = 2.0;

/// Blend peer `id`'s pose from `prev` toward `latest_pose` by `alpha`.
/// Linear scan of `prev` (≤ 32 slots): ~1k compares per frame worst
/// case, far below any measurable cost, and no per-frame map to keep.
fn blendedPose(
    prev: *const snapshot.WorldSnapshot,
    latest_pose: *const snapshot.PlayerSnapshot,
    id: u8,
    alpha: f32,
) Pose {
    assert(id != snapshot.PLAYER_ID_NONE);
    assert(prev.player_count <= limits.MAX_PLAYERS);

    var i: u32 = 1;
    while (i < prev.player_count) : (i += 1) {
        if (prev.player_ids[i] != id) continue;
        return between(&prev.players[i], latest_pose, alpha);
    }
    return between(latest_pose, latest_pose, 1);
}

/// One player's pose between two snapshots, or the later one if they died or
/// jumped in between.
fn between(before: *const snapshot.PlayerSnapshot, after: *const snapshot.PlayerSnapshot, alpha: f32) Pose {
    assert(alpha >= 0);
    assert(alpha <= 1);
    const latest: Pose = .{ .position = after.transform.position, .yaw = after.look_yaw, .pitch = after.look_pitch };
    if (before.health == 0) return latest;
    const from = before.transform.position;
    if (from.sub(latest.position).length() > MAX_BLEND_DISTANCE_M) return latest;
    return .{
        .position = from.lerp(latest.position, alpha),
        .yaw = gfx_camera.lerpAngleShortest(before.look_yaw, latest.yaw, alpha),
        .pitch = std.math.lerp(before.look_pitch, latest.pitch, alpha),
    };
}

fn appendPeer(frame: *PeerFrame, reaction: *const Reaction, tint: [3]f32, now_ns: u64) void {
    assert(frame.instance_count < MAX_PEER_INSTANCES);
    frame.instances[frame.instance_count] = instanceOf(reaction, tint, now_ns);
    frame.instance_count += 1;
}

/// Encode one player. Yaw's `cos`/`sin` are worked out here so the vertex
/// shader rotates without trig. Times the size, they also scale.
fn instanceOf(reaction: *const Reaction, tint: [3]f32, now_ns: u64) shaders.PeerInstance {
    assert(reaction.stride_size >= 0);
    assert(reaction.size > 0);
    const pose = reaction.pose;
    assert(pose.position.isFinite());
    const fade = 1.0 - @min(secondsSince(reaction.hit_ns, now_ns) / HIT_FLASH_SECONDS, 1.0);
    const flash = if (reaction.hit_ns == 0) 0.0 else fade * fade;
    // At least a hair above 0, which the shader reads as alive.
    const dead_s = if (reaction.death_ns != 0) @max(secondsSince(reaction.death_ns, now_ns), 1e-4) else gathering(reaction, now_ns);

    const motion = &reaction.motion;
    // Two seconds a breath.
    const breath = @sin(@as(f32, @floatFromInt(now_ns / std.time.ns_per_ms % 2000)) * std.math.pi / 1000 + motion.breath);

    return .{
        .centre = math.Vec4.fromVec3(pose.position, dead_s),
        .facing = math.Vec4.init(reaction.size * @cos(pose.yaw), reaction.size * @sin(pose.yaw), reaction.stride_angle, reaction.stride_size),
        .color = math.Vec4.init(tint[0], tint[1], tint[2], flash),
        .push = math.Vec4.fromVec3(reaction.push, reaction.dip orelse if (reaction.shielded) 1.0 else 0.0),
        .body = math.Vec4.init(angleBetween(pose.yaw, motion.feet_yaw), motion.lean[0], motion.lean[1], motion.air),
        .arms = math.Vec4.init(pose.pitch, motion.kick, progress(motion.reload_ns, RELOAD_SECONDS, now_ns), progress(motion.swing_ns, SWING_SECONDS, now_ns)),
        .more = math.Vec4.init(progress(motion.toss_ns, TOSS_SECONDS, now_ns), motion.crouch, breath, if (motion.sniper) 1 else 0),
    };
}

/// One that gets up plays its death backwards, a little faster.
fn gathering(reaction: *const Reaction, now_ns: u64) f32 {
    assert(reaction.death_ns == 0);
    if (reaction.rise_ns == 0) return 0;
    const share = secondsSince(reaction.rise_ns, now_ns) / RISE_SECONDS;
    assert(share >= 0);
    return WRECK_SECONDS * @max(1 - share, 0);
}

/// Teams wear the colour their end of the map is painted in, so one glance
/// says friend or enemy. Offline the player is on the west side, so enemies
/// are red here and on the radar.
pub fn sideColor(side: teams.Side) [3]f32 {
    return switch (side) {
        .west => .{ 0.04, 0.24, 0.95 },
        .east => .{ 0.95, 0.05, 0.03 },
    };
}

/// Pick a per-peer tint from a small palette indexed by
/// `player_ids[i]`. The palette is hand-picked to give every
/// pair (slot, slot+1) a clear contrast and avoid colours that
/// would blend into the box-map's near-white walls.
///
/// `PLAYER_ID_HOST` (= 0xFE) shouldn't reach here -- the producer
/// skips slot 0 -- but we handle it gracefully by returning the
/// host's accent colour (used by a future spectator camera that
/// would render the host).
fn colorForId(id: u8) [3]f32 {
    // Linear RGB, kept saturated: paler tints wash out in shade against
    // Skyline's white concrete. The palette wraps at slot 8.
    const palette: [8][3]f32 = .{
        .{ 0.95, 0.06, 0.05 }, // red
        .{ 0.04, 0.24, 0.95 }, // blue
        .{ 0.05, 0.62, 0.12 }, // green
        .{ 0.95, 0.52, 0.02 }, // amber
        .{ 0.42, 0.08, 0.90 }, // purple
        .{ 0.95, 0.22, 0.02 }, // orange
        .{ 0.02, 0.62, 0.70 }, // cyan
        .{ 0.95, 0.12, 0.42 }, // pink
    };
    if (id == snapshot.PLAYER_ID_HOST) return palette[0];
    return palette[id & 0x07];
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn emptySnapshot() snapshot.WorldSnapshot {
    return std.mem.zeroes(snapshot.WorldSnapshot);
}

fn testInputs(prev: *const snapshot.WorldSnapshot, snap: *const snapshot.WorldSnapshot, alpha: f32) ProduceInputs {
    return .{ .prev = prev, .snap = snap, .alpha = alpha, .own = .{ .before = &prev.players[0], .latest = &snap.players[0], .alpha = alpha }, .now_ns = std.time.ns_per_s, .eye = math.Vec3.zero, .body_hp = 45, .teams = null, .species = null, .sizeOf = null, .undead = false };
}

test "peerFrameInitInPlace produces an empty frame" {
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "produce on an empty snapshot emits zero instances" {
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    const snap = emptySnapshot();
    produce(&frame, testInputs(&snap, &snap, 0.0));
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "produce on a 1-player snapshot emits zero instances (slot 0 is local)" {
    // The local player always sits at slot 0; we never render them.
    // A snapshot with only the local player should therefore produce
    // an empty peer list. CLAUDE rule 11 -- positive invariant on the
    // skip rule.
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    var snap = emptySnapshot();
    snap.player_count = 1;
    snap.player_ids[0] = snapshot.PLAYER_ID_HOST;
    produce(&frame, testInputs(&snap, &snap, 0.0));
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "the viewer casts a shadow behind everyone drawn, and only while alive" {
    // The viewer sits after the peers, so the draw's count leaves them out
    // and the shadows' count does not. The peer checks the order, and the
    // half-way blend that the shadow follows the camera, not the tick.
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    var prev = emptySnapshot();
    prev.players[0].health = 100;
    prev.players[0].transform.position = math.Vec3.init(1, 2, 0.9);
    var snap = prev;
    snap.player_count = 2;
    snap.player_ids[1] = 3;
    snap.players[1].health = 100;
    snap.players[1].transform.position = math.Vec3.init(-9, 0, 0.9);
    snap.players[0].transform.position = math.Vec3.init(1.5, 2, 0.9);
    produce(&frame, testInputs(&prev, &snap, 0.5));
    try testing.expectEqual(@as(u32, 1), frame.instance_count);
    try testing.expectEqual(@as(u32, 2), frame.caster_count);
    try testing.expectApproxEqAbs(@as(f32, 1.25), frame.instances[1].centre.x(), 1e-5);

    snap.players[0].health = 0;
    produce(&frame, testInputs(&prev, &snap, 0.5));
    try testing.expectEqual(@as(u32, 1), frame.caster_count);
}

test "produce on a host + 1 peer snapshot emits one peer instance" {
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    var snap = emptySnapshot();
    snap.player_count = 2;
    snap.player_ids[0] = snapshot.PLAYER_ID_HOST;
    snap.player_ids[1] = 3; // arbitrary connection slot index
    // Peer pose: 5 m along +X, capsule centre at z = 0.9 m, looking
    // along +Y (yaw = +pi/2).
    snap.players[1].transform.position = math.Vec3.init(5, 0, 0.9);
    snap.players[1].look_yaw = std.math.pi * 0.5;
    // Pass 7.7 follow-up: alive peers carry `health > 0`. The
    // exact value doesn't matter to `produce`; any non-zero
    // sentinel suffices. We pick 100 (== `health.MAX_HP`) to
    // mirror the live writer side's at-spawn value.
    snap.players[1].health = 100;

    produce(&frame, testInputs(&snap, &snap, 0.0));
    try testing.expectEqual(@as(u32, 1), frame.instance_count);

    const inst = frame.instances[0];
    // Centre is forwarded verbatim.
    try testing.expectApproxEqAbs(@as(f32, 5.0), inst.centre.x(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.0), inst.centre.y(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.9), inst.centre.z(), 1e-6);
    // Unused lanes pinned to zero.
    try testing.expectEqual(@as(f32, 0.0), inst.centre.w());
    // cos(pi/2) ~ 0, sin(pi/2) = 1, and a standing peer has no stride.
    try testing.expectApproxEqAbs(@as(f32, 0.0), inst.facing.x(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.0), inst.facing.y(), 1e-6);
    try testing.expectEqual(@as(f32, 0.0), inst.facing.z());
    try testing.expectEqual(@as(f32, 0.0), inst.facing.w());
    // Not hit, so no flash.
    try testing.expectEqual(@as(f32, 0.0), inst.color.w());
}

test "produce skips trailing PLAYER_ID_NONE slots even within player_count" {
    // Defensive path -- if a future producer bug leaves a stale slot
    // in the visible range we want it skipped, not rendered with
    // identity orientation and the wrong colour. The visible range
    // here is `[1, 3)`; slot 1 is real, slot 2 is the (hypothetical)
    // stale slot.
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    var snap = emptySnapshot();
    snap.player_count = 3;
    snap.player_ids[0] = snapshot.PLAYER_ID_HOST;
    snap.player_ids[1] = 5;
    snap.player_ids[2] = snapshot.PLAYER_ID_NONE;
    snap.players[1].transform.position = math.Vec3.init(0, 0, 0.9);
    snap.players[1].health = 100;
    snap.players[2].transform.position = math.Vec3.init(0, 0, 0.9);
    snap.players[2].health = 100; // alive flag set; the
    // PLAYER_ID_NONE check is what should skip it, NOT the
    // dead-peer gate. CLAUDE rule 11 -- isolate each invariant.

    produce(&frame, testInputs(&snap, &snap, 0.0));
    // Only slot 1 is rendered.
    try testing.expectEqual(@as(u32, 1), frame.instance_count);
}

test "produce skips peers with health == 0 (Pass 7.7 follow-up)" {
    // Dead peers don't render -- without this gate a killed bot's
    // capsule would sit at its death position for the full
    // 8-second respawn window with no visual feedback to the
    // shooter (the user's bug report: "can't kill him"). Set up
    // two peers, one alive, one dead; expect only the alive one
    // to emit an instance.
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    var snap = emptySnapshot();
    snap.player_count = 3;
    snap.player_ids[0] = snapshot.PLAYER_ID_HOST;
    snap.player_ids[1] = 7;
    snap.player_ids[2] = 12;
    snap.players[1].transform.position = math.Vec3.init(5, 0, 0.9);
    snap.players[1].health = 100;
    snap.players[2].transform.position = math.Vec3.init(-5, 0, 0.9);
    snap.players[2].health = 0; // just-killed bot

    produce(&frame, testInputs(&snap, &snap, 0.0));

    // Only the alive peer (slot 1, id 7) is rendered.
    try testing.expectEqual(@as(u32, 1), frame.instance_count);
    // And it's the right one -- centre matches the alive peer's
    // position, not the dead one's. CLAUDE rule 11 -- positive
    // invariant on the survivor's identity.
    try testing.expectApproxEqAbs(@as(f32, 5.0), frame.instances[0].centre.x(), 1e-6);
}

test "produce with the maximum visible peers stays under the instance cap" {
    // A pathological snapshot with `MAX_PLAYERS` slots, host at 0,
    // peers at every following slot. We expect `MAX_PEER_INSTANCES`
    // emits and the assert inside `produce` to hold.
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    var snap = emptySnapshot();
    snap.player_count = limits.MAX_PLAYERS;
    snap.player_ids[0] = snapshot.PLAYER_ID_HOST;
    var i: u32 = 1;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        snap.player_ids[i] = @intCast(i);
        // Pass 7.7 follow-up: mark every peer alive so the
        // dead-peer gate doesn't filter them out. We want this
        // test to exercise the instance-cap, not the HP gate.
        snap.players[i].health = 100;
    }
    produce(&frame, testInputs(&snap, &snap, 0.0));
    try testing.expectEqual(MAX_PEER_INSTANCES, frame.instance_count);
    // CLAUDE rule 11 -- positive form on the invariant.
    try testing.expect(frame.instance_count <= MAX_PEER_INSTANCES);
}

test "colorForId is deterministic and wraps at 8" {
    // Same id -> same colour. Two ids 8 apart -> same colour. CLAUDE
    // rule 11 -- positive invariant pinned at the call site.
    const a = colorForId(3);
    const b = colorForId(3);
    try testing.expectEqual(a, b);
    const c = colorForId(3 + 8);
    try testing.expectEqual(a, c);
}

test "colorForId(PLAYER_ID_HOST) maps to a defined palette entry" {
    // The host sentinel shouldn't reach the colour picker in v1
    // (producer skips slot 0) but a future spectator camera would
    // want a stable, non-degenerate answer. The mapping shipped in
    // v1 picks palette[0].
    const c = colorForId(snapshot.PLAYER_ID_HOST);
    try testing.expect(c[0] >= 0.0 and c[0] <= 1.0);
    try testing.expect(c[1] >= 0.0 and c[1] <= 1.0);
    try testing.expect(c[2] >= 0.0 and c[2] <= 1.0);
}

test "MAX_PEER_INSTANCES matches MAX_PLAYERS - 1" {
    // The whole "one peer per snapshot slot, minus the local
    // viewer" invariant is pinned by this constant. A future
    // bump to MAX_PLAYERS that forgets to grow MAX_PEER_INSTANCES
    // would assert inside `produce`'s outer cap.
    try testing.expectEqual(@as(u32, limits.MAX_PLAYERS - 1), MAX_PEER_INSTANCES);
}

test "produce blends each peer by id, and snaps a respawn" {
    // Peer 3 sits in slot 2 of `prev` and slot 1 of `latest` (a player
    // with a lower slot left), so blending by slot would mix two
    // different players. Peer 7 moved 30 m between snapshots, which is
    // a respawn: it must appear at its new spot, not part-way across.
    var prev = emptySnapshot();
    prev.player_count = 3;
    prev.player_ids[0] = snapshot.PLAYER_ID_HOST;
    prev.player_ids[1] = 7;
    prev.player_ids[2] = 3;
    prev.players[1].transform.position = math.Vec3.init(-15, 0, 0.9);
    prev.players[1].health = 100;
    prev.players[2].transform.position = math.Vec3.init(4, 0, 0.9);
    prev.players[2].health = 100;

    var latest = emptySnapshot();
    latest.player_count = 3;
    latest.player_ids[0] = snapshot.PLAYER_ID_HOST;
    latest.player_ids[1] = 3;
    latest.player_ids[2] = 7;
    latest.players[1].transform.position = math.Vec3.init(4.08, 0, 0.9);
    latest.players[1].health = 100;
    latest.players[2].transform.position = math.Vec3.init(15, 0, 0.9);
    latest.players[2].health = 100;

    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    produce(&frame, testInputs(&prev, &latest, 0.25));
    try testing.expectEqual(@as(u32, 2), frame.instance_count);
    try testing.expectApproxEqAbs(@as(f32, 4.02), frame.instances[0].centre.x(), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 15.0), frame.instances[1].centre.x(), 1e-6);
}

test "a reload and a throw play once from what the snapshot says, and end" {
    // A client learns of both only from flags: the reload from its bit, and
    // the throw from one grenade less.
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    var snap = emptySnapshot();
    snap.player_count = 2;
    snap.player_ids[0] = snapshot.PLAYER_ID_HOST;
    snap.player_ids[1] = 4;
    snap.players[1].health = 115;
    snap.players[1].flags = snapshot.packGrenades(2);
    var inputs = testInputs(&snap, &snap, 0);
    produce(&frame, inputs);
    try testing.expectEqual(@as(f32, 0), frame.instances[0].more.x()); // Two in hand is no throw.

    snap.players[1].flags = snapshot.packGrenades(1) | snapshot.PLAYER_FLAG_RELOADING;
    produce(&frame, inputs);
    inputs.now_ns += 300 * std.time.ns_per_ms;
    produce(&frame, inputs);
    try testing.expectApproxEqAbs(0.3 / RELOAD_SECONDS, frame.instances[0].arms.z(), 1e-3);
    try testing.expectApproxEqAbs(0.3 / TOSS_SECONDS, frame.instances[0].more.x(), 1e-3);
    try testing.expectEqual(@as(f32, 0), frame.instances[0].arms.w());

    snap.players[1].flags = snapshot.packGrenades(1);
    inputs.now_ns += 300 * std.time.ns_per_ms;
    produce(&frame, inputs);
    try testing.expectEqual(@as(f32, 0), frame.instances[0].arms.z());
    try testing.expectEqual(@as(f32, 0), frame.instances[0].more.x());
}

test "a hit flashes, a kill leaves a wreck where the peer stood, then clears" {
    // Drives one peer through hit, death and respawn using only health,
    // which is all a client sees. The dead slot also moves, because the
    // wreck must stay at the spot of the kill.
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    var snap = emptySnapshot();
    snap.player_count = 2;
    snap.player_ids[0] = snapshot.PLAYER_ID_HOST;
    snap.player_ids[1] = 4;
    snap.players[1].transform.position = math.Vec3.init(6, 0, 0.9);
    snap.players[1].health = 115;
    var inputs = testInputs(&snap, &snap, 0);
    produce(&frame, inputs);
    try testing.expectEqual(@as(f32, 0), frame.instances[0].color.w());

    snap.players[1].health = 60;
    inputs.now_ns += 10 * std.time.ns_per_ms;
    produce(&frame, inputs);
    try testing.expectEqual(@as(f32, 1), frame.instances[0].color.w());
    try testing.expectEqual(@as(f32, 1), frame.instances[0].push.w()); // Still shielded.

    snap.players[1].health = 0;
    snap.players[1].transform.position = math.Vec3.init(-20, 0, 0.9);
    inputs.now_ns += 10 * std.time.ns_per_ms;
    produce(&frame, inputs);
    inputs.now_ns += 500 * std.time.ns_per_ms;
    produce(&frame, inputs);
    try testing.expectEqual(@as(u32, 1), frame.instance_count);
    try testing.expectApproxEqAbs(@as(f32, 6), frame.instances[0].centre.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), frame.instances[0].centre.w(), 1e-3);
    try testing.expect(frame.instances[0].push.x() > 1); // Away from the eye at the origin.

    inputs.now_ns += 1200 * std.time.ns_per_ms;
    produce(&frame, inputs);
    try testing.expectEqual(@as(u32, 0), frame.instance_count);

    snap.players[1].health = 115;
    produce(&frame, inputs);
    try testing.expectEqual(@as(u32, 1), frame.instance_count);
    try testing.expectEqual(@as(f32, 0), frame.instances[0].centre.w());
}
