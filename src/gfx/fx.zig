//! FX pass producer + buffer management — Phase 7 Pass 7.4.
//!
//! What's in here
//! --------------
//!   * `FxFrame`     — per-frame instance list (CPU-side staging).
//!   * `FxBuffers`   — one-`MTLBuffer`-per-in-flight-frame ring used to
//!                     hand the instance list to the GPU.
//!   * `produce`     — read the published `WorldSnapshot` + camera
//!                     state, build the instance list (decals +
//!                     tracers), age-fade alphas.
//!   * `uploadFrame` — copy the staged instances into the active
//!                     GPU buffer slot.
//!
//! Why one GPU slot per in-flight frame
//! ------------------------------------
//! The swap chain can have at most `MAX_DRAWABLES` frames in flight
//! (each holds a drawable under display sync), so we keep exactly that
//! many instance-buffer slots and index them `frame_index %
//! MAX_DRAWABLES`. That makes the slot the CPU writes provably one the
//! GPU is no longer using: to acquire frame N+1's drawable, frame
//! N+1-MAX_DRAWABLES's drawable must already have scanned out and freed
//! (only `MAX_DRAWABLES` exist), and its GPU reads completed with it —
//! and that is the only older frame sharing N+1's slot. The
//! `MAX_FRAMES_IN_FLIGHT = 1` gate makes it stricter still: frame N's
//! GPU work has completed before frame N+1 writes any slot. CLAUDE rule 22: allocation/deallocation pairs are visually
//! grouped at the call site (`engine.zig`).
//!
//! Why CPU staging instead of writing straight into the GPU buffer
//! ---------------------------------------------------------------
//! The producer needs to know `instance_count` *after* it walks
//! decals/tracers to issue the draw call. With staged
//! storage we can also short-circuit (don't `setVertexBuffer:` if
//! count is zero \u2014 Metal validation rejects a draw with
//! `instanceCount = 0`). And the CPU staging buffer is in regular
//! Zig memory; no GPU sync needed for testing.
//!
//! Lifetime fade
//! -------------
//! Decals fade slowly (`FX_DECAL_FADE_TICKS = 3840` ≈ 30 s at 128
//! Hz). Tracers fade fast (`FX_TRACER_LIFETIME_TICKS = 20` ticks
//! ≈ 156 ms at 128 Hz). The muzzle flash is **not** an FX pass concern — it
//! ships as a fullscreen HUD overlay (see `gfx/hud.zig`).
//! Rationale: a billboard quad at the eye reads as a literal
//! orange square (it's a flat-shaded rect with the player's
//! camera-aligned basis), which is the opposite of the
//! "bang then fade" feel a screen-wide tint produces. The fade
//! tracking also wants a render-side clock (independent of
//! `PLAYER_FLAG_FIRING`'s 1-tick sim semantic), which is cheap to
//! own on the HUD producer.
//!
//! Allocation discipline (CLAUDE rule 2)
//! -------------------------------------
//! Every per-frame allocation is in a fixed-cap pool sized at init
//! time. The `FxFrame.instances` array is inline (`[MAX_FX_INSTANCES]`),
//! the GPU buffers are allocated once at engine init and reused.

const std = @import("std");
const assert = std.debug.assert;

const grenade = @import("../sim/systems/grenade.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const peer_colors = @import("peers.zig");
const shaders = @import("shaders.zig");
const snapshot = @import("../core/snapshot.zig");
const teams = @import("../sim/teams.zig");

// =============================================================================
// Public caps + tunables
// =============================================================================

/// Total FX instance cap per frame. Sized as the sum of the
/// worst-case draw counts for decals + tracers + hit sparks.
/// CLAUDE rule 4 — cap everything.
///
/// Layout:
///   * up to `MAX_DECALS` decal quads
///   * up to `MAX_TRACERS` tracer quads
///   * up to `MAX_HIT_SPARKS` hit flashes, each with its spray
///   * up to one kill burst per other player
///   * up to `MAX_PROJECTILES` grenades or blasts
///   * up to `MAX_MAP_UPDRAFTS` lifts
pub const MAX_FX_INSTANCES: u32 =
    limits.MAX_DECALS + limits.MAX_TRACERS + limits.MAX_HIT_SPARKS * (1 + HIT_SPRAY_COUNT) +
    (limits.MAX_PLAYERS - 1) * (1 + KILL_SPRAY_COUNT) + limits.MAX_PROJECTILES * BLAST_INSTANCES +
    limits.MAX_MAP_UPDRAFTS * UPDRAFT_STREAKS + 1; // The smoke of every blast.

/// Drawn into the smoke's own image (`gfx/smoke.zig`).
const MAX_PUFFS: u32 = limits.MAX_PROJECTILES * BLAST_PUFF_COUNT;

/// Glowing streaks thrown off by one hit, and by a kill.
const HIT_SPRAY_COUNT: u32 = 8;
const KILL_SPRAY_COUNT: u32 = 28;
const HIT_SPRAY_SECONDS: f32 = 0.30;
const KILL_SPRAY_SECONDS: f32 = 0.60;
/// The white flash at the heart of a kill.
const KILL_FLASH_SECONDS: f32 = 0.14;
const KILL_FLASH_RADIUS_M: f32 = 1.1;

const BLAST_SPRAY_COUNT: u32 = 56;
const BLAST_SPRAY_SECONDS: f32 = 0.75;
const BLAST_FLASH_SECONDS: f32 = 0.12;
const BLAST_FLASH_RADIUS_M: f32 = 4.5;
/// The light it throws on the walls and floor around it.
const BLAST_GLOW_SECONDS: f32 = 0.50;
const BLAST_GLOW_RADIUS_M: f32 = 11;
/// The shell and the ring on the ground grow to the exact edge of the
/// damage, so a player can see whether they stood too close.
const BLAST_SHELL_SECONDS: f32 = 0.24;
const BLAST_RING_SECONDS: f32 = 0.45;
/// Balls of fire that cool to smoke and drift up. A few large ones do the
/// work of many.
const BLAST_PUFF_COUNT: u32 = 8;
/// A puff thins out as it nears the eye, and is gone at half this distance.
const PUFF_NEAR_M: f32 = 2.4;
const BLAST_PUFF_SECONDS: f32 = 1.45;
const BLAST_FIRE_SECONDS: f32 = 0.42;
/// Dark lumps of the roof.
const BLAST_CHUNK_COUNT: u32 = 12;
const BLAST_CHUNK_SECONDS: f32 = 0.90;
/// Everything above but the puffs, with one flash, glow, shell and ring.
const BLAST_INSTANCES: u32 = 4 + BLAST_SPRAY_COUNT + BLAST_CHUNK_COUNT;
/// Streaks that climb a lift, in the yellow that marks every way up. Slower
/// than a rider, or they would flicker.
const UPDRAFT_STREAKS: u32 = 18;
const UPDRAFT_STREAK_M_S: f32 = 3.5;
const UPDRAFT_STREAK_WIDTH_M: f32 = 0.07;
const UPDRAFT_COLOR = [3]f32{ 1.0, 0.55, 0.03 };
/// Larger than the ball that bounces, to be seen coming.
const GRENADE_RADIUS_M: f32 = 0.13;
const GRENADE_TRAIL_SECONDS: f32 = 0.13;

comptime {
    const shown_s = @as(f32, grenade.BURST_TICKS) / limits.SIM_HZ;
    assert(BLAST_PUFF_SECONDS <= shown_s);
    assert(BLAST_CHUNK_SECONDS <= shown_s);
    assert(BLAST_SPRAY_SECONDS <= shown_s);
    // A ball on its way takes two, so a blast is the busier of the two.
    assert(BLAST_INSTANCES > 2);
}

/// One GPU buffer slot per in-flight frame. Matches `MAX_DRAWABLES`
/// (the max frames the swap chain has in flight) so the slot the CPU
/// writes for frame N+1 is never one the GPU is still draining — see
/// the "Why one GPU slot per in-flight frame" note in the file header.
pub const FX_INFLIGHT_SLOTS: u32 = limits.MAX_DRAWABLES;

/// Decal fade duration in ticks. At 128 Hz, 3840 ticks = 30 seconds
/// \u2014 longer than a typical CS round, so the FX producer rarely
/// has to skip "expired" decals; the ring's FIFO eviction handles
/// the rest.
pub const FX_DECAL_FADE_TICKS: u32 = 30 * limits.SIM_HZ;

/// Tracer lifetime in ticks. 20 ticks at 128 Hz ≈ 156 ms —
/// comfortably long enough to track with the eye between the
/// muzzle and the contact point. The original 3-tick (~23 ms)
/// dwell was below the eye's persistence threshold at 120 Hz
/// render and read as "barely there"; 12 ticks (~94 ms) was the
/// previous value, still easy to miss when the fullscreen muzzle
/// flash washed the same frame. Actual CS:GO tracers persist
/// ~80–150 ms, so 156 ms sits just past the top of spec for a
/// clearly-visible streak. After this many ticks the FX producer
/// skips the entry; the ring still holds it (FIFO eviction
/// handles cleanup) but render no longer draws it.
pub const FX_TRACER_LIFETIME_TICKS: u32 = 20;

/// Hit-spark lifetime in ticks. 12 ticks at 128 Hz ≈ 94 ms — long
/// enough to register as a distinct "connected!" pop at 120 Hz
/// render (≈11 frames), short enough that a strafing opponent
/// (~6 m/s) has only drifted ~0.5 m by the time it fades, so the
/// world-space flash still reads as "on the body" rather than
/// trailing behind. Deliberately shorter than the tracer's 20
/// ticks: a tracer is a streak the eye follows, a spark is an
/// instantaneous impact. After this many ticks the FX producer
/// skips the entry (the ring's FIFO eviction handles cleanup).
pub const FX_HIT_SPARK_LIFETIME_TICKS: u32 = 12;

// =============================================================================
// FxFrame
// =============================================================================

/// Per-frame FX instance staging. Owned inline by the engine. The
/// renderer reads `instances[0..instance_count]` and the rest of
/// the array is undefined.
///
/// About 500 KiB at the caps, inside the heap-allocated engine. Only the
/// live instances are copied to the GPU, usually a few hundred.
pub const FxFrame = struct {
    instances: [MAX_FX_INSTANCES]shaders.FxInstance,
    instance_count: u32,
    puffs: [MAX_PUFFS]shaders.FxInstance,
    puff_count: u32,
    /// The instance that shows the puffs. Only meaningful while there are any.
    smoke_index: u32,
    /// Where the instances are seen from, for the shader's uniforms.
    eye: math.Vec3,
};

/// Initialise an empty FX frame. Out-pointer per CLAUDE rule 13.
pub fn fxFrameInitInPlace(self: *FxFrame) void {
    self.instance_count = 0;
    self.puff_count = 0;
    self.smoke_index = 0;
    self.eye = math.Vec3.zero;
    // `instances` left undefined \u2014 `produce` overwrites every slot
    // it uses before bumping the count.
}

// =============================================================================
// FxBuffers (one-MTLBuffer-per-in-flight-frame ring)
// =============================================================================

/// `FX_INFLIGHT_SLOTS` `MTLBuffer` handles + per-buffer capacity. Each
/// buffer holds every instance and every puff at their caps; we
/// pick one slot per frame via `frame_index % FX_INFLIGHT_SLOTS`.
pub const FxBuffers = struct {
    /// Shared-storage `MTLBuffer`s, one per inflight frame.
    buffers: [FX_INFLIGHT_SLOTS]objc.Id,
    /// Bytes per buffer. Pinned at init; the writer asserts it.
    capacity_bytes: u32,
};

/// Allocate the per-in-flight-frame MTLBuffer ring. Each buffer is
/// allocated empty; per-frame the CPU writes the staged instances
/// in via the buffer's `contents` pointer.
///
/// `noinline` per CLAUDE rule 14 \u2014 the function pulls in three
/// `objc_msgSend` calls; inlining would bloat the engine's init.
pub noinline fn fxBuffersInitInPlace(self: *FxBuffers, device: objc.Id) void {
    assert(device != null);

    const cap: u32 = (MAX_FX_INSTANCES + MAX_PUFFS) * @sizeOf(shaders.FxInstance);
    self.capacity_bytes = cap;

    const new_buffer_with_length = objc.sel("newBufferWithLength:options:");
    const shared: c_ulong = @backingInt(metal_api.MTLResourceOptions.storage_mode_shared);

    var i: u32 = 0;
    while (i < FX_INFLIGHT_SLOTS) : (i += 1) {
        self.buffers[i] = objc.msg(objc.Id, device, new_buffer_with_length, .{
            @as(c_ulong, cap),
            shared,
        });
        assert(self.buffers[i] != null);
    }
}

/// Pick the GPU buffer slot for this frame and copy the staged
/// instances into it, with the puffs right behind them. Returns the buffer that the caller should
/// bind via `setVertexBuffer:`. Returns `null` when the frame has
/// no instances \u2014 the caller skips the draw entirely.
///
/// CLAUDE rule 11: positive invariant. Returns the buffer when
/// "we have something to draw"; null when "we don't" \u2014 caller
/// chooses how to handle the empty case.
pub fn fxBuffersUpload(
    self: *const FxBuffers,
    frame_index: u64,
    frame: *const FxFrame,
) ?objc.Id {
    if (frame.instance_count == 0) return null;
    assert(frame.instance_count <= MAX_FX_INSTANCES);

    const slot: u32 = @intCast(frame_index % @as(u64, FX_INFLIGHT_SLOTS));
    const buffer = self.buffers[slot];
    assert(buffer != null);

    assert(frame.puff_count <= MAX_PUFFS);
    assert((frame.instance_count + frame.puff_count) * @sizeOf(shaders.FxInstance) <= self.capacity_bytes);

    // `contents` returns the CPU-visible pointer for shared-mode
    // buffers. On Apple Silicon's unified memory this is the same
    // physical page the GPU reads from, so the copy is one
    // 64 B-aligned memcpy with no pipeline barrier needed.
    const contents: ?*anyopaque = objc.msg0(?*anyopaque, buffer, objc.sel("contents"));
    assert(contents != null);

    const target: [*]shaders.FxInstance = @ptrCast(@alignCast(contents.?));
    @memcpy(target, frame.instances[0..frame.instance_count]);
    @memcpy(target + frame.instance_count, frame.puffs[0..frame.puff_count]);

    return buffer;
}

// =============================================================================
// Produce
// =============================================================================

/// Inputs to `produce`. Bundled per CLAUDE rule 9 because the
/// positional list would have 6+ args by Pass 7.4 \u2014 trivially
/// scrambled. Half are world-space basis vectors; mixing camera-up
/// and world-up is exactly the kind of bug this struct prevents.
pub const ProduceInputs = struct {
    /// Latest published snapshot. Read-only; the producer never
    /// mutates the snapshot.
    snap: *const snapshot.WorldSnapshot,
    /// Render-side eye position (lerped between snapshots). Tracers
    /// derive their billboard up-axis from `(midpoint - eye)`, so
    /// the streak stays edge-on to the camera regardless of view
    /// angle. The muzzle flash, which previously needed the full
    /// camera basis here, lives in the HUD pass now.
    eye: math.Vec3,
    /// Progress from `snap` toward the next tick, so sparks move smoothly
    /// when frames and ticks do not line up.
    alpha: f32,
    /// This frame's peers. Those with a death time get a kill burst.
    peers: []const shaders.PeerInstance,
    /// Gives grenades the colour of their side. Null without teams.
    teams: ?*const teams.Teams,
    /// From the sim's muzzle to the barrel as drawn, for the viewer's own
    /// tracers. Not zero while aiming (`viewmodel.barrelShift`).
    barrel_shift: math.Vec3,
    /// The map's lifts.
    updrafts: []const math.AABB,
};

/// Build the per-frame instance list. Reads decals + tracers from
/// the snapshot. Writes them into
/// `frame.instances[0..frame.instance_count]`.
///
/// Order of slot allocation:
///   1. Decals first (largest count, oldest-first iteration order).
///   2. Tracers second (drawn on top of decals so a fresh tracer
///      streak isn't punched out by an older overlapping decal).
///
/// CLAUDE rule 5 (70-line limit): the body delegates to two
/// helpers, one per FX kind. Each helper takes primitive args
/// (CLAUDE rule 20) so the compiler can keep the eye position in
/// registers across the loop.
pub fn produce(frame: *FxFrame, inputs: ProduceInputs) void {
    frame.instance_count = 0;
    frame.puff_count = 0;
    frame.eye = inputs.eye;

    appendDecals(frame, inputs.snap, inputs.eye);
    appendUpdrafts(frame, &inputs);
    appendTracers(frame, inputs.snap, inputs.eye, inputs.barrel_shift);
    // Hit sparks last so they draw on top of any overlapping decal
    // or tracer — the "I connected" flash should never be punched
    // out by an older effect sharing the same pixels.
    appendHitSparks(frame, inputs);
    appendKills(frame, inputs.peers, inputs.eye);
    appendProjectiles(frame, &inputs);

    assert(frame.instance_count <= MAX_FX_INSTANCES);
}

// =============================================================================
// Internals -- decals
// =============================================================================

/// Walk the snapshot's `decals[0..decal_count]` and emit one
/// camera-facing quad per decal. The shader paints the hole on whatever
/// surfaces lie behind the quad, so it needs no surface normal here.
fn appendDecals(frame: *FxFrame, snap: *const snapshot.WorldSnapshot, eye: math.Vec3) void {
    assert(snap.decal_count <= limits.MAX_DECALS);

    const tick_now: u32 = @intCast(snap.tick & 0xFFFF_FFFF);
    var i: u32 = 0;
    while (i < snap.decal_count) : (i += 1) {
        const d = &snap.decals[i];
        assert(d.radius_metres > 0);

        // Age-fade. The ring's FIFO eviction means we *can* see
        // entries with `tick_spawned > tick_now` after the u32 wraps
        // (~388 days at 128 Hz) \u2014 unrealistic for v1, but the math
        // handles it via saturating subtraction.
        const age = if (tick_now >= d.tick_spawned) tick_now - d.tick_spawned else 0;
        if (age >= FX_DECAL_FADE_TICKS) continue;

        const fade: f32 = 1.0 - @as(f32, @floatFromInt(age)) /
            @as(f32, @floatFromInt(FX_DECAL_FADE_TICKS));

        const axes = facingAxes(eye, d.position);
        const side_length = d.radius_metres * 2.0;

        const color = unpackRgbaWithFade(d.color, fade);

        appendInstance(frame, .{
            .center = math.Vec4.fromVec3(d.position, @backingInt(shaders.FxShape.hole)),
            .axis_u = math.Vec4.fromVec3(axes[0], side_length),
            .axis_v = math.Vec4.fromVec3(axes[1], side_length),
            .color = color,
        });
    }
}

/// Each streak is a formula of its number and the time, so nothing is
/// stored between frames.
fn appendUpdrafts(frame: *FxFrame, inputs: *const ProduceInputs) void {
    assert(inputs.updrafts.len <= limits.MAX_MAP_UPDRAFTS);
    // In doubles, or the streaks would stutter after an hour.
    const now_s = (@as(f64, @floatFromInt(inputs.snap.tick)) + inputs.alpha) / limits.SIM_HZ;
    for (inputs.updrafts, 0..) |*column, column_index| for (0..UPDRAFT_STREAKS) |index| {
        const seed = @as(u32, @intCast(column_index)) *% 1543 +% @as(u32, @intCast(index)) *% 4;
        const size = column.max.sub(column.min);
        const length = 0.5 + 0.7 * unitHash(seed);
        const climb = size.z() / (UPDRAFT_STREAK_M_S * (0.7 + 0.6 * unitHash(seed +% 1)));
        const share: f32 = @floatCast(@mod(now_s / climb + unitHash(seed), 1));
        const middle = column.min.add(math.Vec3.init(
            size.x() * (0.08 + 0.84 * unitHash(seed +% 2)),
            size.y() * (0.08 + 0.84 * unitHash(seed +% 3)),
            length / 2 + share * size.z(),
        ));
        const side = math.Vec3.z_axis.cross(middle.sub(inputs.eye));
        appendInstance(frame, .{
            .center = math.Vec4.fromVec3(middle, @backingInt(shaders.FxShape.wisp)),
            .axis_u = math.Vec4.fromVec3(math.Vec3.z_axis, length),
            .axis_v = math.Vec4.fromVec3(if (side.length() > 1e-4) side.normalize() else math.Vec3.x_axis, UPDRAFT_STREAK_WIDTH_M),
            .color = math.Vec4.init(UPDRAFT_COLOR[0], UPDRAFT_COLOR[1], UPDRAFT_COLOR[2], 0.85 * @sin(share * std.math.pi)),
        });
    };
}

// =============================================================================
// Internals -- tracers
// =============================================================================

/// Walk the snapshot's `tracers[0..tracer_count]` and emit one
/// billboarded quad per live tracer. The streak is drawn as an
/// elongated quad whose long axis is the (origin -> end) ray and
/// whose short axis is perpendicular to both the streak and the
/// view direction (so the streak is always "edge-on" toward the
/// camera).
fn appendTracers(
    frame: *FxFrame,
    snap: *const snapshot.WorldSnapshot,
    eye: math.Vec3,
    barrel_shift: math.Vec3,
) void {
    assert(snap.tracer_count <= limits.MAX_TRACERS);
    assert(barrel_shift.isFinite());

    const tick_now: u32 = @intCast(snap.tick & 0xFFFF_FFFF);
    var i: u32 = 0;
    while (i < snap.tracer_count) : (i += 1) {
        const t = &snap.tracers[i];
        assert(t.radius_metres > 0);

        const age = if (tick_now >= t.tick_spawned) tick_now - t.tick_spawned else 0;
        if (age >= FX_TRACER_LIFETIME_TICKS) continue;

        const fade: f32 = 1.0 - @as(f32, @floatFromInt(age)) /
            @as(f32, @floatFromInt(FX_TRACER_LIFETIME_TICKS));

        // Streak axis = origin -> end. Skip degenerate (origin == end).
        const origin = if (t.from_viewer != 0) t.origin.add(barrel_shift) else t.origin;
        const streak = t.end.sub(origin);
        const streak_len_sq = math.Vec3.lengthSquared(streak);
        if (streak_len_sq < 1.0e-8) continue;
        const streak_len = std.math.sqrt(streak_len_sq);
        const streak_dir = streak.scale(1.0 / streak_len);

        // Billboard up-axis: perpendicular to both the streak and
        // the view direction (eye -> midpoint). For a tracer
        // viewed end-on the cross is near-zero; we fall back to
        // an orthogonal axis in that case.
        const midpoint = origin.add(streak.scale(0.5));
        const view_dir_raw = midpoint.sub(eye);
        const view_dir_len_sq = math.Vec3.lengthSquared(view_dir_raw);
        const billboard_v_raw = if (view_dir_len_sq > 1.0e-8)
            math.Vec3.cross(streak_dir, view_dir_raw)
        else
            orthogonalAxis(streak_dir);
        const bb_len_sq = math.Vec3.lengthSquared(billboard_v_raw);
        const billboard_v = if (bb_len_sq > 1.0e-8)
            billboard_v_raw.scale(1.0 / std.math.sqrt(bb_len_sq))
        else
            orthogonalAxis(streak_dir);

        const thickness = t.radius_metres * 2.0;
        const color = unpackRgbaWithFade(t.color, fade);

        appendInstance(frame, .{
            .center = math.Vec4.fromVec3(midpoint, @backingInt(shaders.FxShape.streak)),
            .axis_u = math.Vec4.fromVec3(streak_dir, streak_len),
            .axis_v = math.Vec4.fromVec3(billboard_v, thickness),
            .color = color,
        });
    }
}

// =============================================================================
// Internals -- hit sparks
// =============================================================================

/// Walk the snapshot's `hit_sparks[0..hit_spark_count]` and emit one
/// *camera-facing* quad per live spark — the impact flash on an
/// opponent the local player struck. Unlike decals (surface-aligned)
/// and tracers (streak-aligned), a spark always faces the camera so
/// it reads as a bright pop regardless of view angle: both quad axes
/// lie in the plane perpendicular to the view direction
/// (`eye -> spark`).
fn appendHitSparks(frame: *FxFrame, inputs: ProduceInputs) void {
    const snap = inputs.snap;
    assert(snap.hit_spark_count <= limits.MAX_HIT_SPARKS);
    assert(inputs.alpha >= 0);

    const tick_now: u32 = @intCast(snap.tick & 0xFFFF_FFFF);
    var i: u32 = 0;
    while (i < snap.hit_spark_count) : (i += 1) {
        const s = &snap.hit_sparks[i];
        assert(s.radius_metres > 0);

        const age = if (tick_now >= s.tick_spawned) tick_now - s.tick_spawned else 0;
        const age_s = (@as(f32, @floatFromInt(age)) + inputs.alpha) / limits.SIM_HZ;
        appendSpray(frame, .{
            .origin = s.position,
            .push = s.normal.scale(2.5),
            .color = unpackRgbaWithFade(s.color, 1),
            .speed = 5.0,
            .age_s = age_s,
            .life_s = HIT_SPRAY_SECONDS,
            .count = HIT_SPRAY_COUNT,
            .seed = s.tick_spawned,
        }, inputs.eye);
        if (age >= FX_HIT_SPARK_LIFETIME_TICKS) continue;

        const fade: f32 = 1.0 - @as(f32, @floatFromInt(age)) /
            @as(f32, @floatFromInt(FX_HIT_SPARK_LIFETIME_TICKS));
        appendFlash(frame, .{ .position = s.position, .radius_metres = s.radius_metres, .color = unpackRgbaWithFade(s.color, fade) }, inputs.eye);
    }
}

/// A flash and a wide spray for every peer killed moments ago.
fn appendKills(frame: *FxFrame, peers: []const shaders.PeerInstance, eye: math.Vec3) void {
    assert(peers.len < limits.MAX_PLAYERS);
    assert(eye.isFinite());
    for (peers, 0..) |*peer, index| {
        const age_s = peer.centre.w();
        if (age_s == 0) continue;
        const centre = math.Vec3.init(peer.centre.x(), peer.centre.y(), peer.centre.z());
        const color = math.Vec4.init(peer.color.x(), peer.color.y(), peer.color.z(), 1);
        appendSpray(frame, .{
            .origin = centre,
            .push = math.Vec3.init(peer.push.x(), peer.push.y(), 2.0),
            .color = color,
            .speed = 8.0,
            .age_s = age_s,
            .life_s = KILL_SPRAY_SECONDS,
            .count = KILL_SPRAY_COUNT,
            .seed = @intCast(index),
        }, eye);
        if (age_s >= KILL_FLASH_SECONDS) continue;
        const fade = 1.0 - age_s / KILL_FLASH_SECONDS;
        appendFlash(frame, .{
            .position = centre,
            .radius_metres = KILL_FLASH_RADIUS_M * (1.3 - 0.8 * fade),
            .color = math.Vec4.init(color.x(), color.y(), color.z(), fade),
        }, eye);
    }
}

/// Grenades on their way, and blasts.
fn appendProjectiles(frame: *FxFrame, inputs: *const ProduceInputs) void {
    const snap = inputs.snap;
    assert(snap.projectile_count <= limits.MAX_PROJECTILES);
    var blasts: [limits.MAX_PROJECTILES]Blast = undefined;
    var blast_count: u32 = 0;
    for (snap.projectiles[0..snap.projectile_count], 0..) |*shown, index| {
        const rgb: [3]f32 = if (inputs.teams) |table|
            peer_colors.sideColor(table.sides[shown.owner_slot])
        else
            .{ 1.0, 0.62, 0.05 };
        const color = math.Vec4.init(rgb[0], rgb[1], rgb[2], 1);
        if (shown.state == .burst) {
            const age_s = (@as(f32, @floatFromInt(shown.ticks)) + inputs.alpha) / limits.SIM_HZ;
            blasts[blast_count] = .{ .at = shown.position, .color = color, .age_s = age_s, .seed = @intCast(index) };
            blast_count += 1;
        } else appendGrenade(frame, shown, color, inputs);
    }
    appendBlasts(frame, blasts[0..blast_count], inputs.eye);
    assert(frame.instance_count <= MAX_FX_INSTANCES);
}

/// A lit ball with a trail. It blinks once the fuse burns, faster near the
/// end.
fn appendGrenade(frame: *FxFrame, shown: *const snapshot.ProjectileSnapshot, color: math.Vec4, inputs: *const ProduceInputs) void {
    assert(shown.state != .burst);
    assert(shown.velocity.isFinite());
    const at = shown.position.add(shown.velocity.scale(inputs.alpha / limits.SIM_HZ));
    const period: u32 = if (shown.ticks > limits.SIM_HZ / 3) 24 else 10;
    const blink = shown.state == .lit and shown.ticks % period < period / 2;
    const speed = shown.velocity.length();
    if (speed > 2) {
        const along = shown.velocity.scale(1 / speed);
        const middle = at.sub(shown.velocity.scale(0.5 * GRENADE_TRAIL_SECONDS));
        const side = along.cross(middle.sub(inputs.eye));
        appendInstance(frame, .{
            .center = math.Vec4.fromVec3(middle, @backingInt(shaders.FxShape.streak)),
            .axis_u = math.Vec4.fromVec3(along, speed * GRENADE_TRAIL_SECONDS),
            .axis_v = math.Vec4.fromVec3(if (side.length() > 1e-4) side.normalize() else orthogonalAxis(along), 0.07),
            .color = math.Vec4.init(color.x(), color.y(), color.z(), 0.7),
        });
    }
    appendFacing(frame, .ball, at, GRENADE_RADIUS_M, if (blink) math.Vec4.init(1, 1, 1, 1) else color, inputs.eye);
}

const Blast = struct { at: math.Vec3, color: math.Vec4, age_s: f32, seed: u32 };

/// Drawn back to front: the light on the walls, the waves, the smoke, and
/// what flies out of it. All smoke goes in one image, so each step is done
/// for every blast before the next.
fn appendBlasts(frame: *FxFrame, blasts: []const Blast, eye: math.Vec3) void {
    assert(blasts.len <= limits.MAX_PROJECTILES);
    assert(frame.puff_count == 0);
    for (blasts) |*blast| {
        assert(blast.age_s >= 0);
        assert(blast.at.isFinite());
        appendLight(frame, blast, eye);
        appendWaves(frame, blast, eye);
        appendPuffs(frame, blast, heartOf(blast), eye);
    }
    if (frame.puff_count > 0) {
        frame.smoke_index = frame.instance_count;
        // `placeSmoke` fills in where, once the camera's matrix is known.
        appendInstance(frame, .{
            .center = math.Vec4.init(0, 0, 0, @backingInt(shaders.FxShape.smoke)),
            .axis_u = math.Vec4.zero,
            .axis_v = math.Vec4.zero,
            .color = math.Vec4.zero,
        });
    }
    for (blasts) |*blast| appendDebris(frame, blast, eye);
}

/// Everything but the scorch starts knee high, or the floor would hide half
/// of the fire and catch none of the light.
fn heartOf(blast: *const Blast) math.Vec3 {
    assert(blast.at.isFinite());
    return blast.at.add(math.Vec3.init(0, 0, 0.6));
}

/// Fit the smoke's one instance around every puff on the screen, so that a
/// distant blast does not cost a screenful. Returns how far away the middle
/// of the smoke is, for `FxUniforms.smoke`.
pub fn placeSmoke(frame: *FxFrame, view_proj: *const math.Mat4) f32 {
    assert(frame.puff_count <= MAX_PUFFS);
    if (frame.puff_count == 0) return 0;
    const shown = &frame.instances[frame.smoke_index];
    assert(shown.center.w() == @backingInt(shaders.FxShape.smoke));
    var low = [2]f32{ 1, 1 };
    var high = [2]f32{ -1, -1 };
    var away: f32 = 0;
    for (frame.puffs[0..frame.puff_count]) |*puff| {
        away += @max(view_proj.mulVec4(math.Vec4.fromVec3(puff.center.xyz(), 1)).w(), 0);
        var behind: u32 = 0;
        for (0..4) |corner| {
            const across = puff.axis_u.xyz().scale(puff.axis_u.w() * @as(f32, if (corner & 1 == 0) -0.5 else 0.5));
            const up = puff.axis_v.xyz().scale(puff.axis_v.w() * @as(f32, if (corner & 2 == 0) -0.5 else 0.5));
            const clip = view_proj.mulVec4(math.Vec4.fromVec3(puff.center.xyz().add(across).add(up), 1));
            if (clip.w() < 0.05) {
                behind += 1;
                continue;
            }
            for (&low, &high, [2]f32{ clip.x(), clip.y() }) |*least, *most, at| {
                least.* = @min(least.*, @max(at / clip.w(), -1));
                most.* = @max(most.*, @min(at / clip.w(), 1));
            }
        }
        // It passes the eye, so it could be anywhere.
        if (behind > 0 and behind < 4) {
            low = .{ -1, -1 };
            high = .{ 1, 1 };
        }
    }
    if (low[0] >= high[0] or low[1] >= high[1]) {
        // Out of sight. The empty instance draws nothing.
        frame.puff_count = 0;
        return 0;
    }
    shown.center = math.Vec4.init((low[0] + high[0]) / 2, (low[1] + high[1]) / 2, 0, shown.center.w());
    shown.axis_u = math.Vec4.init(1, 0, 0, high[0] - low[0]);
    shown.axis_v = math.Vec4.init(0, 1, 0, high[1] - low[1]);
    return away / @as(f32, @floatFromInt(frame.puff_count));
}

/// Whether smoke or light needs the scene's depth copied (`fx_msl`). Runs
/// after `placeSmoke`, which drops smoke that is out of sight.
pub fn copiesDepths(frame: *const FxFrame) bool {
    assert(frame.instance_count <= MAX_FX_INSTANCES);
    assert(frame.puff_count <= MAX_PUFFS);
    if (frame.puff_count > 0) return true;
    for (frame.instances[0..frame.instance_count]) |*instance| {
        if (instance.center.w() == @backingInt(shaders.FxShape.glow)) return true;
    }
    return false;
}

fn appendLight(frame: *FxFrame, blast: *const Blast, eye: math.Vec3) void {
    assert(blast.age_s >= 0);
    assert(eye.isFinite());
    if (blast.age_s < BLAST_GLOW_SECONDS) {
        const fade = 1 - blast.age_s / BLAST_GLOW_SECONDS;
        appendFacing(frame, .glow, heartOf(blast), BLAST_GLOW_RADIUS_M, math.Vec4.init(1.0, 0.42, 0.08, 0.95 * fade * fade), eye);
    }
}

/// What flies out of the smoke, and the flash.
fn appendDebris(frame: *FxFrame, blast: *const Blast, eye: math.Vec3) void {
    assert(blast.age_s >= 0);
    assert(eye.isFinite());
    const heart = heartOf(blast);
    appendChunks(frame, heart, blast.age_s, blast.seed, eye);
    appendSpray(frame, .{
        .origin = heart,
        .push = math.Vec3.init(0, 0, 5),
        .color = blast.color,
        .speed = 21,
        .age_s = blast.age_s,
        .life_s = BLAST_SPRAY_SECONDS,
        .count = BLAST_SPRAY_COUNT,
        .seed = blast.seed +% 31,
    }, eye);
    if (blast.age_s < BLAST_FLASH_SECONDS) {
        const fade = 1 - blast.age_s / BLAST_FLASH_SECONDS;
        appendFacing(frame, .spark, heart, BLAST_FLASH_RADIUS_M * (1.2 - 0.5 * fade), math.Vec4.init(1.0, 0.75, 0.35, fade), eye);
    }
}

/// The shell in the air and the ring along the ground, both in the colour
/// of the thrower's side.
fn appendWaves(frame: *FxFrame, blast: *const Blast, eye: math.Vec3) void {
    assert(eye.isFinite());
    const color = blast.color;
    if (blast.age_s < BLAST_SHELL_SECONDS) {
        const rest = 1 - blast.age_s / BLAST_SHELL_SECONDS;
        const size = grenade.BLAST_RADIUS_M * easedOut(1 - rest);
        if (size > 0.05) appendFacing(frame, .shell, blast.at, size, math.Vec4.init(color.x(), color.y(), color.z(), 0.8 * rest), eye);
    }
    if (blast.age_s < BLAST_RING_SECONDS) {
        const rest = 1 - blast.age_s / BLAST_RING_SECONDS;
        const width = 2 * grenade.BLAST_RADIUS_M * easedOut(1 - rest);
        appendInstance(frame, .{
            .center = math.Vec4.fromVec3(blast.at.add(math.Vec3.init(0, 0, 0.05)), @backingInt(shaders.FxShape.shell)),
            .axis_u = math.Vec4.fromVec3(math.Vec3.x_axis, width),
            .axis_v = math.Vec4.fromVec3(math.Vec3.y_axis, width),
            .color = math.Vec4.init(color.x(), color.y(), color.z(), rest),
        });
    }
}

/// Each puff is a formula of its number and age, like the streaks.
fn appendPuffs(frame: *FxFrame, blast: *const Blast, from: math.Vec3, eye: math.Vec3) void {
    const age_s = blast.age_s;
    assert(age_s >= 0);
    assert(from.z() >= blast.at.z());
    for (0..BLAST_PUFF_COUNT) |index| {
        const seed = blast.seed *% 1409 +% @as(u32, @intCast(index)) *% 6 +% 7;
        const life = BLAST_PUFF_SECONDS * (0.55 + 0.45 * unitHash(seed));
        if (age_s >= life) continue;
        const share = age_s / life;
        // Each has its own slice of the circle, so they never bunch on one side.
        const turn = std.math.tau * (@as(f32, @floatFromInt(index)) + unitHash(seed +% 1)) / BLAST_PUFF_COUNT;
        const rise = unitHash(seed +% 2);
        const flat = @sqrt(1 - rise * rise);
        const way = math.Vec3.init(@cos(turn) * flat, @sin(turn) * flat, 0.9 * rise);
        // Thrown out at once, then stopped by the air and carried up.
        const reach = (1.3 + 1.7 * unitHash(seed +% 3)) * easedOut(@min(age_s / 0.35, 1));
        const at = from.add(way.scale(reach)).add(math.Vec3.init(0, 0, 1.1 * age_s));
        const radius = (1.05 + 0.75 * unitHash(seed +% 4)) * (0.45 + 0.55 * easedOut(@min(age_s / 0.2, 1)) + 0.5 * share);
        const heat = @max(1 - age_s / (BLAST_FIRE_SECONDS * (0.7 + 0.6 * unitHash(seed +% 5))), 0);
        const near = std.math.clamp(2 * at.sub(eye).length() / PUFF_NEAR_M - 1, 0, 1);
        if (near == 0) continue;
        const axes = uprightAxes(eye, at);
        assert(frame.puff_count < MAX_PUFFS);
        frame.puffs[frame.puff_count] = .{
            .center = math.Vec4.fromVec3(at, @backingInt(shaders.FxShape.puff)),
            .axis_u = math.Vec4.fromVec3(axes[0], radius * 2),
            .axis_v = math.Vec4.fromVec3(axes[1], radius * 2),
            .color = math.Vec4.init(heat, unitHash(seed), at.z() - blast.at.z(), 0.9 * near * (1 - share * share)),
        };
        frame.puff_count += 1;
    }
}

fn appendChunks(frame: *FxFrame, from: math.Vec3, age_s: f32, blast_seed: u32, eye: math.Vec3) void {
    assert(age_s >= 0);
    assert(from.isFinite());
    for (0..BLAST_CHUNK_COUNT) |index| {
        const seed = blast_seed *% 613 +% @as(u32, @intCast(index)) *% 5 +% 3;
        const life = BLAST_CHUNK_SECONDS * (0.6 + 0.4 * unitHash(seed));
        if (age_s >= life) continue;
        const turn = std.math.tau * unitHash(seed +% 1);
        const speed = 4 + 8 * unitHash(seed +% 2);
        const start = math.Vec3.init(@cos(turn) * speed, @sin(turn) * speed, 5 + 6 * unitHash(seed +% 3));
        const at = from.add(start.scale(age_s)).add(math.Vec3.init(0, 0, -9 * age_s * age_s));
        const fade = @min((1 - age_s / life) * 4, 1);
        const size = 0.16 + 0.26 * unitHash(seed +% 4);
        // Tumbling is a turn within the quad, up to two a second each way.
        const spin = std.math.tau * (4 * unitHash(seed +% 1) - 2) * age_s;
        const axes = facingAxes(eye, at);
        const across = axes[0].scale(@cos(spin)).add(axes[1].scale(@sin(spin)));
        const up = axes[1].scale(@cos(spin)).sub(axes[0].scale(@sin(spin)));
        appendInstance(frame, .{
            .center = math.Vec4.fromVec3(at, @backingInt(shaders.FxShape.chunk)),
            .axis_u = math.Vec4.fromVec3(across, size),
            .axis_v = math.Vec4.fromVec3(up, size),
            .color = math.Vec4.init(unitHash(seed +% 2), 0, 0, fade),
        });
    }
}

/// 0 to 1, fast at first.
fn easedOut(share: f32) f32 {
    assert(share >= 0);
    assert(share <= 1);
    const rest = 1 - share;
    return 1 - rest * rest * rest;
}

/// Like `facingAxes`, with the second axis up the screen, for smoke that is
/// lit from above. Straight up or down there is no up, and any will do.
fn uprightAxes(eye: math.Vec3, position: math.Vec3) [2]math.Vec3 {
    const view = position.sub(eye);
    assert(view.isFinite());
    const across = view.cross(math.Vec3.z_axis);
    if (across.length() < 1.0e-3) return facingAxes(eye, position);
    const right = across.normalize();
    const up = right.cross(view.normalize());
    assert(up.z() >= 0);
    return .{ right, up };
}

/// A square that faces the camera.
fn appendFacing(frame: *FxFrame, shape: shaders.FxShape, at: math.Vec3, radius_metres: f32, color: math.Vec4, eye: math.Vec3) void {
    assert(radius_metres > 0);
    assert(color.w() >= 0);
    const axes = facingAxes(eye, at);
    appendInstance(frame, .{
        .center = math.Vec4.fromVec3(at, @backingInt(shape)),
        .axis_u = math.Vec4.fromVec3(axes[0], radius_metres * 2.0),
        .axis_v = math.Vec4.fromVec3(axes[1], radius_metres * 2.0),
        .color = color,
    });
}

fn appendFlash(frame: *FxFrame, flash: struct { position: math.Vec3, radius_metres: f32, color: math.Vec4 }, eye: math.Vec3) void {
    assert(flash.radius_metres > 0);
    assert(flash.color.w() >= 0);
    appendFacing(frame, .spark, flash.position, flash.radius_metres, flash.color, eye);
}

const Spray = struct {
    origin: math.Vec3,
    /// Velocity every streak shares.
    push: math.Vec3,
    color: math.Vec4,
    /// Top speed of each streak's own random direction, in m/s.
    speed: f32,
    age_s: f32,
    life_s: f32,
    count: u32,
    seed: u32,
};

/// Streaks thrown from one point. Each is a formula of its number and
/// age, so nothing is stored or stepped between frames.
fn appendSpray(frame: *FxFrame, spray: Spray, eye: math.Vec3) void {
    assert(spray.count <= BLAST_SPRAY_COUNT);
    assert(spray.age_s >= 0);
    var i: u32 = 0;
    while (i < spray.count) : (i += 1) {
        const seed = spray.seed *% 977 +% i *% 4;
        const life = spray.life_s * (0.5 + 0.5 * unitHash(seed));
        if (spray.age_s >= life) continue;
        const aim = math.Vec3.init(unitHash(seed +% 1) - 0.5, unitHash(seed +% 2) - 0.5, unitHash(seed +% 3) - 0.35);
        const start = spray.push.add(aim.scale(2.0 * spray.speed));
        const fall = math.Vec3.init(0, 0, -9.8 * spray.age_s);
        const velocity = start.add(fall);
        if (velocity.length() < 0.1) continue;
        const head = spray.origin.add(start.add(fall.scale(0.5)).scale(spray.age_s));
        // As long as the distance covered in 35 ms, or since the start.
        const tail_s = @min(spray.age_s, 0.035);
        if (tail_s < 0.001) continue;
        const along = velocity.normalize();
        const middle = head.sub(velocity.scale(0.5 * tail_s));
        const side = along.cross(middle.sub(eye));
        const color = spray.color;
        appendInstance(frame, .{
            .center = math.Vec4.fromVec3(middle, @backingInt(shaders.FxShape.streak)),
            .axis_u = math.Vec4.fromVec3(along, velocity.length() * tail_s),
            .axis_v = math.Vec4.fromVec3(if (side.length() > 1e-4) side.normalize() else orthogonalAxis(along), 0.05),
            .color = math.Vec4.init(color.x(), color.y(), color.z(), 1.0 - spray.age_s / life),
        });
    }
}

/// An even-looking value in `[0, 1)` for each seed.
fn unitHash(seed: u32) f32 {
    var x = seed +% 0x9E37_79B9;
    x = (x ^ (x >> 16)) *% 0x045D_9F3B;
    x = (x ^ (x >> 16)) *% 0x045D_9F3B;
    x ^= x >> 16;
    const value = @as(f32, @floatFromInt(x >> 8)) / (1 << 24);
    assert(value >= 0);
    assert(value < 1);
    return value;
}

// =============================================================================
// Internals -- helpers
// =============================================================================

inline fn appendInstance(frame: *FxFrame, inst: shaders.FxInstance) void {
    assert(frame.instance_count < MAX_FX_INSTANCES);
    frame.instances[frame.instance_count] = inst;
    frame.instance_count += 1;
}

/// Two unit axes perpendicular to the line from `eye` to `position` and
/// to each other, or world axes when the eye is on top of it.
fn facingAxes(eye: math.Vec3, position: math.Vec3) [2]math.Vec3 {
    const view = position.sub(eye);
    const distance = view.length();
    assert(std.math.isFinite(distance));
    if (distance < 1.0e-4) return .{ math.Vec3.x_axis, math.Vec3.y_axis };
    const across = orthogonalAxis(view);
    assert(@abs(across.dot(view)) < 1.0e-3 * distance);
    return .{ across, view.scale(1.0 / distance).cross(across) };
}

/// Pick any unit vector orthogonal to `n`. Used for camera-facing quads
/// and as a fallback for end-on tracers.
///
/// The trick: pick the world axis least aligned with `n`, then
/// `cross(n, axis)` produces a non-zero perpendicular. CLAUDE rule
/// 11 \u2014 positive invariant: assert the result has non-zero length.
fn orthogonalAxis(n: math.Vec3) math.Vec3 {
    const ax = @abs(n.x());
    const ay = @abs(n.y());
    const az = @abs(n.z());
    const helper: math.Vec3 = if (ax <= ay and ax <= az)
        math.Vec3.x_axis
    else if (ay <= az)
        math.Vec3.y_axis
    else
        math.Vec3.z_axis;
    const c = math.Vec3.cross(n, helper);
    const len_sq = math.Vec3.lengthSquared(c);
    assert(len_sq > 1.0e-8);
    return c.scale(1.0 / std.math.sqrt(len_sq));
}

/// Unpack a 0xRRGGBBAA sRGB color into a linear-space `Vec4` and
/// scale the alpha by `fade \u2208 [0, 1]`. Linear-space is a slight
/// abuse \u2014 we treat the sRGB values as approximately linear,
/// which is fine for the FX layer's blend-on-top semantics (the
/// drawable's `bgra8unorm_srgb` format does the gamma encoding on
/// store). A future colorspace pass can change this without
/// touching the producer.
fn unpackRgbaWithFade(rgba: u32, fade: f32) math.Vec4 {
    assert(fade >= 0);
    assert(fade <= 1);
    const r: f32 = @as(f32, @floatFromInt((rgba >> 24) & 0xFF)) / 255.0;
    const g: f32 = @as(f32, @floatFromInt((rgba >> 16) & 0xFF)) / 255.0;
    const b: f32 = @as(f32, @floatFromInt((rgba >> 8) & 0xFF)) / 255.0;
    const a: f32 = @as(f32, @floatFromInt(rgba & 0xFF)) / 255.0;
    return math.Vec4.init(r, g, b, a * fade);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn emptySnapshot() snapshot.WorldSnapshot {
    return std.mem.zeroes(snapshot.WorldSnapshot);
}

fn neutralInputs(snap: *const snapshot.WorldSnapshot) ProduceInputs {
    return .{
        .snap = snap,
        .eye = math.Vec3.init(0, 0, 1.6),
        .alpha = 0,
        .peers = &.{},
        .teams = null,
        .barrel_shift = math.Vec3.zero,
        .updrafts = &.{},
    };
}

test "fxFrameInitInPlace produces an empty frame" {
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "produce on an empty snapshot emits zero instances" {
    const snap = emptySnapshot();
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "produce: one decal becomes one instance with non-zero alpha" {
    var snap = emptySnapshot();
    snap.tick = 100;
    snap.decal_count = 1;
    snap.decals[0] = .{
        .position = math.Vec3.init(5, 0, 1),
        .normal = math.Vec3.x_axis.neg(), // facing -X (the +X wall's inner face)
        .color = 0x101010_FF,
        .radius_metres = 0.05,
        .tick_spawned = 100,
    };
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));
    try testing.expectEqual(@as(u32, 1), frame.instance_count);

    const inst = frame.instances[0];
    // The shader measures from the exact impact point.
    try testing.expectEqual(@as(f32, 5.0), inst.center.x());
    // Alpha unfaded for a fresh decal (age = 0).
    try testing.expectApproxEqAbs(@as(f32, 1.0), inst.color.w(), 1e-5);
    // Side length = 2 * radius.
    try testing.expectApproxEqAbs(@as(f32, 0.1), inst.axis_u.w(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.1), inst.axis_v.w(), 1e-5);
}

test "produce: decal alpha fades to zero over FX_DECAL_FADE_TICKS" {
    var snap = emptySnapshot();
    snap.tick = FX_DECAL_FADE_TICKS / 2;
    snap.decal_count = 1;
    snap.decals[0] = .{
        .position = math.Vec3.init(5, 0, 1),
        .normal = math.Vec3.x_axis.neg(),
        .color = 0xFFFFFF_FF,
        .radius_metres = 0.05,
        .tick_spawned = 0,
    };
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));
    try testing.expectEqual(@as(u32, 1), frame.instance_count);
    // Halfway through the fade window: alpha \u2248 0.5 * 1.0 = 0.5.
    try testing.expectApproxEqAbs(@as(f32, 0.5), frame.instances[0].color.w(), 0.01);
}

test "produce: decal older than FX_DECAL_FADE_TICKS is skipped" {
    var snap = emptySnapshot();
    snap.tick = FX_DECAL_FADE_TICKS + 100;
    snap.decal_count = 1;
    snap.decals[0] = .{
        .position = math.Vec3.init(5, 0, 1),
        .normal = math.Vec3.x_axis.neg(),
        .color = 0xFFFFFF_FF,
        .radius_metres = 0.05,
        .tick_spawned = 0,
    };
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "produce: tracer becomes one billboarded instance" {
    var snap = emptySnapshot();
    snap.tick = 50;
    snap.tracer_count = 1;
    snap.tracers[0] = .{
        .origin = math.Vec3.init(0, 0, 1.6),
        .end = math.Vec3.init(10, 0, 1.6),
        .color = 0xCCEEFF_FF,
        .radius_metres = 0.01,
        .tick_spawned = 50,
    };
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));
    try testing.expectEqual(@as(u32, 1), frame.instance_count);

    const inst = frame.instances[0];
    // Streak length \u2248 10.
    try testing.expectApproxEqAbs(@as(f32, 10.0), inst.axis_u.w(), 1e-3);
    // Thickness = 2 * radius.
    try testing.expectApproxEqAbs(@as(f32, 0.02), inst.axis_v.w(), 1e-5);
    // Alpha unfaded for a fresh tracer.
    try testing.expectApproxEqAbs(@as(f32, 1.0), inst.color.w(), 1e-5);
}

test "produce: the barrel's shift moves the viewer's tracers and no one else's" {
    var snap = emptySnapshot();
    snap.tracer_count = 2;
    for (snap.tracers[0..2], 0..) |*t, i| t.* = .{
        .origin = math.Vec3.init(0, 0, 1),
        .end = math.Vec3.init(10, 0, 1),
        .color = 0xCCEEFF_FF,
        .radius_metres = 0.01,
        .tick_spawned = 0,
        .from_viewer = @intCast(i),
    };
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    var inputs = neutralInputs(&snap);
    inputs.barrel_shift = math.Vec3.init(0, 0.2, 0);
    produce(&frame, inputs);
    // The middle moves by half, because the far end stays on the target.
    try testing.expectApproxEqAbs(@as(f32, 0), frame.instances[0].center.y(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.1), frame.instances[1].center.y(), 1e-6);
}

test "produce: tracer older than FX_TRACER_LIFETIME_TICKS is skipped" {
    var snap = emptySnapshot();
    snap.tick = FX_TRACER_LIFETIME_TICKS + 1;
    snap.tracer_count = 1;
    snap.tracers[0] = .{
        .origin = math.Vec3.init(0, 0, 1),
        .end = math.Vec3.init(5, 0, 1),
        .color = 0xCCEEFF_FF,
        .radius_metres = 0.01,
        .tick_spawned = 0,
    };
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "produce: degenerate zero-length tracer is skipped" {
    var snap = emptySnapshot();
    snap.tracer_count = 1;
    snap.tracers[0] = .{
        .origin = math.Vec3.init(0, 0, 1),
        .end = math.Vec3.init(0, 0, 1),
        .color = 0xCCEEFF_FF,
        .radius_metres = 0.01,
        .tick_spawned = 0,
    };
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "produce: full ring of decals + tracers + hit sparks stays under MAX_FX_INSTANCES" {
    var snap = emptySnapshot();
    snap.tick = 0;
    snap.decal_count = limits.MAX_DECALS;
    snap.tracer_count = limits.MAX_TRACERS;
    snap.hit_spark_count = limits.MAX_HIT_SPARKS;
    var i: u32 = 0;
    while (i < limits.MAX_DECALS) : (i += 1) {
        snap.decals[i] = .{
            .position = math.Vec3.init(@floatFromInt(i), 0, 1),
            .normal = math.Vec3.z_axis,
            .color = 0xFFFFFFFF,
            .radius_metres = 0.05,
            .tick_spawned = 0,
        };
    }
    i = 0;
    while (i < limits.MAX_TRACERS) : (i += 1) {
        snap.tracers[i] = .{
            .origin = math.Vec3.init(0, 0, 1),
            .end = math.Vec3.init(@floatFromInt(i + 1), 0, 1),
            .color = 0xCCEEFFFF,
            .radius_metres = 0.01,
            .tick_spawned = 0,
        };
    }
    i = 0;
    while (i < limits.MAX_HIT_SPARKS) : (i += 1) {
        snap.hit_sparks[i] = .{
            .position = math.Vec3.init(@floatFromInt(i), 2, 1),
            .normal = math.Vec3.x_axis,
            .color = 0xFFCC66FF,
            .radius_metres = 0.12,
            .tick_spawned = 0,
        };
    }

    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));

    // = decals + tracers + hit sparks (all live at tick 0).
    try testing.expectEqual(
        limits.MAX_DECALS + limits.MAX_TRACERS + limits.MAX_HIT_SPARKS,
        frame.instance_count,
    );
    try testing.expect(frame.instance_count <= MAX_FX_INSTANCES);
}

test "produce: one hit spark becomes one camera-facing instance with non-zero alpha" {
    var snap = emptySnapshot();
    snap.tick = 0;
    snap.hit_spark_count = 1;
    snap.hit_sparks[0] = .{
        .position = math.Vec3.init(5, 0, 1.5),
        .normal = math.Vec3.init(-1, 0, 0),
        .color = 0xFF4444_FF,
        .radius_metres = 0.12,
        .tick_spawned = 0,
    };
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));
    try testing.expectEqual(@as(u32, 1), frame.instance_count);

    const inst = frame.instances[0];
    // Non-zero alpha at age 0.
    try testing.expect(inst.color.w() > 0.0);
    // Both quad axes face the camera: perpendicular to the view
    // direction (eye -> spark) and to each other.
    const eye = math.Vec3.init(0, 0, 1.6);
    const view = snap.hit_sparks[0].position.sub(eye);
    const u = math.Vec3.init(inst.axis_u.x(), inst.axis_u.y(), inst.axis_u.z());
    const v = math.Vec3.init(inst.axis_v.x(), inst.axis_v.y(), inst.axis_v.z());
    try testing.expectApproxEqAbs(@as(f32, 0.0), math.Vec3.dot(view, u), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.0), math.Vec3.dot(view, v), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.0), math.Vec3.dot(u, v), 1e-4);
    // Side length = 2 * radius on each axis.
    try testing.expectApproxEqAbs(@as(f32, 0.24), inst.axis_u.w(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.24), inst.axis_v.w(), 1e-5);
}

test "produce: a hit leaves nothing once its flash and spray have ended" {
    var snap = emptySnapshot();
    snap.tick = limits.SIM_HZ;
    snap.hit_spark_count = 1;
    snap.hit_sparks[0] = .{
        .position = math.Vec3.init(5, 0, 1.5),
        .normal = math.Vec3.x_axis,
        .color = 0xFFCC66_FF,
        .radius_metres = 0.12,
        .tick_spawned = 0,
    };
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, neutralInputs(&snap));
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "orthogonalAxis returns a unit vector perpendicular to the input" {
    const cases = [_]math.Vec3{
        math.Vec3.x_axis,
        math.Vec3.y_axis,
        math.Vec3.z_axis,
        math.Vec3.normalize(math.Vec3.init(1, 1, 1)),
    };
    for (cases) |n| {
        const a = orthogonalAxis(n);
        try testing.expectApproxEqAbs(@as(f32, 1.0), math.Vec3.length(a), 1e-5);
        try testing.expectApproxEqAbs(@as(f32, 0.0), math.Vec3.dot(n, a), 1e-5);
    }
}

test "unpackRgbaWithFade: 0xFFFFFFFF at fade=1 yields (1,1,1,1)" {
    const c = unpackRgbaWithFade(0xFFFFFFFF, 1.0);
    try testing.expectApproxEqAbs(@as(f32, 1.0), c.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.0), c.y(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.0), c.z(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.0), c.w(), 1e-5);
}

test "unpackRgbaWithFade: fade=0 zeroes alpha but not rgb" {
    const c = unpackRgbaWithFade(0x80808080, 0.0);
    try testing.expectApproxEqAbs(@as(f32, 0.0), c.w(), 1e-5);
    try testing.expect(c.x() > 0); // still has chroma
}

test "every hit, kill, lift and grenade bursting at once stays inside the cap" {
    // The appenders assert the cap, so an undersized buffer would crash
    // the game in the busiest fight. Streaks need some age to have length,
    // and must still be alive, so the kills are 20 ms old.
    var snap = emptySnapshot();
    snap.tick = 102;
    snap.hit_spark_count = limits.MAX_HIT_SPARKS;
    for (&snap.hit_sparks) |*spark| spark.* = .{
        .position = math.Vec3.init(5, 0, 1.5),
        .normal = math.Vec3.x_axis,
        .color = 0xFFCC66_FF,
        .radius_metres = 0.12,
        .tick_spawned = 100,
    };
    const dead = shaders.PeerInstance{
        .centre = math.Vec4.init(5, 0, 0.9, 0.02),
        .facing = math.Vec4.init(1, 0, 0, 0),
        .color = math.Vec4.init(1, 0, 0, 0),
        .push = math.Vec4.init(4, 0, 0, 0),
        .body = math.Vec4.zero,
        .arms = math.Vec4.zero,
        .more = math.Vec4.zero,
    };
    const peers: [limits.MAX_PLAYERS - 1]shaders.PeerInstance = @splat(dead);
    snap.projectile_count = limits.MAX_PROJECTILES;
    for (&snap.projectiles) |*shown| shown.* = .{
        .position = math.Vec3.init(5, 0, 0.1),
        .velocity = math.Vec3.zero,
        .owner_slot = 0,
        .state = .burst,
        .ticks = 3,
    };
    var inputs = neutralInputs(&snap);
    inputs.peers = &peers;
    inputs.updrafts = &@as([limits.MAX_MAP_UPDRAFTS]math.AABB, @splat(.{ .min = math.Vec3.zero, .max = math.Vec3.init(2, 2, 3) }));
    var frame: FxFrame = undefined;
    fxFrameInitInPlace(&frame);
    produce(&frame, inputs);
    try testing.expectEqual(MAX_FX_INSTANCES - limits.MAX_DECALS - limits.MAX_TRACERS, frame.instance_count);
    try testing.expectEqual(MAX_PUFFS, frame.puff_count);
}

test "the smoke covers every puff on the screen and nothing when all are behind" {
    // Too small a cover cuts smoke off along a straight line. Too large a one
    // only costs time, so the far blast checks that it is small as well.
    const view = math.Mat4.perspectiveRH_ZO(1.2, 16.0 / 9.0, 0.05, 400);
    const Case = struct { at: math.Vec3, width_max: f32 };
    var frame: FxFrame = undefined;
    for ([_]Case{
        .{ .at = math.Vec3.init(12, 4, -60), .width_max = 0.3 },
        .{ .at = math.Vec3.init(-3, -1, -5), .width_max = 2 },
        .{ .at = math.Vec3.init(0, 0, 40), .width_max = 0 },
    }) |case| {
        fxFrameInitInPlace(&frame);
        appendBlasts(&frame, &.{.{ .at = case.at, .color = math.Vec4.init(1, 0, 0, 1), .age_s = 0.3, .seed = 3 }}, math.Vec3.zero);
        try testing.expectEqual(BLAST_PUFF_COUNT, frame.puff_count);
        const puffs = frame.puffs;
        const away = placeSmoke(&frame, &view);
        const cover = &frame.instances[frame.smoke_index];
        try testing.expect(cover.axis_u.w() <= case.width_max);
        if (case.width_max == 0) {
            try testing.expectEqual(@as(u32, 0), frame.puff_count);
            continue;
        }
        try testing.expectApproxEqAbs(-case.at.z(), away, 3);
        for (puffs[0..BLAST_PUFF_COUNT]) |*puff| {
            // Its rim, clipped to the screen, must lie within the cover.
            for (0..16) |step| {
                const turn = std.math.tau * @as(f32, @floatFromInt(step)) / 16;
                const rim = puff.center.xyz()
                    .add(puff.axis_u.xyz().scale(0.5 * puff.axis_u.w() * @cos(turn)))
                    .add(puff.axis_v.xyz().scale(0.5 * puff.axis_v.w() * @sin(turn)));
                const clip = view.mulVec4(math.Vec4.fromVec3(rim, 1));
                if (clip.w() <= 0.05) continue;
                const x = clip.x() / clip.w();
                const y = clip.y() / clip.w();
                if (@abs(x) > 1 or @abs(y) > 1) continue;
                try testing.expect(@abs(x - cover.center.x()) <= cover.axis_u.w() / 2 + 1e-4);
                try testing.expect(@abs(y - cover.center.y()) <= cover.axis_v.w() / 2 + 1e-4);
            }
        }
    }
}
