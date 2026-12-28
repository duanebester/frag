//! Tests for the fixed-timestep sim tick driver (`tick.zig`).
//!
//! Split out of `tick.zig` under CLAUDE rule 24: the driver crossed
//! ~1000 production lines, and the ~2600 lines of inline tests in front
//! of the orchestrator turned navigation into a scroll hunt. The suite
//! still runs under the same `zig build test` — `tick.zig` wires it back
//! in with `test { _ = @import("tick_test.zig"); }` at the bottom of the
//! file, so the orchestrator stays readable while the tests stay runnable.
//!
//! These tests build a real `World` + `Snapshots` ring, wire sim onto
//! them, and drive ticks directly via `tickOnce` (no clock). `tickAdvance`
//! is tested separately with synthetic time.
//!
//! The aliases below mirror `tick.zig`'s own file-level bindings so the
//! test bodies read identically to when they lived inline — `tickOnce`,
//! `SimState`, `math`, `peers`, etc. resolve to the same symbols. The
//! driver's own surface comes in through `tick`; everything else is the
//! same dependency set `tick.zig` imports.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const archetype = @import("../ecs/archetype.zig");
const audio_event_ring = @import("../audio/event_ring.zig");
const test_arena = @import("../maps/test_arena.zig");
const accel = @import("../core/bvh.zig");
const components = @import("components.zig");
const decal = @import("decal_ring.zig");
const hit_spark = @import("hit_spark_ring.zig");
const vitals = @import("health.zig");
const input_log = @import("input_history.zig");
const input_state = @import("../game/input_state.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const peers = @import("peer_players.zig");
const pose_history = @import("player_history.zig");
const pawn = @import("../game/player.zig");
const snapshot = @import("../core/snapshot.zig");
const tracer = @import("tracer_ring.zig");
const weapons = @import("weapons.zig");

const movement = @import("systems/movement.zig");
const lagcomp = @import("systems/lagcomp.zig");
const damage = @import("systems/damage.zig");
const grenade = @import("systems/grenade.zig");
const respawn = @import("systems/respawn.zig");

// The driver under test. Bound as `driver`, not `tick`, because several
// test helpers take a `tick: u64` parameter and the bare module noun would
// shadow it (CLAUDE rule 9: pick a distinct domain noun on collision). Its
// public surface is pulled into bare aliases so the moved test bodies
// compile unchanged; `hostCommandForLiveness` is `pub` in `tick.zig`
// solely for this split (see its doc comment there).
const driver = @import("tick.zig");
const SimState = driver.SimState;
const tickOnce = driver.tickOnce;
const tickAdvance = driver.tickAdvance;
const simInitInPlace = driver.simInitInPlace;
const simAttachPeerPlayers = driver.simAttachPeerPlayers;
const simAttachPlayerHistory = driver.simAttachPlayerHistory;
const simAttachHitSparkRing = driver.simAttachHitSparkRing;
const hostCommandForLiveness = driver.hostCommandForLiveness;
const TICK_PERIOD_S = driver.TICK_PERIOD_S;
const TICK_PERIOD_NS = driver.TICK_PERIOD_NS;

const TestRig = struct {
    world: *archetype.World,
    snapshots: *snapshot.Snapshots,
    bvh: *accel.Bvh,
    decal_ring: *decal.DecalRing,
    tracer_ring: *tracer.TracerRing,
    hit_spark_ring: *hit_spark.HitSparkRing,
    audio_events: *audio_event_ring.AudioEventRing,
    ids: components.Ids,
    sim: SimState,

    fn init(allocator: std.mem.Allocator) !TestRig {
        const w = try allocator.create(archetype.World);
        errdefer allocator.destroy(w);
        archetype.worldInitInPlace(w);

        const s = try allocator.create(snapshot.Snapshots);
        errdefer allocator.destroy(s);
        snapshot.snapshotsInitInPlace(s);

        // Pass 7.2: SimState carries a BVH pointer so the player's
        // capsule sweep can push out of walls. We build a real
        // BVH from the box map so player grounding works — with
        // an empty BVH `on_ground` would never re-derive (no
        // contact => no push-out => `on_ground=false` forever),
        // breaking the `PLAYER_FLAG_ON_GROUND` assertions below.
        // Build cost is ~tens of µs for 72 tris; tests stay fast.
        const b = try allocator.create(accel.Bvh);
        errdefer allocator.destroy(b);
        accel.initInPlace(b);
        accel.buildFromMesh(b, test_arena.map.vertices, test_arena.map.indices);

        // Allocate + in-place-init the four FX/event rings the sim
        // writes into each tick. Split into `allocRings` so this
        // builder stays under the CLAUDE rule 5 70-line ceiling; the
        // ring lifetimes are the rig's, freed in `deinit`.
        const rings = try allocRings(allocator);

        const ids = components.register(w);

        var rig: TestRig = undefined;
        rig.world = w;
        rig.snapshots = s;
        rig.bvh = b;
        rig.decal_ring = rings.decal_ring;
        rig.tracer_ring = rings.tracer_ring;
        rig.hit_spark_ring = rings.hit_spark_ring;
        rig.audio_events = rings.audio_events;
        rig.ids = ids;
        // Tests spawn the player at the origin facing +X. With the
        // box-map BVH the capsule rests on the floor at z=0.9 after
        // the first push-out and stays grounded.
        simInitInPlace(
            &rig.sim,
            w,
            s,
            ids,
            b,
            rings.decal_ring,
            rings.tracer_ring,
            rings.audio_events,
            math.Vec3.z_axis,
            0,
        );
        // Attach the hit-spark ring just as the engine does, so the
        // local player's capsule hits surface a spark the FX pass
        // would draw. Headless production callers leave this null.
        simAttachHitSparkRing(&rig.sim, rings.hit_spark_ring);
        return rig;
    }

    fn deinit(self: *TestRig, allocator: std.mem.Allocator) void {
        allocator.destroy(self.audio_events);
        allocator.destroy(self.hit_spark_ring);
        allocator.destroy(self.tracer_ring);
        allocator.destroy(self.decal_ring);
        allocator.destroy(self.bvh);
        allocator.destroy(self.snapshots);
        allocator.destroy(self.world);
    }
};

/// The four FX/event ring pointers `TestRig` owns, returned together
/// from `allocRings` so `TestRig.init` stays under the CLAUDE rule 5
/// 70-line ceiling.
const Rings = struct {
    decal_ring: *decal.DecalRing,
    tracer_ring: *tracer.TracerRing,
    hit_spark_ring: *hit_spark.HitSparkRing,
    audio_events: *audio_event_ring.AudioEventRing,
};

/// Heap-allocate and in-place-init the four rings the sim writes into
/// each tick. On any allocation failure the staged `errdefer`s free
/// the rings already created; on success the caller owns all four and
/// frees them in `TestRig.deinit`.
fn allocRings(allocator: std.mem.Allocator) !Rings {
    // Pass 7.3 — hitscan decal accumulator. Tests don't fire by
    // default (`zero_command.fire == 0`) so the ring stays empty
    // unless a test explicitly sets `cmd.fire = 1`.
    const dr = try allocator.create(decal.DecalRing);
    errdefer allocator.destroy(dr);
    decal.initInPlace(dr);

    // Pass 7.4 — hitscan tracer streak accumulator. Same lifetime
    // contract as the decal ring.
    const tr = try allocator.create(tracer.TracerRing);
    errdefer allocator.destroy(tr);
    tracer.initInPlace(tr);

    // Hit-spark ring — the local player's connecting `.capsule`
    // shots push a spark here, copied into `WorldSnapshot.hit_sparks[]`
    // each tick so tick-level tests can assert the FX feedback path.
    const hsr = try allocator.create(hit_spark.HitSparkRing);
    errdefer allocator.destroy(hsr);
    hit_spark.initInPlace(hsr);

    // Pass 7.5.1 — lock-free SPSC audio-event handoff to the
    // CoreAudio mixer. Stays empty unless a test pulls the trigger.
    const ar = try allocator.create(audio_event_ring.AudioEventRing);
    errdefer allocator.destroy(ar);
    audio_event_ring.initInPlace(ar);

    return .{
        .decal_ring = dr,
        .tracer_ring = tr,
        .hit_spark_ring = hsr,
        .audio_events = ar,
    };
}

test "tickOnce: empty world publishes a snapshot with tick=0 and players[0]" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u64, 1), rig.sim.tick_index);
    const view = snapshot.renderClaim(rig.snapshots);
    // First tick: tick_index was 0 when written, latest.tick == 0.
    try testing.expectEqual(@as(u64, 0), view.latest.tick);
    // Pass 7.1: the local player is always published as players[0].
    try testing.expectEqual(@as(u32, 1), view.latest.player_count);
    try testing.expectEqual(vitals.MAX_HP, view.latest.players[0].health);
    try testing.expect((view.latest.players[0].flags & snapshot.PLAYER_FLAG_ON_GROUND) != 0);
}

test "tickOnce: tick index advances and is reflected in published snapshots" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    // After three ticks, the most recent published snapshot has
    // tick = 2 (the second-most has tick = 1).
    try testing.expectEqual(@as(u64, 2), view.latest.tick);
    try testing.expectEqual(@as(u64, 1), view.prev.tick);
}

test "tickOnce: player input drives players[0] motion in the snapshot" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    var cmd = input_state.zero_command;
    cmd.move_forward = 1; // W held — walk along +X (initial yaw = 0)
    // 32 ticks at 1/128 s = 0.25 s: a 0.1 s ramp to 6 m/s (0.3 m)
    // then 0.15 s at speed (0.9 m), about 1.2 m in all.
    var i: u32 = 0;
    while (i < 32) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expect(view.latest.players[0].transform.position.x() > 1.0);
    // y stays at the spawn (no A/D held).
    try testing.expectApproxEqAbs(@as(f32, 0), view.latest.players[0].transform.position.y(), 1e-3);
}

test "hostCommandForLiveness: a live host passes its input through untouched" {
    const cmd = input_state.FrameCommand{
        .move_forward = 1.0,
        .move_right = -1.0,
        .jump = 1.0,
        .fire = 1.0,
        .mouse_delta_x = 5.0,
        .mouse_delta_y = -3.0,
        .view_tick = 42,
    };
    const out = hostCommandForLiveness(&cmd, true);
    try testing.expectEqual(cmd.move_forward, out.move_forward);
    try testing.expectEqual(cmd.move_right, out.move_right);
    try testing.expectEqual(cmd.jump, out.jump);
    try testing.expectEqual(cmd.fire, out.fire);
    try testing.expectEqual(cmd.mouse_delta_x, out.mouse_delta_x);
    try testing.expectEqual(cmd.mouse_delta_y, out.mouse_delta_y);
    try testing.expectEqual(cmd.view_tick, out.view_tick);
}

test "hostCommandForLiveness: a dead host freezes every control axis but keeps carry-along" {
    const cmd = input_state.FrameCommand{
        .move_forward = 1.0,
        .move_right = -1.0,
        .jump = 1.0,
        .fire = 1.0,
        .mouse_delta_x = 5.0,
        .mouse_delta_y = -3.0,
        .view_tick = 42,
    };
    const out = hostCommandForLiveness(&cmd, false);
    try testing.expectEqual(@as(f32, 0), out.move_forward);
    try testing.expectEqual(@as(f32, 0), out.move_right);
    try testing.expectEqual(@as(f32, 0), out.jump);
    try testing.expectEqual(@as(f32, 0), out.fire);
    try testing.expectEqual(@as(f32, 0), out.mouse_delta_x);
    try testing.expectEqual(@as(f32, 0), out.mouse_delta_y);
    // Carry-along fields survive so `input_history` / the wire
    // codec stay byte-stable across the freeze.
    try testing.expectEqual(@as(u32, 42), out.view_tick);
}

test "tickOnce: a dead host is frozen — movement + look input never moves the capsule" {
    // The death freeze (Pass 7.7 follow-up): a host at hp == 0
    // loses all body control. We run a few idle ticks (so the
    // capsule settles and `tick_index` advances past 0 — the
    // health module requires `death_tick >= 1` while dead), kill
    // the host directly in the health table, then hold
    // W+D+jump+look for far less than the respawn delay and assert
    // the published capsule never advances. A live host would walk
    // ~WALK_SPEED * dt per tick along its facing.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    var settle: u32 = 0;
    while (settle < 4) : (settle += 1) {
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    }

    const frozen_x = rig.sim.player.position.x();
    const frozen_y = rig.sim.player.position.y();
    const frozen_yaw = rig.sim.player.yaw;

    // Kill the host. `death_tick = current tick` keeps the 512-tick
    // (4 s) respawn delay nowhere near elapsed across this test, so
    // the host stays dead the whole time. `tick_index == 4` here,
    // satisfying the health invariant `death_tick >= 1 while dead`.
    const now_tick: u32 = @intCast(rig.sim.tick_index & 0xFFFF_FFFF);
    assert(now_tick >= 1);
    rig.sim.health.hp[vitals.HOST_INDEX] = 0;
    rig.sim.health.death_tick[vitals.HOST_INDEX] = now_tick;

    var cmd = input_state.zero_command;
    cmd.move_forward = 1; // W
    cmd.move_right = 1; // D
    cmd.jump = 1; // Space
    cmd.mouse_delta_x = 50; // try to turn, too

    var i: u32 = 0;
    while (i < 64) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Still dead (delay not elapsed) and never moved.
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[vitals.HOST_INDEX]);
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectApproxEqAbs(frozen_x, view.latest.players[0].transform.position.x(), 1e-4);
    try testing.expectApproxEqAbs(frozen_y, view.latest.players[0].transform.position.y(), 1e-4);
    // Look is frozen as well — yaw is untouched by the dead mouse
    // delta.
    try testing.expectApproxEqAbs(frozen_yaw, rig.sim.player.yaw, 1e-6);
}

test "tickOnce: integrates motion across the moving-collidable archetype" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const arch_idx = archetype.createArchetype(
        rig.world,
        components.movingCollidableMask(rig.ids),
    );

    // Two entities with known initial state. Velocity 128 m/s on x
    // makes the per-tick advance exactly 1.0 metre — easy to read.
    const e0 = archetype.createEntity(rig.world, arch_idx);
    archetype.componentPtr(rig.world, e0, components.Transform, rig.ids.transform).* = .{
        .position = math.Vec3.init(0, 0, 0),
        .rotation = math.Quat.identity,
    };
    archetype.componentPtr(rig.world, e0, components.Velocity, rig.ids.velocity).* = .{
        .linear = math.Vec3.init(128, 0, 0),
    };
    archetype.componentPtr(rig.world, e0, components.BoxBounds, rig.ids.box_bounds).* = .{
        .min = math.Vec3.init(-1, -1, -1),
        .max = math.Vec3.init(1, 1, 1),
    };

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // 128 m/s * (1/128) s = 1.0 m exactly (TICK_PERIOD_S is exact).
    const t = archetype.componentPtr(rig.world, e0, components.Transform, rig.ids.transform).*;
    try testing.expectEqual(@as(f32, 1.0), t.position.x());

    // AABB tracks the position.
    const b = archetype.componentPtr(rig.world, e0, components.BoxBounds, rig.ids.box_bounds).*;
    try testing.expectEqual(@as(f32, 0.0), b.min.x()); // -1 + 1
    try testing.expectEqual(@as(f32, 2.0), b.max.x()); //  1 + 1
}

test "tickAdvance: first call seeds the clock and runs zero ticks" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const ran = tickAdvance(&rig.sim, 1_000_000, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 0), ran);
    try testing.expect(rig.sim.initialised);
    try testing.expectEqual(@as(u64, 1_000_000), rig.sim.last_tick_ns);
    try testing.expectEqual(@as(u64, 0), rig.sim.tick_index);
}

test "tickAdvance: runs exactly one tick when one period has elapsed" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    _ = tickAdvance(&rig.sim, 1_000_000, &input_state.zero_command); // seed
    const ran = tickAdvance(&rig.sim, 1_000_000 + TICK_PERIOD_NS, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), ran);
    try testing.expectEqual(@as(u64, 1), rig.sim.tick_index);
}

test "tickAdvance: runs multiple ticks when several periods have elapsed" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    _ = tickAdvance(&rig.sim, 0, &input_state.zero_command); // seed
    // Three full periods have elapsed.
    const ran = tickAdvance(&rig.sim, 3 * TICK_PERIOD_NS, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 3), ran);
    try testing.expectEqual(@as(u64, 3), rig.sim.tick_index);
}

test "tickAdvance: caps at MAX_SUBSTEPS_PER_FRAME and snaps last_tick forward" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    _ = tickAdvance(&rig.sim, 0, &input_state.zero_command);

    // Pretend 100 ticks of real time elapsed (≫ the 4-tick cap).
    const ran = tickAdvance(&rig.sim, 100 * TICK_PERIOD_NS, &input_state.zero_command);
    try testing.expectEqual(@as(u32, limits.MAX_SUBSTEPS_PER_FRAME), ran);
    try testing.expectEqual(@as(u64, limits.MAX_SUBSTEPS_PER_FRAME), rig.sim.tick_index);

    // After the cap, last_tick_ns should be snapped close to `now`
    // — within one tick period. Otherwise the next frame would
    // run another cap-full of ticks.
    const remaining = (100 * TICK_PERIOD_NS) - rig.sim.last_tick_ns;
    try testing.expect(remaining < TICK_PERIOD_NS);
}

test "tickAdvance: divides accumulated mouse delta evenly across substeps" {
    // Yaw should advance by exactly `total_dx * sensitivity` regardless
    // of how many substeps the frame splits into. Without the
    // pre-divide, three substeps would apply the full delta thrice
    // (3× over-rotation).
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    _ = tickAdvance(&rig.sim, 0, &input_state.zero_command);

    var cmd = input_state.zero_command;
    cmd.mouse_delta_x = 90; // 90 points right
    const ran = tickAdvance(&rig.sim, 3 * TICK_PERIOD_NS, &cmd);
    try testing.expectEqual(@as(u32, 3), ran);

    const expected: f32 = -90 * pawn.MOUSE_SENSITIVITY_RAD_PER_POINT;
    try testing.expectApproxEqAbs(expected, rig.sim.player.yaw, 1e-5);
}

test "tickOnce: published snapshot is a real triple-buffer rotation" {
    // Sanity: after three ticks we should see latest != prev and
    // both pointing at distinct buffer slots. The published_pair
    // invariant is `prev != latest` (snapshot.zig); this asserts
    // tickOnce honours it.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    const v1 = snapshot.renderClaim(rig.snapshots);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    const v2 = snapshot.renderClaim(rig.snapshots);

    try testing.expect(v1.prev != v1.latest);
    try testing.expect(v2.prev != v2.latest);
    // The latest of v1 should have rotated into prev of v2.
    try testing.expectEqual(v1.latest, v2.prev);
}

// =============================================================================
// Pass 8.7.2 — peer-player tests
// =============================================================================
//
// These tests drive `tickOnce` with an attached `PeerPlayers` plus a
// stub input lookup. The stub either returns a synthetic command or
// `null`, letting us exercise the carry-forward path without a real
// `NetState` / input ring.
//
// The harness reuses the existing `TestRig` (real BVH, sim wired) and
// pairs it with a heap-allocated `PeerPlayers` plus a small mutable
// `StubLookup` carrying the canned response.

/// Stub state for the test input lookup callback. The closure can't
/// capture locals (function-pointer signature), so we route through
/// this struct via the `ctx` pointer.
const StubLookup = struct {
    /// Slot we respond to; lookups for any other slot return null.
    target_slot: u32,
    /// Tick (inclusive lower bound) at which to start returning input.
    /// Lookups for ticks below this return null — lets a test mix
    /// "early miss, late hit" patterns into one rig.
    start_tick: u64,
    /// Tick (inclusive upper bound) at which to stop returning input.
    /// `std.math.maxInt(u64)` means "forever".
    end_tick: u64,
    /// Command to return for in-range lookups.
    cmd: input_state.FrameCommand,
    /// Diagnostic counter: incremented every time the callback runs,
    /// regardless of outcome. Lets tests assert the apply loop
    /// invokes the lookup once per active slot per tick.
    calls_total: u32,
};

fn stubLookupFn(
    ctx: *anyopaque,
    slot: u32,
    tick: u64,
) ?input_state.FrameCommand {
    const stub: *StubLookup = @ptrCast(@alignCast(ctx));
    stub.calls_total += 1;
    if (slot != stub.target_slot) return null;
    if (tick < stub.start_tick) return null;
    if (tick > stub.end_tick) return null;
    return stub.cmd;
}

fn allocPeerPlayers(allocator: std.mem.Allocator) !*peers.PeerPlayers {
    const pp = try allocator.create(peers.PeerPlayers);
    peers.peerPlayersInitInPlace(pp);
    return pp;
}

test "peer apply: no peer_players attached → player_count stays 1" {
    // The default attach state is null, so sim should behave exactly
    // like Pass 7. This is the offline / client / pre-attach
    // regression guard.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.player_count);
    try testing.expectEqual(@as(?*peers.PeerPlayers, null), rig.sim.peer_players);
}

test "peer apply: attached but no active slots → player_count stays 1" {
    // Attached, but every peer slot is inactive. The apply loop
    // walks 32 slots, finds nothing live, and the snapshot writer
    // emits only the local player.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    var stub: StubLookup = .{
        .target_slot = 0,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.player_count);
    try testing.expectEqual(@as(u32, 0), stub.calls_total); // no active slots
}

test "peer apply: active slot with fresh input advances the peer player" {
    // The happy path. Activate slot 3 at spawn 1, return a W-held
    // FrameCommand for slot 3, run 16 ticks; the peer's snapshot
    // entry should be visible at players[1] with x > spawn.x.
    // Note: slot 1's facing yaw is π (face −X), so "W" should
    // move the player toward −X.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(3); // slot 3 → spawn 1, yaw π
    peers.peerActivate(pp, 3, spawn.position, spawn.yaw);
    const start_x = pp.players[3].position.x();

    var w_cmd = input_state.zero_command;
    w_cmd.move_forward = 1;
    var stub: StubLookup = .{
        .target_slot = 3,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = w_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    var i: u32 = 0;
    while (i < 16) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Slot 3 faces −X (yaw = π), so W moves −X. The motion is at
    // least 0.5 m over 0.125 s of 6 m/s walking minus collision
    // overhead — expect a measurable drop in x.
    try testing.expect(pp.players[3].position.x() < start_x - 0.3);

    // Snapshot side: player_count == 2 (local + slot 3); the peer
    // is packed at players[1].
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 2), view.latest.player_count);
    try testing.expect(view.latest.players[1].transform.position.x() < start_x - 0.3);
    // Stub called once per tick (one active slot).
    try testing.expectEqual(@as(u32, 16), stub.calls_total);
}

test "peer apply: null lookup result carries forward last_input_cmd" {
    // Set up a stub that returns a W-held command for ticks 1..5
    // (sim's tick_index is 0 at the first tickOnce; it increments
    // post-publish so the first lookup uses tick=0 — we make the
    // stub miss tick 0 deliberately to verify the carry-forward
    // path handles the first-tick case too).
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(0); // slot 0 → spawn 0, yaw 0
    peers.peerActivate(pp, 0, spawn.position, spawn.yaw);
    const start_x = pp.players[0].position.x();

    var w_cmd = input_state.zero_command;
    w_cmd.move_forward = 1;
    var stub: StubLookup = .{
        .target_slot = 0,
        .start_tick = 1,
        .end_tick = 5, // ticks 6+ return null → carry-forward
        .cmd = w_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    var i: u32 = 0;
    while (i < 16) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Slot 0 at spawn 0 faces +X (yaw=0), so W moves +X. With
    // 16 ticks of forward motion (5 fresh, 11 carry-forward),
    // x should have advanced from −10 by a measurable amount.
    try testing.expect(pp.players[0].position.x() > start_x + 0.3);

    // `last_input_tick` records the last *fresh* application;
    // the stub's last hit is tick 5, so this should be 5 even
    // after 16 ticks total.
    try testing.expectEqual(@as(u32, 5), pp.last_input_tick[0]);
    // The cached command is the W-held one (carry-forward leaves
    // it intact).
    try testing.expectEqual(@as(f32, 1), pp.last_input_cmd[0].move_forward);
}

test "peer apply: snapshot packs active slots compactly in ascending order" {
    // Activate slots 2 and 7 (not 0/1). After one tick the snapshot's
    // `players[1]` should be slot 2 and `players[2]` should be slot 7
    // — compact packing per the snapshot-slot-mapping doc.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Distinct yaws so we can fingerprint each slot in the snapshot.
    peers.peerActivate(pp, 2, math.Vec3.init(5, 5, 1), 0.1);
    peers.peerActivate(pp, 7, math.Vec3.init(-5, -5, 1), 0.7);

    var stub: StubLookup = .{
        .target_slot = 999, // matches no slot
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 3), view.latest.player_count);
    // Slot 2 (yaw 0.1) lands at snapshot index 1.
    try testing.expectApproxEqAbs(@as(f32, 0.1), view.latest.players[1].look_yaw, 1e-6);
    // Slot 7 (yaw 0.7) lands at snapshot index 2.
    try testing.expectApproxEqAbs(@as(f32, 0.7), view.latest.players[2].look_yaw, 1e-6);
    // Stub was called for both active slots every tick.
    try testing.expectEqual(@as(u32, 2), stub.calls_total);
}

test "peer apply: deactivate mid-run removes the peer from subsequent snapshots" {
    // Activate a peer, tick a few times, deactivate, tick again.
    // The post-deactivate snapshot should drop the peer's slot.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 4, math.Vec3.init(5, 0, 1), 0);
    var stub: StubLookup = .{
        .target_slot = 4,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 2), snapshot.renderClaim(rig.snapshots).latest.player_count);

    peers.peerDeactivate(pp, 4);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 1), snapshot.renderClaim(rig.snapshots).latest.player_count);
}

test "peer apply: detach via null re-enables the offline path" {
    // After detaching, sim behaves like Pass 7 — even an
    // already-active peer slot is invisible because the snapshot
    // writer short-circuits on `peer_players == null`.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(5, 0, 1), 0);
    var stub: StubLookup = .{
        .target_slot = 1,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 2), snapshot.renderClaim(rig.snapshots).latest.player_count);

    // Detach by clearing all three pointers.
    simAttachPeerPlayers(&rig.sim, null, null, null);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 1), snapshot.renderClaim(rig.snapshots).latest.player_count);
    // Stub call count didn't bump on the second tick (no apply).
    try testing.expectEqual(@as(u32, 1), stub.calls_total);
}

// =============================================================================
// Pass 8.7.4 — player_ids writer
// =============================================================================
//
// These tests verify that `writePlayers` populates the
// `player_ids[]` parallel array correctly:
//
//   * Slot 0 is always `PLAYER_ID_HOST`.
//   * Active peer slots get their connection-slot index.
//   * Trailing slots get `PLAYER_ID_NONE`.
//
// The identity producer feeds the wire-format `player_ids` block
// and ultimately the client's reconcile lookup. A miss here would
// silently corrupt multi-peer slot identification on the client.

test "player_ids: offline (no peer_players) writes HOST at slot 0 and NONE elsewhere" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.player_count);
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, view.latest.player_ids[0]);
    // Every trailing slot is the producer-hygiene sentinel.
    var i: u32 = 1;
    while (i < limits.MAX_PLAYERS) : (i += 1) {
        try testing.expectEqual(snapshot.PLAYER_ID_NONE, view.latest.player_ids[i]);
    }
}

test "player_ids: active peers get their connection slot index in ascending order" {
    // Activate connection slots 2 and 7. After one tick the
    // snapshot's `player_ids[1] = 2` and `player_ids[2] = 7` —
    // mirroring the compact packing in `players[]`.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 2, math.Vec3.init(5, 5, 1), 0.0);
    peers.peerActivate(pp, 7, math.Vec3.init(-5, -5, 1), 0.0);

    var stub: StubLookup = .{
        .target_slot = 999,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 3), view.latest.player_count);
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, view.latest.player_ids[0]);
    // Compact packing preserves connection-slot ascending order.
    try testing.expectEqual(@as(u8, 2), view.latest.player_ids[1]);
    try testing.expectEqual(@as(u8, 7), view.latest.player_ids[2]);
    // Trailing slots zeroed out.
    try testing.expectEqual(snapshot.PLAYER_ID_NONE, view.latest.player_ids[3]);
    try testing.expectEqual(
        snapshot.PLAYER_ID_NONE,
        view.latest.player_ids[limits.MAX_PLAYERS - 1],
    );
}

test "player_ids: deactivate shifts ids down and clears the freed slot" {
    // Activate connection slots 1 and 4. Tick once: ids = [HOST, 1, 4].
    // Deactivate slot 1. Tick again: ids = [HOST, 4, NONE, ...].
    // This is the multi-peer regression the whole pass exists for —
    // a cached "my slot = 2" would now point at NONE (or wrap to a
    // newly-joined peer); the per-snapshot id scan keeps the client
    // looking at the right entry.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(5, 0, 1), 0.0);
    peers.peerActivate(pp, 4, math.Vec3.init(-5, 0, 1), 0.0);

    var stub: StubLookup = .{
        .target_slot = 999,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    {
        const view = snapshot.renderClaim(rig.snapshots);
        try testing.expectEqual(@as(u8, 1), view.latest.player_ids[1]);
        try testing.expectEqual(@as(u8, 4), view.latest.player_ids[2]);
    }

    // Connection slot 1 drops; only slot 4 remains active.
    peers.peerDeactivate(pp, 1);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    {
        const view = snapshot.renderClaim(rig.snapshots);
        try testing.expectEqual(@as(u32, 2), view.latest.player_count);
        try testing.expectEqual(snapshot.PLAYER_ID_HOST, view.latest.player_ids[0]);
        try testing.expectEqual(@as(u8, 4), view.latest.player_ids[1]);
        // Old slot index 2 (where peer 4 used to be) is now NONE.
        try testing.expectEqual(snapshot.PLAYER_ID_NONE, view.latest.player_ids[2]);
    }
}

// =============================================================================
// Pass 8.7.5 — per-peer weapon state
// =============================================================================
//
// These tests pin three invariants:
//
//   1. A peer holding fire produces a non-zero `shots_fired` and
//      the one-tick `PLAYER_FLAG_FIRING` in its snapshot block.
//   2. The peer's hitscan output (tracer + audio events + decals
//      on hit) flows into the *shared* rings owned by sim — so
//      remote clients see the peer's shot through the same render
//      and audio paths that the host's own shot uses.
//   3. A re-activation (respawn) clears the peer's weapon state
//      so `shots_fired` does not appear to jump backwards from
//      a remote client's viewpoint after a reconnect.
//
// Each test pulls a stub `FrameCommand` with `fire = 1` through
// the lookup callback. Sim's tick order (player → peer player +
// peer weapon → local weapon) is exercised end-to-end — the same
// path the engine uses in server mode.

test "peer fire: held trigger increments shots_fired and sets FIRING flag" {
    // Sixteen ticks fit one complete burst, with shots at 0, 6 and 12.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Slot 3 sits at spawn 1 facing −X — the shot ray will hit
    // the box-map's −X wall and emit a decal + an impact audio
    // event. We don't read those here; the next test verifies
    // them. This one fingerprints `shots_fired` only.
    peers.peerActivate(pp, 3, math.Vec3.init(10, 0, 1), std.math.pi);
    // Nudge the host off the peer's y=0 firing line so the level
    // shot hits the wall (the test's intent) instead of the host's
    // head — a headshot would damage the host at tick 0, which this
    // shot-count test does not want.
    rig.sim.player.position = math.Vec3.init(0, 5, pawn.PLAYER_HEIGHT * 0.5);

    var fire_cmd = input_state.zero_command;
    fire_cmd.fire = 1;
    var stub: StubLookup = .{
        .target_slot = 3,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fire_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    var i: u32 = 0;
    while (i < 16) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 3), pp.weapons[3].shots_fired);

    // The most recent snapshot reflects the peer's counter at
    // `players[1]`. The local player owns slot 0 and has zero
    // shots (no fire on the *frame* command we passed to
    // `tickOnce`).
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 2), view.latest.player_count);
    try testing.expectEqual(@as(u32, 0), view.latest.players[0].shots_fired);
    try testing.expectEqual(@as(u32, 3), view.latest.players[1].shots_fired);
}

test "peer fire: FIRING flag pulses on the fire tick, clears on the cooldown tick" {
    // Tick 0: cooldown=0, fire pulled → FIRES, flag set in
    // snapshot. Tick 1: the next round is still on cooldown —
    // the flag must be cleared. The flag is one-tick (Pass 7.3
    // semantics) and the snapshot writer reads it post-update.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 0, math.Vec3.init(-10, 0, 1), 0);
    // Keep the host off the peer's y=0 ray so the level shot doesn't
    // headshot the host at tick 0. This test only cares
    // about the FIRING flag pulse, not damage.
    rig.sim.player.position = math.Vec3.init(0, 5, pawn.PLAYER_HEIGHT * 0.5);

    var fire_cmd = input_state.zero_command;
    fire_cmd.fire = 1;
    var stub: StubLookup = .{
        .target_slot = 0,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fire_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    // Tick 0 fires.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    {
        const view = snapshot.renderClaim(rig.snapshots);
        try testing.expectEqual(@as(u32, 1), view.latest.players[1].shots_fired);
        try testing.expect(
            (view.latest.players[1].flags & snapshot.PLAYER_FLAG_FIRING) != 0,
        );
    }

    // Tick 1: still holding fire but cooldown blocks — FIRING bit
    // clears, shots_fired stays at 1.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    {
        const view = snapshot.renderClaim(rig.snapshots);
        try testing.expectEqual(@as(u32, 1), view.latest.players[1].shots_fired);
        try testing.expectEqual(
            @as(u16, 0),
            view.latest.players[1].flags & snapshot.PLAYER_FLAG_FIRING,
        );
    }
}

test "peer fire: pushes tracer + audio events into the shared rings" {
    // The peer fires once; verify both the shared tracer ring and
    // the shared audio-event SPSC ring received the corresponding
    // entries. CLAUDE rule 8 — control plane (player + weapon)
    // and data plane (tracer + audio) are batched separately.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Spawn the peer at the +X spawn point (facing −X). The shot
    // ray will travel toward the −X wall — a finite hit on the
    // box-map BVH. That gives us a decal + an impact audio event
    // in addition to the always-emitted tracer + fire event.
    peers.peerActivate(pp, 1, math.Vec3.init(10, 0, 1), std.math.pi);

    // Pass 7.7 follow-up: decals are now only emitted on
    // `kind == .world` hits (capsule hits used to also stamp
    // decals, leaving floating bullet holes when the target
    // moved). The host's default spawn is `(-10, 0, 0.9)` —
    // exactly on the peer's line of fire to the −X wall — so
    // the peer's ray would resolve to a `.capsule` hit on the
    // host and produce zero decals. Nudge the host off-axis to
    // preserve the test's intent ("peer fires, hits the wall,
    // stamps a decal") without coupling to the box-map's exact
    // geometry. CLAUDE rule 11: positive form on the post-move
    // invariant — the host's new y=5 places it well clear of
    // any +X → −X ray.
    rig.sim.player.position = math.Vec3.init(-10, 5, pawn.PLAYER_HEIGHT * 0.5);

    var fire_cmd = input_state.zero_command;
    fire_cmd.fire = 1;
    var stub: StubLookup = .{
        .target_slot = 1,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fire_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    // Pre-tick: rings are empty.
    try testing.expectEqual(@as(u64, 0), audio_event_ring.pendingCount(rig.audio_events));

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Peer's `shots_fired == 1`.
    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);

    // Tracer ring: the peer pushed one tracer this tick. The
    // snapshot's `tracer_count` reflects the same — sim writes
    // them out from the live ring inside `writeSnapshot`.
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.tracer_count);

    // Audio ring: at minimum a fire event, plus an impact event
    // when the shot lands on geometry. The box-map's −X wall is
    // ~22 m away from the +10 spawn, so the ray hits within
    // `HITSCAN_MAX_RANGE_M = 128 m` and an impact event fires.
    try testing.expectEqual(@as(u64, 2), audio_event_ring.pendingCount(rig.audio_events));

    // Decal: the impact left a mark on the −X wall.
    try testing.expect(view.latest.decal_count >= 1);
}

test "peer fire: deactivate + reactivate clears shots_fired (respawn)" {
    // The reconnect / respawn invariant. A peer fires a shot;
    // its `shots_fired` reads 1 in the snapshot. The peer drops
    // (deactivate), reconnects (activate again), the snapshot
    // must show `shots_fired = 0` so remote clients' muzzle-flash
    // diff logic ("counter went up since last frame → flash")
    // doesn't see a phantom shot from before the reconnect.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 6, math.Vec3.init(-10, 0, 1), 0);
    // Host off the peer's y=0 ray — avoids a tick-0 headshot kill
    // that's irrelevant to this respawn/counter test.
    rig.sim.player.position = math.Vec3.init(0, 5, pawn.PLAYER_HEIGHT * 0.5);

    var fire_cmd = input_state.zero_command;
    fire_cmd.fire = 1;
    var stub: StubLookup = .{
        .target_slot = 6,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fire_cmd,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    // Fire one shot.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 1), pp.weapons[6].shots_fired);

    // Drop the peer, then bring it back up. The reactivate must
    // reset the weapon — the peer_players test pins that, this
    // test pins the snapshot-visible consequence.
    peers.peerDeactivate(pp, 6);
    peers.peerActivate(pp, 6, math.Vec3.init(-10, 0, 1), 0);
    try testing.expectEqual(@as(u32, 0), pp.weapons[6].shots_fired);

    // Tick once more without firing (stub still returns fire=1,
    // but now the cooldown is fresh — the *first* tick after
    // reactivate fires again, so the snapshot reads 1 again).
    // Override the stub to return *not firing* this time so we
    // can assert the post-respawn snapshot starts at 0.
    stub.cmd = input_state.zero_command;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 2), view.latest.player_count);
    try testing.expectEqual(@as(u32, 0), view.latest.players[1].shots_fired);
    try testing.expectEqual(
        @as(u16, 0),
        view.latest.players[1].flags & snapshot.PLAYER_FLAG_FIRING,
    );
}

test "peer fire: two peers firing land independent shots_fired in slot order" {
    // Activate two peers, both firing. After one tick each
    // increments its own counter to 1; their snapshot slots
    // (compact-packed by ascending connection slot) reflect that.
    // Audio ring should hold their fire events plus any impacts —
    // we just assert the count is non-zero and the per-peer
    // counters are independent.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Two distinct spawn positions — the box-map BVH catches
    // each shot at a different wall, so the rays produce
    // independent decals + impact events.
    peers.peerActivate(pp, 2, math.Vec3.init(-10, 0, 1), 0);
    peers.peerActivate(pp, 5, math.Vec3.init(10, 0, 1), std.math.pi);

    // Custom stub that fires for *both* target slots. The
    // existing `StubLookup` only matches a single slot, so we
    // route through a slightly more general stub below.
    var fire_stub: TwoSlotFireStub = .{
        .slot_a = 2,
        .slot_b = 5,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&fire_stub), twoSlotFireLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Each peer fired exactly once.
    try testing.expectEqual(@as(u32, 1), pp.weapons[2].shots_fired);
    try testing.expectEqual(@as(u32, 1), pp.weapons[5].shots_fired);

    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 3), view.latest.player_count);
    // Slot 2 lands at snapshot index 1, slot 5 at index 2 —
    // compact-packed ascending order.
    try testing.expectEqual(@as(u32, 1), view.latest.players[1].shots_fired);
    try testing.expectEqual(@as(u32, 1), view.latest.players[2].shots_fired);
    // Both FIRING bits set this tick.
    try testing.expect(
        (view.latest.players[1].flags & snapshot.PLAYER_FLAG_FIRING) != 0,
    );
    try testing.expect(
        (view.latest.players[2].flags & snapshot.PLAYER_FLAG_FIRING) != 0,
    );
    // Two tracers in flight (one per peer).
    try testing.expectEqual(@as(u32, 2), view.latest.tracer_count);
}

/// Stub state for `twoSlotFireLookupFn` — returns a fire-held
/// command for two specific slots, null for everything else.
/// Used by the multi-peer firing test above.
const TwoSlotFireStub = struct {
    slot_a: u32,
    slot_b: u32,
    /// Incremented every callback invocation regardless of outcome.
    calls_total: u32,
};

fn twoSlotFireLookupFn(
    ctx: *anyopaque,
    slot: u32,
    tick: u64,
) ?input_state.FrameCommand {
    _ = tick;
    const s: *TwoSlotFireStub = @ptrCast(@alignCast(ctx));
    s.calls_total += 1;
    if (slot != s.slot_a and slot != s.slot_b) return null;
    var cmd = input_state.zero_command;
    cmd.fire = 1;
    return cmd;
}

// =============================================================================
// Pass 8.7.6 — player history recording tests
// =============================================================================
//
// These tests build a sim, attach a `PlayerHistory` ring, drive a
// few `tickOnce` calls, and verify the ring fills in step with
// publish. No lag-comp consumption yet (that lands in 8.7.7);
// this pass is the data-substrate-plus-wiring half of the
// rewind path.

fn allocPlayerHistory(allocator: std.mem.Allocator) !*pose_history.PlayerHistory {
    const h = try allocator.create(pose_history.PlayerHistory);
    pose_history.playerHistoryInitInPlace(h);
    return h;
}

test "player_history: no attach → ring stays empty (regression guard)" {
    // The default attach state is null. Sim should behave exactly
    // like Pass 8.7.5 — no recording on either side, regardless
    // of how many ticks run.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    // Allocate a ring but *don't* attach it. The ring's counters
    // must stay at zero.
    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u64, 0), h.recorded_total);
    try testing.expectEqual(@as(u32, 0), h.latest_tick);
}

test "player_history: attached → records once per tick keyed by published tick" {
    // Drive sim through N ticks with the history attached, then
    // walk the ring and verify each published tick is found at
    // the matching key. The very first tick (`tick_index == 0`)
    // is skipped (sentinel preservation); subsequent ticks land
    // monotonically in the ring.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    // 5 ticks: publishes carry tick = 0, 1, 2, 3, 4 (pre-increment).
    var i: u32 = 0;
    while (i < 5) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Tick 0 is the sentinel — not recorded. The filter sits in
    // `tickOnce` (the outer `if (tick_index > 0)`), so the
    // recorder is never even called for tick 0 — hence
    // `skipped_tick_zero_total` stays at 0. A test that bypasses
    // `tickOnce` and calls `playerHistoryRecord(h, 0, ...)`
    // directly *does* bump that counter (see
    // `player_history.zig`'s own test suite).
    try testing.expect(pose_history.playerHistoryLookup(h, 0) == null);
    try testing.expectEqual(@as(u64, 0), h.skipped_tick_zero_total);

    // Ticks 1..4 land.
    try testing.expectEqual(@as(u64, 4), h.recorded_total);
    try testing.expectEqual(@as(u32, 4), h.latest_tick);
    var t: u32 = 1;
    while (t <= 4) : (t += 1) {
        const slot = pose_history.playerHistoryLookup(h, t);
        try testing.expect(slot != null);
        try testing.expectEqual(t, slot.?.tick);
        // Local player only — host at slot 0, no peers.
        try testing.expectEqual(@as(u32, 1), slot.?.player_count);
        try testing.expectEqual(snapshot.PLAYER_ID_HOST, slot.?.player_ids[0]);
    }
}

test "player_history: recorded pose tracks the local player's motion" {
    // Drive sim with W held; the player walks along +X. The
    // recorded `players[0].position.x` for each tick must reflect
    // the published x at that tick — the rewind path's whole
    // reason to exist is that the recorded pose is the wire-image
    // pose, not a stale or future one.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    var i: u32 = 0;
    while (i < 8) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // First recorded tick is 1 (tick 0 is the sentinel).
    const t1 = pose_history.playerHistoryLookup(h, 1);
    try testing.expect(t1 != null);
    const t7 = pose_history.playerHistoryLookup(h, 7);
    try testing.expect(t7 != null);

    // Monotonic x-position: a later tick must be further along
    // than an earlier one. (Exact values depend on the player
    // capsule's sweep; the monotonic property is the invariant.)
    try testing.expect(t7.?.players[0].position.x() > t1.?.players[0].position.x());
}

test "player_history: recorded entry matches the published snapshot byte-for-byte for the player block" {
    // The recorder reads from the same `buf` the publish path
    // hands to render. After publish, the renderer's view of
    // `players[0]` and the history's record for that same tick
    // must agree on every field — otherwise the future lag-comp
    // rewind would be operating on a different image than the
    // client saw.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    cmd.move_right = 0.5;
    var i: u32 = 0;
    while (i < 3) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Latest published is tick 2.
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u64, 2), view.latest.tick);
    const recorded = pose_history.playerHistoryLookup(h, 2);
    try testing.expect(recorded != null);

    // Fields that the recorder reads must match the snapshot.
    const snap_p0 = &view.latest.players[0];
    const rec_p0 = &recorded.?.players[0];
    try testing.expectEqual(snap_p0.transform.position.x(), rec_p0.position.x());
    try testing.expectEqual(snap_p0.transform.position.y(), rec_p0.position.y());
    try testing.expectEqual(snap_p0.transform.position.z(), rec_p0.position.z());
    try testing.expectEqual(snap_p0.look_yaw, rec_p0.yaw);
    try testing.expectEqual(snap_p0.look_pitch, rec_p0.pitch);
    const expected_on_ground = (snap_p0.flags & snapshot.PLAYER_FLAG_ON_GROUND) != 0;
    try testing.expectEqual(expected_on_ground, rec_p0.on_ground);
}

test "player_history: with peers attached, recorded entry carries every active peer" {
    // Stand up two active peer slots, drive one tick, and verify
    // the recorded slot reflects the same compact packing the
    // snapshot writer produced: host at slot 0, peers in
    // connection-slot ascending order at 1..count.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    peers.peerActivate(pp, 2, math.Vec3.init(5, 0, 1), 0);
    peers.peerActivate(pp, 7, math.Vec3.init(-5, 0, 1), 0);

    var stub: StubLookup = .{
        .target_slot = 999, // no slot matches; all peers carry forward zero_command
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    // Two ticks so we record at least one non-sentinel slot.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const slot = pose_history.playerHistoryLookup(h, 1);
    try testing.expect(slot != null);
    try testing.expectEqual(@as(u32, 3), slot.?.player_count); // host + 2 peers
    try testing.expectEqual(snapshot.PLAYER_ID_HOST, slot.?.player_ids[0]);
    try testing.expectEqual(@as(u8, 2), slot.?.player_ids[1]);
    try testing.expectEqual(@as(u8, 7), slot.?.player_ids[2]);
    try testing.expectEqual(snapshot.PLAYER_ID_NONE, slot.?.player_ids[3]);
}

test "player_history: detach via null re-enables the no-record path mid-run" {
    // After detaching, subsequent ticks must not record. The
    // already-recorded entries stay in the ring (the detach is a
    // no-op on the stored slots), but the counters stop
    // advancing. CLAUDE rule 11: positive invariant on the
    // post-detach side.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command); // tick 0 (sentinel; no record)
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command); // tick 1 → recorded
    try testing.expectEqual(@as(u64, 1), h.recorded_total);

    // Detach and run more ticks. The counter must not advance.
    simAttachPlayerHistory(&rig.sim, null);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u64, 1), h.recorded_total);
}

// -----------------------------------------------------------------------------
// Pass 8.7.7 — view_tick capture tests
// -----------------------------------------------------------------------------
//
// These tests verify the firer's reported `view_tick` rides through
// sim's per-peer apply path and lands in
// `pp.last_input_view_tick[slot]` exactly when a fresh input
// arrives. A carry-forward tick (lookup returned null) must NOT
// touch the field — the previous fresh value is the rewind target
// for the next shot. CLAUDE rule 11 (positive form): each test
// pins one half of the invariant explicitly.

test "view_tick: fresh peer input refreshes pp.last_input_view_tick" {
    // Stub returns a command with view_tick = 7 for every tick.
    // After one tick of apply, slot 4's view_tick field should
    // hold exactly 7 — the wire value, not the sim tick.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(4);
    peers.peerActivate(pp, 4, spawn.position, spawn.yaw);

    var fresh = input_state.zero_command;
    fresh.view_tick = 7;
    var stub: StubLookup = .{
        .target_slot = 4,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fresh,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 7), pp.last_input_view_tick[4]);
    // Last-input-tick is the sim tick the apply ran at (0 here,
    // before sim's post-publish increment), distinct from
    // view_tick (the *peer's* reported snapshot tick).
    try testing.expectEqual(@as(u32, 0), pp.last_input_tick[4]);
}

test "view_tick: carry-forward tick does NOT overwrite stored view_tick" {
    // Stub returns a command with view_tick = 42 for ticks 0..0
    // only; subsequent ticks return null. The fresh-hit on tick 0
    // should set `pp.last_input_view_tick[1] = 42`; subsequent
    // carry-forward ticks must leave the field alone (the peer's
    // last *stated* view tick is still 42 — the rewind target
    // for the next shot fired during the streak).
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(1);
    peers.peerActivate(pp, 1, spawn.position, spawn.yaw);

    var fresh = input_state.zero_command;
    fresh.view_tick = 42;
    var stub: StubLookup = .{
        .target_slot = 1,
        .start_tick = 0,
        .end_tick = 0, // fresh-hit only at tick_index == 0
        .cmd = fresh,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    // Tick 0: fresh hit.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 42), pp.last_input_view_tick[1]);

    // Ticks 1..4: stub returns null → carry-forward. The view_tick
    // field must remain 42 — not get overwritten with 0 or with
    // the carried-forward `last_input_cmd[1].view_tick` (which is
    // 42 anyway, but the test pins the no-overwrite invariant).
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        try testing.expectEqual(@as(u32, 42), pp.last_input_view_tick[1]);
    }
}

test "view_tick: starts at 0 and stays at 0 with no fresh input" {
    // A peer that connects but never sends a packet (or whose
    // packets all drop) must leave `last_input_view_tick` at 0
    // — the rewind path's "no rewind requested" sentinel.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(0);
    peers.peerActivate(pp, 0, spawn.position, spawn.yaw);

    // Stub returns null for every tick (target_slot mismatched).
    var stub: StubLookup = .{
        .target_slot = 99, // never matches slot 0
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = input_state.zero_command,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    var i: u32 = 0;
    while (i < 8) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[0]);
}

test "view_tick: peer respawn (re-activate) zeroes the stored view_tick" {
    // After a fresh hit sets `last_input_view_tick[2] = 100`, a
    // re-activate (respawn semantics) must zero the field. A peer
    // that disconnects + reconnects into the same slot must not
    // carry their previous session's last view_tick — it would
    // fall outside the new session's rewind window and produce
    // out-of-window-drops on every shot.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const spawn = peers.peerSpawnForSlot(2);
    peers.peerActivate(pp, 2, spawn.position, spawn.yaw);

    var fresh = input_state.zero_command;
    fresh.view_tick = 100;
    var stub: StubLookup = .{
        .target_slot = 2,
        .start_tick = 0,
        .end_tick = std.math.maxInt(u64),
        .cmd = fresh,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), stubLookupFn);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(@as(u32, 100), pp.last_input_view_tick[2]);

    // Re-activate: zeroes view_tick along with last_input_cmd /
    // last_input_tick / weapon state.
    peers.peerActivate(pp, 2, spawn.position, spawn.yaw);
    try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[2]);
}

test "view_tick: multiple peers carry independent view_tick values" {
    // Two peers, two different reported view_ticks. The capture
    // path must keep them in their own slots; a future bug that
    // swapped indices or aliased the field would silently route
    // peer A's hitscan against peer B's rewind target.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    const sa = peers.peerSpawnForSlot(0);
    peers.peerActivate(pp, 0, sa.position, sa.yaw);
    const sb = peers.peerSpawnForSlot(5);
    peers.peerActivate(pp, 5, sb.position, sb.yaw);

    // Stub that returns slot-dependent view_ticks. Re-implement
    // the dispatch inline because `StubLookup` only carries one
    // canned cmd; the simpler approach is a dedicated stub.
    const TwoSlot = struct {
        cmd_for_slot_0: input_state.FrameCommand,
        cmd_for_slot_5: input_state.FrameCommand,
        calls_total: u32,
    };
    const ts_fn = struct {
        fn lookup(ctx: *anyopaque, slot: u32, _: u64) ?input_state.FrameCommand {
            const s: *TwoSlot = @ptrCast(@alignCast(ctx));
            s.calls_total += 1;
            if (slot == 0) return s.cmd_for_slot_0;
            if (slot == 5) return s.cmd_for_slot_5;
            return null;
        }
    };

    var cmd_a = input_state.zero_command;
    cmd_a.view_tick = 11;
    var cmd_b = input_state.zero_command;
    cmd_b.view_tick = 22;
    var ts: TwoSlot = .{
        .cmd_for_slot_0 = cmd_a,
        .cmd_for_slot_5 = cmd_b,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&ts), ts_fn.lookup);

    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 11), pp.last_input_view_tick[0]);
    try testing.expectEqual(@as(u32, 22), pp.last_input_view_tick[5]);
    // The unrelated slots stay at the init-time 0.
    try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[1]);
    try testing.expectEqual(@as(u32, 0), pp.last_input_view_tick[31]);
    // Two active slots → two lookup calls.
    try testing.expectEqual(@as(u32, 2), ts.calls_total);
}

// -----------------------------------------------------------------------------
// Pass 8.7.9 — lag-comp rewind orchestration tests
// -----------------------------------------------------------------------------
//
// These tests sit at the seam between sim's per-peer apply loop
// and the new capsule-aware hitscan path. The substrate (the
// `PlayerHistory` ring + the `rayIntersectCapsule` primitive +
// the `traceShotWithCapsules` wrapper) is already tested in its
// own files; here we verify the *wiring* through
// `applyOnePeerInput` (rewind → build capsules → weapons.update
// → counter bumps).
//
// Each test follows the same shape: build a rig, attach a
// `PlayerHistory`, activate one or more peers, run a few ticks
// to fill the ring, then drive a fire-tick with a chosen
// `view_tick` and inspect the resulting counter state.

/// Stub that returns a fire-held command for one slot with a
/// configurable `view_tick`. Lets each test pin one specific
/// view-tick scenario without a parallel state machine.
const FireWithViewTickStub = struct {
    target_slot: u32,
    view_tick: u32,
    fire_value: f32,
    calls_total: u32,
    weapon: snapshot.WeaponKind = .rifle,
};

fn fireWithViewTickLookupFn(
    ctx: *anyopaque,
    slot: u32,
    _: u64,
) ?input_state.FrameCommand {
    const s: *FireWithViewTickStub = @ptrCast(@alignCast(ctx));
    s.calls_total += 1;
    if (slot != s.target_slot) return null;
    var cmd = input_state.zero_command;
    cmd.fire = s.fire_value;
    cmd.view_tick = s.view_tick;
    cmd.weapon = s.weapon;
    return cmd;
}

/// World-space centre of a standing player's *body* hit-volume,
/// given its spawn xy. Players auto-lift their capsule centre to
/// `PLAYER_HEIGHT/2`, and the body volume sits `BODY_CENTER_Z_OFFSET_M`
/// below that. Test helper for aiming a firer squarely at the torso
/// (a body shot) rather than the head — the eye line (1.6 m) falls in
/// the head band, so a *level* shot between equal-height players is a
/// headshot.
fn bodyCentreWorld(spawn_x: f32, spawn_y: f32) math.Vec3 {
    return math.Vec3.init(
        spawn_x,
        spawn_y,
        pawn.PLAYER_HEIGHT * 0.5 + pawn.BODY_CENTER_Z_OFFSET_M,
    );
}

/// Point `firer`'s look direction (yaw + pitch) straight at
/// `target_world` from its eye. Test helper used by the body-damage
/// tests to aim down into the torso; with zero mouse delta in the
/// stub command, `player.update` preserves the angles set here.
fn aimLookAt(firer: *pawn.Player, target_world: math.Vec3) void {
    const eye = pawn.eyePosition(firer);
    const dx = target_world.x() - eye.x();
    const dy = target_world.y() - eye.y();
    const dz = target_world.z() - eye.z();
    const horiz = std.math.sqrt(dx * dx + dy * dy);
    assert(horiz > 0.0); // Test geometry never fires straight up/down.
    firer.yaw = std.math.atan2(dy, dx);
    firer.pitch = std.math.atan2(dz, horiz);
}

test "lagcomp: no player_history attached → fires route through world-only path" {
    // The pre-8.7.9 regression guard. With no history attached,
    // peers still fire — they just can't hit other peers because
    // the capsule path is never built. Every counter on a
    // freshly-allocated (but un-attached) history stays at 0.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Peer at the +X spawn facing −X → shots travel toward the
    // −X wall. Without history, the capsule list is empty so
    // the fire takes the world-only path and lands on the wall.
    peers.peerActivate(pp, 1, math.Vec3.init(10, 0, 1), std.math.pi);
    // Host off the peer's y=0 ray so the no-history live-capsule
    // fire lands on the wall, not the host's head — a headshot
    // would one-tap the host at tick 0 and trip the respawn check.
    // The lag-comp counters this test asserts are unaffected.
    rig.sim.player.position = math.Vec3.init(0, 5, pawn.PLAYER_HEIGHT * 0.5);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 5, // would be a valid rewind if attached
        .fire_value = 1,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Allocate — but DO NOT attach — a history. The counters must
    // not advance.
    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);

    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u64, 0), h.rewound_fires_total);
    try testing.expectEqual(@as(u64, 0), h.capsule_hits_total);
    try testing.expectEqual(@as(u64, 0), h.out_of_window_drops_total);
}

test "lagcomp: view_tick = 0 (no rewind requested) → no counter bumps" {
    // Even with history attached, a peer that hasn't reported a
    // view_tick yet (just connected, no snapshot decoded) must
    // not bump any lag-comp counter. The fire still happens; it
    // just goes through the world-only path. CLAUDE rule 11:
    // positive form ("only fires with a real rewind request
    // bump the counter").
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(10, 0, 1), std.math.pi);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0, // peer never reported a view_tick
        .fire_value = 1,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    // Run enough ticks that the peer fires at least once (the
    // 13-tick cooldown means the first tick fires).
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Peer fired once — verify by checking shots_fired.
    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    // No rewind counter touched.
    try testing.expectEqual(@as(u64, 0), h.rewound_fires_total);
    try testing.expectEqual(@as(u64, 0), h.capsule_hits_total);
    try testing.expectEqual(@as(u64, 0), h.out_of_window_drops_total);
}

test "lagcomp: in-window view_tick → rewound_fires_total bumps once per fire" {
    // The happy path. Fill the ring with a few ticks of
    // recordings, then have the peer fire with a view_tick
    // inside the window. Each fire bumps `rewound_fires_total`
    // exactly once.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(10, 0, 1), std.math.pi);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    // Phase 1: 5 ticks with no firing to fill the ring.
    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0, // no fire yet
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);
    var i: u32 = 0;
    while (i < 5) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Sanity: ring has recordings for ticks 1..4 (tick 0 sentinel).
    try testing.expect(h.latest_tick >= 1);
    const before_rewound = h.rewound_fires_total;

    // Phase 2: fire once with a valid in-window view_tick.
    stub.view_tick = 2;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    try testing.expectEqual(before_rewound + 1, h.rewound_fires_total);
}

test "lagcomp: capsule hit bumps capsule_hits_total" {
    // Activate two peers facing each other. The firer's view_tick
    // points at a recent recording where the target was visible.
    // The shot should resolve to a capsule hit; verify the
    // counter bumps.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Place peer 1 firing along +X (yaw=0) at z = capsule centre.
    // Place peer 2 along its line of fire so the capsule lies
    // between firer and the far wall. Yaw=0 with no pitch makes
    // the look direction +X; eye z = centre + EYE_HEIGHT_FROM_CENTER.
    peers.peerActivate(pp, 1, math.Vec3.init(-5, 0, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(5, 0, 1), 0);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // 4 ticks no-fire to fill the ring; ring records ticks 1..3.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Tick 4: peer 1 fires with view_tick = 3 (most-recent
    // recording). The capsule for peer 2 sits ~10 m away along
    // the +X axis; the shot must hit it.
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    // Counter contract: at least one rewind bump and at least
    // one capsule hit. Exact-equality would over-constrain the
    // test against the fire cadence; ‘>= 1’ is the load-bearing
    // invariant.
    try testing.expect(h.rewound_fires_total >= 1);
    try testing.expect(h.capsule_hits_total >= 1);
}

test "lagcomp: a shot reaches 25 ticks back and no further, whatever it claims" {
    // Peer 2 stands in front of peer 1, clear of the host, then steps aside. Peer 1 claims to
    // be looking at the last tick before that. The first shot is fired when
    // that tick is just within the cap, the second one tick too late.
    for ([_]u32{ 25, 26 }, [_]bool{ true, false }) |age, hits| {
        var rig = try TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);

        const pp = try allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        peers.peerActivate(pp, 1, math.Vec3.init(-5, 3, 1), 0);
        peers.peerActivate(pp, 2, math.Vec3.init(5, 3, 1), 0);

        const h = try allocPlayerHistory(testing.allocator);
        defer testing.allocator.destroy(h);
        simAttachPlayerHistory(&rig.sim, h);

        var stub: FireWithViewTickStub = .{ .target_slot = 1, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);
        for (0..40) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        const claimed = h.latest_tick;
        peers.peerActivate(pp, 2, math.Vec3.init(5, 9, 1), 0);
        for (0..age) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        try testing.expectEqual(claimed + age, h.latest_tick);

        stub.view_tick = claimed;
        stub.fire_value = 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        try testing.expectEqual(1, pp.weapons[1].shots_fired);
        try testing.expectEqual(hits, rig.sim.health.hp[2] < vitals.MAX_HP);
    }
}

test "lagcomp: firer's own slot is excluded from the capsule target list" {
    // A peer firing inside its own capsule must NOT register as
    // a self-hit. The capsule-builder skips the firer's row in
    // the rewound `player_ids[]` array; without that skip, the
    // shot's eye would be inside the firer's own capsule and
    // `rayIntersectCapsule` would report `t = 0` — every shot
    // would self-hit.
    //
    // Layout: place the peer 5 m off the host's spawn so the
    // host (always at slot 0 of the history) is *not* in the
    // peer's line of fire. That way a non-zero `capsule_hits`
    // counter can only come from a self-hit on the firer's own
    // row — the property under test.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Peer at (5, 0, *) facing +X. Host stays at the default
    // origin spawn (0, 0, ~0.9). The peer's shot heads toward
    // +X (the far wall), away from the host — host can't
    // intercept it. Only the peer's *own* row in the rewound
    // slot sits at (5, 0, ~0.9), inside the peer's eye position
    // — a failed self-exclusion would surface as a t=0 self-hit.
    peers.peerActivate(pp, 1, math.Vec3.init(5, 0, 1), 0);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Peer 1 fires against its own rewound slot (view_tick = 3).
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    // Rewind path ran (view_tick was in-window).
    try testing.expect(h.rewound_fires_total >= 1);
    // No capsule hit — self-exclusion worked. If it had failed,
    // the firer's own row in the rewound slot would have
    // produced a `t = 0` self-hit (origin inside capsule).
    try testing.expectEqual(@as(u64, 0), h.capsule_hits_total);
}

test "lagcomp: local player fire never bumps lag-comp counters" {
    // The local player runs through the same `weapons.update`
    // path but with `capsules = &.{}` (empty). Verify the
    // counters stay at 0 regardless of how often the local
    // player fires. The lag-comp orchestration lives strictly
    // inside `applyOnePeerInput`; the local player's tick site
    // (`tickOnce`) never touches the player history for capsules.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var cmd = input_state.zero_command;
    cmd.fire = 1;
    var i: u32 = 0;
    while (i < 16) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Sixteen ticks fit one full burst.
    try testing.expect(rig.sim.weapon.shots_fired >= 1);
    // No lag-comp counter touched — local player is never lag-
    // comped.
    try testing.expectEqual(@as(u64, 0), h.rewound_fires_total);
    try testing.expectEqual(@as(u64, 0), h.capsule_hits_total);
    try testing.expectEqual(@as(u64, 0), h.out_of_window_drops_total);
}

// -----------------------------------------------------------------------------
// Pass 8.7.10 — damage application + respawn loop tests
// -----------------------------------------------------------------------------
//
// These tests exercise the full damage → death → respawn pipeline
// end-to-end through `tickOnce`. They build on the 8.7.9 stubs
// (`FireWithViewTickStub` for one-peer fires) and the 8.7.6
// `allocPlayerHistory` helper.
//
// Setup convention for peer-vs-peer tests: peer 1 sits at
// (-10, 5, 1) facing +X (yaw=0); peer 2 sits at (10, 5, 1).
// Peer 1's ray is at y=5, well outside the host's 0.4 m capsule
// radius (host stays at the origin) — so the rewound capsule list
// (which includes the host's row alongside peer 2's) resolves to
// peer 2 alone. The 8.7.9 test "capsule hit bumps
// capsule_hits_total" used the on-axis (-5,0,*) / (5,0,*) layout
// because it only checked `>= 1` and didn't care *which* capsule
// got hit; the strict `damage_applied_total == 1` asserts here
// need the firer’s shot to land specifically on peer 2.
//
// All tests gate on `health.damage_applied_total`, `deaths_total`,
// `respawns_total`, or `hp[slot]` rather than reaching into the
// snapshot, so they’re robust against future snapshot-format
// changes. The "snapshot HP reflects damage" test is the one
// exception — it deliberately asserts on the wire-format byte
// `PlayerSnapshot.health` to pin the producer contract.

test "damage: peer 1 hits peer 2 once → hp[2] = MAX_HP - DAMAGE_PER_HIT" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    // Off-axis layout — see file-header note above. Host at
    // origin is NOT on peer 1's +X ray (y=5 is 5 m off-axis).
    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Aim into peer 2's torso — a level shot would clip the head
    // band (eye line 1.6 m) and one-tap, defeating the body-TTK
    // assertion below.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // 4 ticks of no-fire to fill the player-history ring.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Tick 4: peer 1 fires with view_tick = 3 (most-recent
    // recording). Single shot — sub-lethal at 25 dmg.
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    try testing.expectEqual(@as(u16, vitals.MAX_HP - vitals.DAMAGE_PER_HIT), rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.damage_applied_total);
    // Untouched slots stay at MAX_HP.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[1]);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
    // No kills yet.
    try testing.expectEqual(@as(u64, 0), rig.sim.health.deaths_total);
}

test "damage: a peer headshot kills on the fourth burst, after shields break" {
    // Eye-level fire exercises the actual head ray and damage resolver.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Deliberately do NOT re-aim: the spawn pose (pitch 0, yaw 0)
    // sends the ray level down the +X axis at eye height, straight
    // into peer 2's head.

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // 4 ticks of no-fire to fill the player-history ring.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // First shot hits a shielded head. Release the trigger for the
    // rest of this burst to exercise lag compensation on pending rounds.
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    try testing.expectEqual(@as(u16, 107), rig.sim.health.hp[2]);
    for (1..169) |offset| {
        stub.view_tick = h.latest_tick;
        stub.fire_value = if (offset >= 56) 1 else 0;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        if (offset == 12) try testing.expectEqual(@as(u16, 91), rig.sim.health.hp[2]);
        if (offset == 124) try testing.expectEqual(@as(u16, 43), rig.sim.health.hp[2]);
    }
    try testing.expectEqual(@as(u32, 10), pp.weapons[1].shots_fired);
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u64, 10), rig.sim.health.damage_applied_total);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.deaths_total);
    // Shooter + host untouched.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[1]);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
}

test "damage: held fire kills peer 2 after fifteen body hits" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Aim at the torso so hits do not receive the headshot bonus.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill ring with 4 no-fire ticks.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Hold fire through five bursts, refreshing the view tick for rewind.
    stub.view_tick = 3;
    stub.fire_value = 1;
    i = 0;
    while (i < 256) : (i += 1) {
        // Refresh view_tick to a recent in-window tick so the
        // capsule path keeps firing; the lag-comp window is
        // [latest - 127, latest] and `latest` advances each
        // tick, so a fixed `view_tick = 3` would drop out of
        // window after ~127 ticks. Use the most-recent
        // recorded tick.
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        if (rig.sim.health.hp[2] == 0) break;
    }

    // Peer 2 must be dead.
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.deaths_total);
    // death_tick was stamped to a non-sentinel value.
    try testing.expect(rig.sim.health.death_tick[2] >= 1);
    try testing.expectEqual(@as(u64, 15), rig.sim.health.damage_applied_total);
}

test "respawn: peer respawns at MAX_HP after RESPAWN_DELAY_TICKS" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Aim at the torso so hits do not receive the headshot bonus.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill, then kill peer 2.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    i = 0;
    while (i < 256) : (i += 1) {
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        if (rig.sim.health.hp[2] == 0) break;
    }
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[2]);
    const death_tick_2 = rig.sim.health.death_tick[2];

    // Stop firing so peer 2 stays at 0 HP without respawn yet.
    stub.fire_value = 0;

    // Tick until tick_index reaches death + delay (exclusive
    // loop — see comment below for the off-by-one rationale).
    while (rig.sim.tick_index < death_tick_2 + vitals.RESPAWN_DELAY_TICKS) {
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    }
    // `applyRespawns` runs at the TOP of `tickOnce`, while
    // `tick_index` increments at the BOTTOM. After the loop,
    // `tick_index == death + delay` but no `tickOnce` has yet
    // *observed* that value at its top. One more tick is
    // needed for the respawn check `tick >= death + delay` to
    // see a true predicate. CLAUDE rule 18: explicit
    // index/observation ordering.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u32, 0), rig.sim.health.death_tick[2]);
    try testing.expectEqual(@as(u32, 1), rig.sim.health.respawn_count[2]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.respawns_total);
    // Peer is back to active state with a fresh weapon.
    try testing.expectEqual(peers.PeerSlotState.active, pp.state[2]);
    try testing.expectEqual(@as(u32, 0), pp.weapons[2].shots_fired);
}

test "damage: corpse absorbs further shots without bumping damage_applied_total" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Aim at the torso so the kill takes exactly 15 body hits.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill + kill peer 2.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    i = 0;
    while (i < 256) : (i += 1) {
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        if (rig.sim.health.hp[2] == 0) break;
    }
    const dmg_at_death = rig.sim.health.damage_applied_total;
    try testing.expectEqual(@as(u64, 15), dmg_at_death);
    const death_tick_2 = rig.sim.health.death_tick[2];

    // Keep firing for a few more cooldown cycles, but stop
    // *before* the respawn delay elapses so peer 2 stays dead.
    i = 0;
    while (i < 60 and rig.sim.tick_index < death_tick_2 + vitals.RESPAWN_DELAY_TICKS - 1) : (i += 1) {
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    }

    // Peer 2 still dead. Damage counter is unchanged — corpse
    // doesn't accumulate. (Peer 1 still fired some shots; the
    // capsule list still includes peer 2; the resolver returned
    // a capsule hit; `applyDamage` saw hp == 0 and short-
    // circuited to `.already_dead` without bumping the counter.)
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[2]);
    try testing.expectEqual(dmg_at_death, rig.sim.health.damage_applied_total);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.deaths_total);
    try testing.expectEqual(@as(u64, 0), rig.sim.health.respawns_total);
}

test "damage: host fires at peer and applies damage via live-capsule path" {
    // The host runs through `weapons.update` with the live peer
    // capsules (not a rewound slot), so this exercises the
    // pre-rewind direct path. The host is at the origin facing
    // +X (TestRig.init's spawn); a peer placed at (5, 0, 1)
    // sits in its line of fire.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 3, math.Vec3.init(5, 0, 1), 0);
    // Host aims into peer 3's torso (the eye-level shot would be a
    // headshot one-tap; this test pins the single body hit).
    aimLookAt(&rig.sim.player, bodyCentreWorld(5, 0));

    // No player-history needed for the host's path — host doesn't
    // rewind. But peer 3 won't fire either, so we can wire the
    // stub with `fire_value = 0`.
    var stub: FireWithViewTickStub = .{
        .target_slot = 999, // no peer matches — always returns null
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Host fires. cmd.fire = 1 on the local command.
    var cmd = input_state.zero_command;
    cmd.fire = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Host's first tick fires (cooldown was 0). Peer 3 takes one
    // hit; `damage_applied_total == 1`; `hp[3] == MAX_HP -
    // DAMAGE_PER_HIT`.
    try testing.expectEqual(@as(u32, 1), rig.sim.weapon.shots_fired);
    try testing.expectEqual(@as(u16, vitals.MAX_HP - vitals.DAMAGE_PER_HIT), rig.sim.health.hp[3]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.damage_applied_total);
    // Host's own HP untouched.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
}

test "damage: host fire passes through a dead peer's corpse (no connect, no damage)" {
    // Regression for "firing at a bot and it won't die." A peer
    // that has hit 0 HP stays `.active` during its respawn delay
    // but is culled from rendering (`gfx/peers.zig` skips
    // `health == 0`). Its hit volume must be culled from the host's
    // live-capsule set too — otherwise the invisible corpse absorbs
    // every shot as an `already_dead` no-op (and still fires a
    // spark / hitsound), so a live bot behind it can never be hit.
    // This mirrors the live-capsule damage test above, but with the
    // target pre-killed: the same shot must now NOT connect.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 3, math.Vec3.init(5, 0, 1), 0);
    aimLookAt(&rig.sim.player, bodyCentreWorld(5, 0));

    // Pre-kill peer 3: active slot, zero HP with a stamped
    // death_tick (the respawn-delay corpse state — `applyRespawns`
    // asserts a 0-HP slot carries a non-zero death_tick). `1` is
    // far short of `death_tick + BOT_RESPAWN_DELAY_TICKS`, so the
    // corpse does not respawn during this tick. The hit-test must
    // treat it as absent.
    rig.sim.health.hp[3] = 0;
    rig.sim.health.death_tick[3] = 1;

    var stub: FireWithViewTickStub = .{
        .target_slot = 999, // no peer matches — always returns null
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    var cmd = input_state.zero_command;
    cmd.fire = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // The host fired, but the shot found no live capsule — it sailed
    // past the corpse into the world. No connect, no damage, no
    // change to the corpse's HP.
    try testing.expectEqual(@as(u32, 1), rig.sim.weapon.shots_fired);
    try testing.expectEqual(@as(u64, 0), rig.sim.host_capsule_hits_landed);
    try testing.expectEqual(@as(u64, 0), rig.sim.health.damage_applied_total);
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[3]);
}

test "kill confirm: only the host's killing shot raises it" {
    // The first hit leaves the peer alive and must sound like a hit; the
    // next round of the burst kills and must sound like a kill. Reading
    // the health before the damage lands would shift both by one shot.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 3, math.Vec3.init(5, 0, 1), 0);
    aimLookAt(&rig.sim.player, bodyCentreWorld(5, 0));
    rig.sim.health.hp[3] = vitals.DAMAGE_PER_HIT + 1;
    var stub: FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    var cmd = input_state.zero_command;
    cmd.fire = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
    try testing.expect(!rig.sim.host_last_hit_killed);
    for (0..weapons.BURST_ROUND_INTERVAL_TICKS) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
    try testing.expectEqual(@as(u32, 2), rig.sim.host_capsule_hits_landed);
    try testing.expect(rig.sim.host_last_hit_killed);

    const expected = [_]u8{ weapons.SOUND_ID_FIRE, weapons.SOUND_ID_HIT_BODY, weapons.SOUND_ID_FIRE, weapons.SOUND_ID_KILL };
    for (expected) |sound_id| {
        const event = audio_event_ring.tryConsume(rig.sim.audio_events) orelse return error.MissingSound;
        try testing.expectEqual(sound_id, event.sound_id);
    }
}

test "hit spark: host body hit pushes one spark into the ring + snapshot" {
    // End-to-end FX feedback path: the local player's connecting
    // `.capsule` shot must push exactly one hit spark, and the
    // snapshot writer must surface it for the FX pass. Mirrors the
    // host-fires-at-peer damage test; the spark is the visual
    // complement of the damage application.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 3, math.Vec3.init(5, 0, 1), 0);
    aimLookAt(&rig.sim.player, bodyCentreWorld(5, 0));

    var stub: FireWithViewTickStub = .{
        .target_slot = 999,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Ring starts empty.
    try testing.expectEqual(@as(u32, 0), hit_spark.liveCount(rig.hit_spark_ring));

    var cmd = input_state.zero_command;
    cmd.fire = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Exactly one spark for the one connecting shot, and the
    // published snapshot carries it for the FX pass.
    try testing.expectEqual(@as(u32, 1), hit_spark.liveCount(rig.hit_spark_ring));
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.hit_spark_count);
    // Body hit → body-tinted spark (not the headshot colour).
    try testing.expectEqual(
        weapons.HIT_SPARK_BODY_COLOR_RGBA,
        view.latest.hit_sparks[0].color,
    );
    // The spark sits roughly at the struck peer (within a couple
    // metres of its centre — the exact point is the capsule-surface
    // contact plus the small normal bias).
    try testing.expect(@abs(view.latest.hit_sparks[0].position.x() - 5.0) < 2.0);
}

test "hit spark: a headshot pushes a head-tinted spark" {
    // The eye-level shot lands in the head band → one-tap kill, and
    // the spark must carry the headshot colour so the player gets
    // "that headshot connected" confirmation.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 3, math.Vec3.init(5, 0, 1), 0);
    // Aim at the peer's head centre (eye-level one-tap). Mirrors
    // `bodyCentreWorld`'s convention — capsule centre at
    // PLAYER_HEIGHT/2 — with the head offset instead of the body's.
    const head_z = pawn.PLAYER_HEIGHT * 0.5 + pawn.HEAD_CENTER_Z_OFFSET_M;
    aimLookAt(&rig.sim.player, math.Vec3.init(5, 0, head_z));

    var stub: FireWithViewTickStub = .{
        .target_slot = 999,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    var cmd = input_state.zero_command;
    cmd.fire = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    try testing.expectEqual(@as(u32, 1), hit_spark.liveCount(rig.hit_spark_ring));
    const view = snapshot.renderClaim(rig.snapshots);
    try testing.expectEqual(@as(u32, 1), view.latest.hit_spark_count);
    try testing.expectEqual(
        weapons.HIT_SPARK_HEAD_COLOR_RGBA,
        view.latest.hit_sparks[0].color,
    );
}

test "damage: peer fires at host → host HP decreases" {
    // Mirror of the host-fires-at-peer test. Peer 1 sits at
    // (-5, 0, 1) facing +X; the host (TestRig) is at the origin
    // — right in peer 1's line of fire. View_tick points at a
    // valid in-window history slot.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-5, 0, 1), 0);
    // Aim into the host's torso for a single body hit (a level
    // shot would clip the head band and one-tap).
    aimLookAt(&pp.players[1], bodyCentreWorld(0, 0));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill history with 4 no-fire ticks.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Peer fires; view_tick = 3 (in-window) targets the host's
    // recorded pose at tick 3.
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    try testing.expectEqual(@as(u32, 1), pp.weapons[1].shots_fired);
    // Host HP drops by exactly DAMAGE_PER_HIT.
    try testing.expectEqual(@as(u16, vitals.MAX_HP - vitals.DAMAGE_PER_HIT), rig.sim.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(@as(u64, 1), rig.sim.health.damage_applied_total);
    // Lag-comp counter on the player_history bumped too.
    try testing.expect(h.capsule_hits_total >= 1);
}

test "snapshot: PlayerSnapshot.health reflects the live HP table" {
    // Wire-format contract pin: the published snapshot's
    // `health` field must match `sim.health.hp[slot]` for every
    // active slot on the same tick. Pre-8.7.10 these were
    // hardcoded to 100; verify they now reflect the table.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    // Body shot — aim at the torso so the HP drops by one
    // `DAMAGE_PER_HIT`, not a one-tap headshot.
    aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill + fire one shot at peer 2.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.fire_value = 0;
    // Tick once more so the snapshot reflects the post-damage HP.
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    const view = snapshot.renderClaim(rig.snapshots);
    // Find peer 2's slot in the player_ids[] array.
    var peer2_snap_idx: ?u32 = null;
    var idx: u32 = 0;
    while (idx < view.latest.player_count) : (idx += 1) {
        if (view.latest.player_ids[idx] == 2) {
            peer2_snap_idx = idx;
            break;
        }
    }
    try testing.expect(peer2_snap_idx != null);
    // Snapshot HP must match the live table.
    try testing.expectEqual(
        rig.sim.health.hp[2],
        view.latest.players[peer2_snap_idx.?].health,
    );
    try testing.expectEqual(
        @as(u16, vitals.MAX_HP - vitals.DAMAGE_PER_HIT),
        view.latest.players[peer2_snap_idx.?].health,
    );
    // Host slot 0 also reads from the table (still at MAX_HP).
    try testing.expectEqual(vitals.MAX_HP, view.latest.players[0].health);
}

test "sniper: a peer kills with one headshot or two body shots" {
    // The weapon arrives only as a byte in the peer's input, as it does on a
    // server. A level shot between standing players hits the head.
    for ([_]bool{ true, false }) |at_head| {
        var rig = try TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
        peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
        if (!at_head) aimLookAt(&pp.players[1], bodyCentreWorld(10, 5));
        const h = try allocPlayerHistory(testing.allocator);
        defer testing.allocator.destroy(h);
        simAttachPlayerHistory(&rig.sim, h);

        var stub: FireWithViewTickStub = .{ .target_slot = 1, .view_tick = 0, .fire_value = 0, .calls_total = 0, .weapon = .sniper };
        simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);
        for (0..4) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        stub.view_tick = 3;
        stub.fire_value = 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        try testing.expectEqual(1, pp.weapons[1].shots_fired);
        try testing.expectEqual(@as(u16, if (at_head) 0 else 35), rig.sim.health.hp[2]);
        if (at_head) continue;
        while (pp.weapons[1].shots_fired < 2) {
            stub.view_tick = h.latest_tick - 1;
            tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        }
        try testing.expectEqual(0, rig.sim.health.hp[2]);
    }
}

test "hunt: the host hits a boar along its whole length, whichever way it faces, and nothing beside it" {
    // Eight metres ahead, broadside or end on. Both sides of each end count:
    // a volume that did not turn with the boar would pass half of these.
    const Region = @TypeOf(@as(SimState, undefined).host_last_hit_region);
    const right = std.math.pi / 2.0;
    const Case = struct { yaw: f32, aside: f32, height: f32, wanted: ?Region };
    for ([_]Case{
        .{ .yaw = right, .aside = 0.80, .height = 0.60, .wanted = .head },
        .{ .yaw = right, .aside = -0.80, .height = 0.60, .wanted = .body },
        .{ .yaw = -right, .aside = -0.80, .height = 0.60, .wanted = .head },
        .{ .yaw = -right, .aside = 0.80, .height = 0.60, .wanted = .body },
        .{ .yaw = right, .aside = 1.15, .height = 0.60, .wanted = null },
        .{ .yaw = right, .aside = -1.15, .height = 0.60, .wanted = null },
        .{ .yaw = right, .aside = 0, .height = 1.30, .wanted = null },
        .{ .yaw = std.math.pi, .aside = 0, .height = 0.60, .wanted = .head },
        .{ .yaw = std.math.pi, .aside = 0.5, .height = 0.60, .wanted = null },
        .{ .yaw = 0, .aside = 0, .height = 0.60, .wanted = .body },
    }) |case| {
        var rig = try TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        var stub: FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);
        rig.sim.hunt = true;
        peers.peerActivate(pp, 0, math.Vec3.init(8, 0, 1), case.yaw);
        var cmd = input_state.zero_command;
        cmd.weapon = .sniper;
        for (0..32) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

        aimLookAt(&rig.sim.player, math.Vec3.init(8, case.aside, case.height));
        cmd.fire = 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
        try testing.expectEqual(1, rig.sim.weapon.shots_fired);
        try testing.expectEqual(@intFromBool(case.wanted != null), rig.sim.host_capsule_hits_landed);
        if (case.wanted) |region| try testing.expectEqual(region, rig.sim.host_last_hit_region);
        const left: u16 = if (case.wanted) |region| (if (region == .head) 0 else 35) else vitals.MAX_HP;
        try testing.expectEqual(left, rig.sim.health.hp[0]);
        if (left != 35) continue;
        // Its wound stays, long after a player's would have healed.
        cmd.fire = 0;
        for (0..2 * vitals.REGEN_DELAY_TICKS) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
        try testing.expectEqual(35, rig.sim.health.hp[0]);
    }
}

test "hunt: a rifle kills a boar with one round to the head or five to the body" {
    // Broadside, eight metres ahead, so the head is on one side of the middle
    // and the rump on the other. Against a player the head shot would not kill
    // and the body would take fifteen.
    const Case = struct { aside: f32, rounds: u32 };
    for ([_]Case{ .{ .aside = 0.80, .rounds = 1 }, .{ .aside = -0.80, .rounds = 5 } }) |case| {
        var rig = try TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        var stub: FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);
        rig.sim.hunt = true;
        peers.peerActivate(pp, 0, math.Vec3.init(8, 0, 1), std.math.pi / 2.0);
        var cmd = input_state.zero_command;
        for (0..32) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

        cmd.fire = 1;
        for (0..2 * limits.SIM_HZ) |_| {
            if (rig.sim.health.hp[0] == 0) break;
            aimLookAt(&rig.sim.player, math.Vec3.init(8, case.aside, 0.60));
            tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
        }
        try testing.expectEqual(0, rig.sim.health.hp[0]);
        try testing.expectEqual(case.rounds, rig.sim.host_capsule_hits_landed);
    }
}

test "determinism: offline sim keeps every slot at MAX_HP for the run" {
    // The Phase 4 Pass 3 determinism replay gate: no peer
    // attached, no peer fires, no `.capsule` hits ever — the
    // health table must stay at the init value for every tick.
    // This is the load-bearing invariant that keeps the
    // determinism snapshot bytes unchanged across 8.7.10.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    var cmd = input_state.zero_command;
    cmd.fire = 1; // hold fire — should still never damage anyone
    var i: u32 = 0;
    while (i < 200) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);

    // Local player fired some shots, but with no peers attached
    // there's no capsule list — every shot resolves to `.miss`
    // or `.world`. No damage ever applied.
    try testing.expect(rig.sim.weapon.shots_fired >= 1);
    try testing.expectEqual(@as(u64, 0), rig.sim.health.damage_applied_total);
    try testing.expectEqual(@as(u64, 0), rig.sim.health.deaths_total);
    try testing.expectEqual(@as(u64, 0), rig.sim.health.respawns_total);
    // Every slot still at MAX_HP.
    var slot: u32 = 0;
    while (slot < vitals.HEALTH_TABLE_SIZE) : (slot += 1) {
        try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[slot]);
    }
}

test "respawn: host respawns after being killed by a peer" {
    // Symmetric to the peer-respawn test. Peer 1 kills the host;
    // after RESPAWN_DELAY_TICKS the
    // host’s pose is reset and HP is back at MAX_HP.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-5, 0, 1), 0);
    // Aim at the host's torso so hits do not receive the headshot bonus.
    aimLookAt(&pp.players[1], bodyCentreWorld(0, 0));

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Pre-fill + kill host.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    i = 0;
    while (i < 256) : (i += 1) {
        if (h.latest_tick >= 2) stub.view_tick = h.latest_tick - 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        if (rig.sim.health.hp[vitals.HOST_INDEX] == 0) break;
    }
    try testing.expectEqual(@as(u16, 0), rig.sim.health.hp[vitals.HOST_INDEX]);
    const host_death_tick = rig.sim.health.death_tick[vitals.HOST_INDEX];

    // Stop the peer from firing, then tick until the respawn
    // delay elapses. Same off-by-one as the peer-respawn test:
    // need one more tick after the loop for `applyRespawns`
    // to observe `tick_index >= death + delay` at the top of
    // its run.
    stub.fire_value = 0;
    while (rig.sim.tick_index < host_death_tick + vitals.RESPAWN_DELAY_TICKS) {
        tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    }
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);

    // Host is alive again with full HP and a fresh weapon.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(@as(u32, 0), rig.sim.health.death_tick[vitals.HOST_INDEX]);
    try testing.expectEqual(@as(u32, 1), rig.sim.health.respawn_count[vitals.HOST_INDEX]);
    try testing.expectEqual(@as(u32, 0), rig.sim.weapon.shots_fired);
    try testing.expect(rig.sim.player.on_ground);
}

test "healthResetSlot via re-activate: peer's HP resets even mid-damage" {
    // Simulates the engine's `reconcilePeerPlayers` flow: a peer
    // disconnects mid-damage (HP < MAX_HP), then a fresh
    // connection re-uses the same slot. The engine calls
    // `healthResetSlot` next to `peerActivate`. After the
    // reset, the slot reads at MAX_HP regardless of what it
    // held before. Tests here invoke `healthResetSlot`
    // directly because the test rig bypasses the engine.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);

    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);

    peers.peerActivate(pp, 1, math.Vec3.init(-10, 5, 1), 0);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);

    const h = try allocPlayerHistory(testing.allocator);
    defer testing.allocator.destroy(h);
    simAttachPlayerHistory(&rig.sim, h);

    var stub: FireWithViewTickStub = .{
        .target_slot = 1,
        .view_tick = 0,
        .fire_value = 0,
        .calls_total = 0,
    };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);

    // Apply one hit's worth of damage to peer 2.
    var i: u32 = 0;
    while (i < 4) : (i += 1) tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    stub.view_tick = 3;
    stub.fire_value = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expect(rig.sim.health.hp[2] < vitals.MAX_HP);

    // Simulate disconnect + fresh connect: engine would call
    // `peerActivate` followed by `healthResetSlot`.
    peers.peerDeactivate(pp, 2);
    peers.peerActivate(pp, 2, math.Vec3.init(10, 5, 1), 0);
    vitals.healthResetSlot(&rig.sim.health, 2);

    // Slot 2 is back at MAX_HP.
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[2]);
    try testing.expectEqual(@as(u32, 0), rig.sim.health.death_tick[2]);
    // respawn_count is preserved (still 0 here because no death
    // happened, but the contract is "reset preserves").
    try testing.expectEqual(@as(u32, 0), rig.sim.health.respawn_count[2]);
}

test "teams: shots pass through a teammate into the enemy behind, and a kill sends each home" {
    // The host looks along +X at a teammate with an enemy right behind,
    // then the teammate shoots from behind the host. Both must hurt only
    // the enemy. Then all three die and come back.
    const teams = @import("teams.zig");
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    const enemy: u32 = 0;
    const friend: u32 = 1;
    peers.peerActivate(pp, enemy, math.Vec3.init(6, 0, 1), std.math.pi);
    peers.peerActivate(pp, friend, math.Vec3.init(3, 0, 1), 0);
    simAttachPeerPlayers(&rig.sim, pp, null, null);

    var table: teams.Teams = undefined;
    table.initInPlace(.{ .first_slot = 0, .enemies = 1, .teammates = 1 });
    table.addSpot(.west, .{ .position = math.Vec3.init(-9, 0, 1), .yaw = 0 });
    table.addSpot(.east, .{ .position = math.Vec3.init(9, 0, 1), .yaw = 0 });
    rig.sim.teams = &table;

    var fire = input_state.zero_command;
    fire.fire = 1;
    for (0..4) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &fire);
    try testing.expect(rig.sim.health.hp[enemy] < vitals.MAX_HP);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[friend]);

    // The teammate shoots along +X as well, from behind the host.
    pp.players[friend].position = math.Vec3.init(-3, 0, pp.players[friend].position.z());
    pp.last_input_cmd[friend] = fire;
    const before = rig.sim.health.hp[enemy];
    for (0..4) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expect(rig.sim.health.hp[enemy] < before);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);

    pp.last_input_cmd[friend] = input_state.zero_command;
    const now: u32 = @intCast(rig.sim.tick_index);
    for ([_]u8{ enemy, friend, snapshot.PLAYER_ID_HOST }) |id| _ = vitals.applyDamage(&rig.sim.health, id, vitals.MAX_HP, now);
    for (0..vitals.RESPAWN_DELAY_TICKS + 2) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectApproxEqAbs(9, pp.players[enemy].position.x(), 0.1);
    try testing.expectApproxEqAbs(-9, pp.players[friend].position.x(), 0.1);
    try testing.expectApproxEqAbs(-9, rig.sim.player.position.x(), 0.1);
}

test "fall: it kills once, and counts for whoever hurt the victim just before" {
    // Three people hang in the air below the height of death, one at a time:
    // nobody hurt the first, the host hurt the second a moment ago, and the
    // third long ago.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const sim = &rig.sim;
    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    for (0..3) |slot| peers.peerActivate(pp, @intCast(slot), math.Vec3.init(6, @floatFromInt(3 * slot), 1), 0);
    simAttachPeerPlayers(sim, pp, null, null);
    rig.bvh.death_below = -10;
    for (0..3) |slot| sim.match.recordFrag(@intCast(slot), vitals.HOST_INDEX);

    const step = struct {
        fn run(state: *SimState, ticks: u32) void {
            for (0..ticks) |_| tickOnce(state, TICK_PERIOD_S, &input_state.zero_command);
        }
    }.run;
    step(sim, 2);
    try testing.expect(vitals.isAlive(&sim.health, 0));
    pp.players[0].position = math.Vec3.init(60, 0, -9.9);
    step(sim, 20);
    try testing.expect(!vitals.isAlive(&sim.health, 0));
    try testing.expectEqual(0, sim.match.frags[0]);
    try testing.expectEqual(1, sim.match.deaths[0]);

    for ([_]struct { slot: u8, wait: u32, kills: u16, own: u16 }{
        .{ .slot = 1, .wait = limits.SIM_HZ, .kills = 1, .own = 1 },
        .{ .slot = 2, .wait = 4 * limits.SIM_HZ, .kills = 1, .own = 0 },
    }) |case| {
        _ = damage.strike(sim, .{ .attacker = snapshot.PLAYER_ID_HOST, .target = case.slot, .damage = 5, .kind = .grenade, .from = math.Vec3.zero });
        step(sim, case.wait);
        pp.players[case.slot].position = math.Vec3.init(60, 0, -11);
        step(sim, 2);
        try testing.expect(!vitals.isAlive(&sim.health, case.slot));
        try testing.expectEqual(case.kills, sim.match.frags[vitals.HOST_INDEX]);
        try testing.expectEqual(case.own, sim.match.frags[case.slot]);
    }
    // The first one came back at a spawn meanwhile, and fell no further.
    try testing.expect(vitals.isAlive(&sim.health, 0));
    try testing.expectEqual(1, sim.match.deaths[0]);
}

test "teams: a slot changes hands without its score, and the side keeps the kills" {
    // One enemy bot in slot 5. People join, score, leave and are replaced,
    // on a server whose own player sits out.
    const teams = @import("teams.zig");
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const sim = &rig.sim;
    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    peers.peerActivate(pp, 5, math.Vec3.init(6, 0, 1), std.math.pi);
    simAttachPeerPlayers(sim, pp, null, null);
    var table: teams.Teams = undefined;
    table.initInPlace(.{ .first_slot = 5, .enemies = 1, .teammates = 0 });
    table.addSpot(.west, .{ .position = math.Vec3.init(-9, 0, 1), .yaw = 0 });
    table.addSpot(.east, .{ .position = math.Vec3.init(9, 0, 1), .yaw = 0 });
    sim.teams = &table;
    respawn.benchHost(sim);

    // The benched host does not count, so the west is one short.
    respawn.admitPeer(sim, 0);
    try testing.expectEqual(.west, table.sides[0]);
    try testing.expectApproxEqAbs(-9, pp.players[0].position.x(), 0.1);
    for (0..3) |_| sim.match.recordFrag(0, 5);
    respawn.retirePeer(sim, 0);
    try testing.expectEqual(0, sim.match.frags[0]);
    try testing.expectEqual(3, table.score(&sim.match, .west));
    respawn.admitPeer(sim, 0);
    respawn.admitPeer(sim, 1);
    respawn.retirePeer(sim, 0);
    respawn.admitPeer(sim, 0);
    try testing.expectEqual(3, table.score(&sim.match, .west));
    try testing.expectEqual(0, table.score(&sim.match, .east));

    // The round ends. Shooting is over, and whoever leaves stays on the
    // board, until someone else needs the slot.
    sim.match.frag_limit = 4;
    sim.match.recordFrag(0, 5);
    tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(.over, sim.match.phase);
    pp.last_input_cmd[5].fire = 1;
    for (0..20) |_| tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(0, pp.weapons[5].shots_fired);
    respawn.retirePeer(sim, 0);
    try testing.expectEqual(1, sim.match.frags[0]);
    respawn.admitPeer(sim, 0);
    try testing.expectEqual(0, sim.match.frags[0]);
    try testing.expectEqual(4, table.score(&sim.match, .west));

    // The next round starts from nothing, still without the host.
    for (0..limits.MATCH_OVER_TICKS) |_| tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(.live, sim.match.phase);
    try testing.expectEqual(0, table.score(&sim.match, .west));
    try testing.expect(!vitals.isAlive(&sim.health, vitals.HOST_INDEX));
    const latest = snapshot.renderClaim(rig.snapshots).latest;
    try testing.expectEqual(snapshot.PLAYER_ID_NONE, latest.player_ids[0]);
    try testing.expectEqual(4, latest.player_count);

    // Someone hurts the bot and leaves. When it falls, whoever has the slot
    // by then is not to blame: they may even be on the bot's side.
    _ = damage.strike(sim, .{ .attacker = 0, .target = 5, .damage = 5, .kind = .body, .from = math.Vec3.zero });
    respawn.retirePeer(sim, 0);
    respawn.admitPeer(sim, 0);
    rig.bvh.death_below = -10;
    pp.players[5].position = math.Vec3.init(60, 0, -11);
    tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(1, sim.match.deaths[5]);
    try testing.expectEqual(0, sim.match.frags[0]);
}

test "teams: a player changes sides on coming back to life, not in mid-life" {
    // People in slots 0 to 2 on a server whose own player sits out.
    const teams = @import("teams.zig");
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const sim = &rig.sim;
    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    simAttachPeerPlayers(sim, pp, null, null);
    var table: teams.Teams = undefined;
    table.initInPlace(.{ .first_slot = 31, .enemies = 0, .teammates = 0 });
    table.addSpot(.west, .{ .position = math.Vec3.init(-9, 0, 1), .yaw = 0 });
    table.addSpot(.east, .{ .position = math.Vec3.init(9, 0, 1), .yaw = 0 });
    sim.teams = &table;
    respawn.benchHost(sim);

    // With nobody to fight, the move is immediate.
    respawn.admitPeer(sim, 0);
    try testing.expectEqual(.west, table.sides[0]);
    table.wishes[0] = .east;
    tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(.east, table.sides[0]);
    try testing.expectApproxEqAbs(9, pp.players[0].position.x(), 0.1);

    // Slot 1 joins the west and slot 2 the side of its choice. Then slot 1
    // wants to follow, which would leave nobody to fight.
    respawn.admitPeer(sim, 1);
    table.wishes[2] = .west;
    respawn.admitPeer(sim, 2);
    try testing.expectEqual(.west, table.sides[1]);
    try testing.expectEqual(.west, table.sides[2]);
    sim.match.recordFrag(1, 0);
    sim.match.recordFrag(1, 0);
    table.wishes[1] = .east;
    for (0..64) |_| tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(.west, table.sides[1]);

    // Dying is not enough: they move when they return, with a clean row, and
    // the west keeps the kills.
    const now: u32 = @intCast(sim.tick_index);
    _ = vitals.applyDamage(&sim.health, 1, vitals.MAX_HP, now);
    for (0..64) |_| tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(.west, table.sides[1]);
    for (0..vitals.RESPAWN_DELAY_TICKS) |_| tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expect(vitals.isAlive(&sim.health, 1));
    try testing.expectEqual(.east, table.sides[1]);
    try testing.expectApproxEqAbs(9, pp.players[1].position.x(), 0.1);
    try testing.expectEqual(0, sim.match.frags[1]);
    try testing.expectEqual(2, table.score(&sim.match, .west));

    // On the result screen nobody moves, whoever comes back to life. The
    // new round grants the wish.
    table.wishes[0] = .west;
    sim.match.frag_limit = 2;
    const later: u32 = @intCast(sim.tick_index);
    _ = vitals.applyDamage(&sim.health, 0, vitals.MAX_HP, later);
    for (0..limits.MATCH_OVER_TICKS - 8) |_| tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(.over, sim.match.phase);
    try testing.expect(vitals.isAlive(&sim.health, 0));
    try testing.expectEqual(.east, table.sides[0]);
    for (0..16) |_| tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(.live, sim.match.phase);
    try testing.expectEqual(.west, table.sides[0]);
    try testing.expectApproxEqAbs(-9, pp.players[0].position.x(), 0.1);
    try testing.expectEqual(0, table.score(&sim.match, .west));
}

/// A wall with room to hide behind, seen from the origin.
const hideout = @import("../geom/comptime.zig").bake(.{
    .brushes = &.{
        @import("../geom/comptime.zig").box(math.Vec3.init(-30, -30, -0.5), math.Vec3.init(30, 30, 0)),
        @import("../geom/comptime.zig").box(math.Vec3.init(6, -4, 0), math.Vec3.init(6.5, 4, 3)),
    },
    .spawns = &.{ math.Vec3.init(-9, 0, 1), math.Vec3.init(9, 0, 1) },
    .sun_dir = math.Vec3.init(0.3, 0.4, -0.866),
});

test "respawn: out of sight first, then away from enemies, and never on top of somebody" {
    const teams = @import("teams.zig");
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const sim = &rig.sim;
    accel.buildFromMesh(rig.bvh, hideout.vertices, hideout.indices);
    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    simAttachPeerPlayers(sim, pp, null, null);
    var table: teams.Teams = undefined;
    table.initInPlace(.{ .first_slot = 31, .enemies = 0, .teammates = 0 });
    table.addSpot(.west, .{ .position = math.Vec3.init(-9, 0, 1), .yaw = 0 });
    // In the open and furthest from the host at the origin, then two behind
    // the wall.
    const open = math.Vec3.init(12, 14, 1);
    const near = math.Vec3.init(9, 0, 1);
    const far = math.Vec3.init(13, 0, 1);
    for ([_]math.Vec3{ open, near, far }) |position| table.addSpot(.east, .{ .position = position, .yaw = 0 });
    sim.teams = &table;
    pawn.initInPlace(&sim.player, math.Vec3.z_axis, 0);

    // Each one who joins takes the best spot that is left. The one after
    // them finds all three taken, and still comes back.
    for ([_]math.Vec3{ far, near, open }, 1..) |spot, slot| {
        table.wishes[slot] = .east;
        table.wishes[slot + 8] = .west;
        // The west keeps up, so that the east has room.
        respawn.admitPeer(sim, @intCast(slot + 8));
        pp.players[slot + 8].position = math.Vec3.init(0, 0, pawn.PLAYER_HEIGHT * 0.5);
        respawn.admitPeer(sim, @intCast(slot));
        try testing.expectEqual(.east, table.sides[slot]);
        try testing.expectApproxEqAbs(spot.x(), pp.players[slot].position.x(), 0.01);
        try testing.expectApproxEqAbs(spot.y(), pp.players[slot].position.y(), 0.01);
    }

    // With the west far away, both hidden spots are as good, and take turns.
    for ([_]u32{ 9, 10, 11 }) |slot| pp.players[slot].position = math.Vec3.init(-28, 0, pawn.PLAYER_HEIGHT * 0.5);
    sim.player.position = math.Vec3.init(-28, 0, pawn.PLAYER_HEIGHT * 0.5);
    respawn.retirePeer(sim, 2);
    respawn.retirePeer(sim, 3);
    var used: [2]bool = .{ false, false };
    for (0..6) |life| {
        respawn.retirePeer(sim, 1);
        sim.health.respawn_count[1] = @intCast(life);
        respawn.admitPeer(sim, 1);
        const x = pp.players[1].position.x();
        try testing.expect(@abs(pp.players[1].position.y()) < 0.01);
        used[@intFromBool(x > 11)] = true;
    }
    try testing.expect(used[0]);
    try testing.expect(used[1]);
}

test "respawn: a round starts with teammates on different spots, however often each has died" {
    const teams = @import("teams.zig");
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const sim = &rig.sim;
    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    simAttachPeerPlayers(sim, pp, null, null);
    var table: teams.Teams = undefined;
    table.initInPlace(.{ .first_slot = 0, .enemies = 4, .teammates = 3 });
    for (0..4) |index| {
        const y: f32 = @floatFromInt(2 * index);
        table.addSpot(.west, .{ .position = math.Vec3.init(-9, y, 1), .yaw = 0 });
        table.addSpot(.east, .{ .position = math.Vec3.init(9, y, 1), .yaw = 0 });
    }
    sim.teams = &table;
    for (0..7) |slot| {
        pp.state[slot] = .active;
        // Seat plus lives used to be the same for all of a side.
        sim.health.respawn_count[slot] = 7 - table.seats[slot];
    }
    respawn.respawnAllSlots(sim);
    for (0..7) |a| for (0..a) |b| {
        try testing.expect(pp.players[a].position.sub(pp.players[b].position).length() > 1);
    };
}

/// The host and a peer in slot 3 facing each other `gap_m` apart, both
/// holding the melee button. Nobody shoots.
fn swingAtEachOther(rig: *TestRig, pp: *peers.PeerPlayers, stub: *FireWithViewTickStub, gap_m: f32) void {
    peers.peerActivate(pp, 3, math.Vec3.init(gap_m, 0, 1), std.math.pi);
    stub.* = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
    simAttachPeerPlayers(&rig.sim, pp, @ptrCast(stub), fireWithViewTickLookupFn);
    var cmd = input_state.zero_command;
    cmd.melee = 1;
    pp.last_input_cmd[3] = cmd;
    for (0..60) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
}

test "melee: strips a shield, then kills, and both sides of a trade land" {
    // The first swings start together and must both strip exactly the
    // shield. Only the host then swings again, so the peer dies.
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const pp = try allocPeerPlayers(testing.allocator);
    defer testing.allocator.destroy(pp);
    var stub: FireWithViewTickStub = undefined;
    swingAtEachOther(&rig, pp, &stub, 2.4);
    try testing.expectEqual(vitals.BODY_HP, rig.sim.health.hp[3]);
    try testing.expectEqual(vitals.BODY_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(1, rig.sim.host_capsule_hits_landed);

    pp.last_input_cmd[3] = input_state.zero_command;
    // Put them back where the next dash starts from a known gap.
    pawn.initInPlace(&rig.sim.player, math.Vec3.z_axis, 0);
    pp.players[3].position = math.Vec3.init(1.2, 0, pawn.PLAYER_HEIGHT * 0.5);
    var cmd = input_state.zero_command;
    cmd.melee = 1;
    for (0..30) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
    try testing.expectEqual(0, rig.sim.health.hp[3]);
    try testing.expect(rig.sim.host_last_hit_killed);
    var seen: u64 = 0;
    var last: ?@import("combat_log.zig").Hit = null;
    while (rig.sim.combat.next(&seen)) |hit| last = hit;
    try testing.expectEqual(3, seen);
    try testing.expectEqual(vitals.HOST_INDEX, last.?.attacker);
    try testing.expectEqual(3, last.?.victim);
    try testing.expect(last.?.killed);
}

test "melee: misses out of reach, behind, a teammate, and from the dead" {
    const Case = struct { peer_x: f32, allies: bool, dead: bool };
    for ([_]Case{
        .{ .peer_x = 4.5, .allies = false, .dead = false },
        .{ .peer_x = -1.2, .allies = false, .dead = false },
        .{ .peer_x = 1.2, .allies = true, .dead = false },
        .{ .peer_x = 1.2, .allies = false, .dead = true },
    }) |case| {
        var rig = try TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        peers.peerActivate(pp, 3, math.Vec3.init(case.peer_x, 0, 1), 0);
        var stub: FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);
        var sides: @import("teams.zig").Teams = undefined;
        sides.initInPlace(.{ .first_slot = 0, .enemies = 0, .teammates = 4 });
        if (case.allies) rig.sim.teams = &sides;
        if (case.dead) {
            rig.sim.health.hp[vitals.HOST_INDEX] = 0;
            rig.sim.health.death_tick[vitals.HOST_INDEX] = 1;
        }
        var cmd = input_state.zero_command;
        cmd.melee = 1;
        for (0..60) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
        try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[3]);
    }
}

/// The host and a peer in slot 3 run at each other from `gap_m` apart, the
/// peer coming from `off_rad` beside the host's view.
fn runAtEachOther(rig: *TestRig, pp: *peers.PeerPlayers, gap_m: f32, off_rad: f32) void {
    pawn.initInPlace(&rig.sim.player, math.Vec3.z_axis, 0);
    peers.peerActivate(pp, 3, math.Vec3.init(gap_m * @cos(off_rad), gap_m * @sin(off_rad), 1), std.math.pi + off_rad);
    rig.sim.peer_players = pp;
    pp.last_input_cmd[3] = input_state.zero_command;
    pp.last_input_cmd[3].move_forward = 1;
}

test "bodies: enemies stop each other, teammates do not, and nobody is stuck" {
    for ([_]bool{ false, true }) |allies| {
        var rig = try TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        var sides: @import("teams.zig").Teams = undefined;
        sides.initInPlace(.{ .first_slot = 0, .enemies = 0, .teammates = 4 });
        if (allies) rig.sim.teams = &sides;
        runAtEachOther(&rig, pp, 3, 0);
        var cmd = input_state.zero_command;
        cmd.move_forward = 1;
        var nearest: f32 = 3;
        for (0..limits.SIM_HZ) |_| {
            tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
            nearest = @min(nearest, pp.players[3].position.sub(rig.sim.player.position).length());
        }
        if (allies) {
            try testing.expect(rig.sim.player.position.x() > pp.players[3].position.x() + 2);
            continue;
        }
        try testing.expectApproxEqAbs(2 * pawn.PLAYER_RADIUS, nearest, 0.01);
        try testing.expect(rig.sim.player.position.x() < pp.players[3].position.x());

        // Both in one place, as after a respawn: walking away works at once.
        pp.players[3].position = rig.sim.player.position.add(math.Vec3.init(0.2, 0, 0));
        pp.last_input_cmd[3] = input_state.zero_command;
        const start = rig.sim.player.position;
        cmd.move_forward = -1;
        for (0..limits.SIM_HZ / 2) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
        try testing.expect(start.x() - rig.sim.player.position.x() > 2);
    }
}

test "melee: a dash into an enemy who runs at you lands, also off centre" {
    // The dash used to end behind them, so the closer they were the more
    // often it missed. The gaps are those at the press.
    for ([_]f32{ 0.85, 1.2, 1.8, 2.6 }) |gap_m| for ([_]f32{ -0.4, 0, 0.4 }) |off_rad| {
        var rig = try TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        runAtEachOther(&rig, pp, gap_m, off_rad);
        var cmd = input_state.zero_command;
        cmd.move_forward = 1;
        cmd.melee = 1;
        for (0..40) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
        try testing.expectEqual(vitals.BODY_HP, rig.sim.health.hp[3]);
    };
}

/// Run until the host's grenade has gone off and its blast has cleared.
fn throwAndWait(rig: *TestRig) void {
    var cmd = input_state.zero_command;
    cmd.grenade = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
    for (0..5 * limits.SIM_HZ) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
}

test "grenade: hurts the enemy it lands by, not a teammate, and scores the kill for the thrower" {
    // Aimed level, it lands near a target about 10 m out. Regeneration is
    // slower than the check, because only the combat log is read.
    for ([_]bool{ false, true }) |allies| {
        var rig = try TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        const pp = try allocPeerPlayers(testing.allocator);
        defer testing.allocator.destroy(pp);
        peers.peerActivate(pp, 3, math.Vec3.init(12, 0, 1), std.math.pi);
        var stub: FireWithViewTickStub = .{ .target_slot = 999, .view_tick = 0, .fire_value = 0, .calls_total = 0 };
        simAttachPeerPlayers(&rig.sim, pp, @ptrCast(&stub), fireWithViewTickLookupFn);
        var sides: @import("teams.zig").Teams = undefined;
        sides.initInPlace(.{ .first_slot = 0, .enemies = 0, .teammates = 4 });
        if (allies) rig.sim.teams = &sides;
        rig.sim.health.hp[3] = 10;
        throwAndWait(&rig);
        try testing.expectEqual(0, rig.sim.grenades.count);
        try testing.expectEqual(1, rig.sim.weapon.grenades);
        var seen: u64 = 0;
        const hit = rig.sim.combat.next(&seen);
        if (allies) {
            try testing.expectEqual(null, hit);
            continue;
        }
        try testing.expectEqual(3, hit.?.victim);
        try testing.expectEqual(.grenade, hit.?.kind);
        try testing.expect(hit.?.killed);
        // The arc on the victim's screen points at the blast.
        try testing.expect(hit.?.from.x() > 7);
        try testing.expectEqual(1, rig.sim.match.frags[vitals.HOST_INDEX]);
    }
}

test "grenade: dropped at the thrower's own feet it kills them and costs a point" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    rig.sim.match.frags[vitals.HOST_INDEX] = 4;
    rig.sim.player.pitch = -pawn.MAX_PITCH_RAD;
    var cmd = input_state.zero_command;
    cmd.grenade = 1;
    var throws: u32 = 0;
    for (0..2 * limits.SIM_HZ) |_| {
        const before = rig.sim.weapon.grenades;
        tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
        throws += before - rig.sim.weapon.grenades;
        if (rig.sim.health.hp[vitals.HOST_INDEX] == 0) break;
    }
    try testing.expectEqual(0, rig.sim.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(3, rig.sim.match.frags[vitals.HOST_INDEX]);
    try testing.expectEqual(1, rig.sim.match.deaths[vitals.HOST_INDEX]);
    // Held down, the button throws again only after a pause.
    try testing.expectEqual(2, throws);
    for (0..vitals.RESPAWN_DELAY_TICKS + 2) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(weapons.GRENADES_CARRIED, rig.sim.weapon.grenades);
}

test "grenade: a press during a swing throws when the hand is free, but not after death" {
    for ([_]bool{ false, true }) |dies| {
        var rig = try TestRig.init(testing.allocator);
        defer rig.deinit(testing.allocator);
        var cmd = input_state.zero_command;
        cmd.melee = 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
        cmd.melee = 0;
        cmd.grenade = 1;
        tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
        try testing.expectEqual(weapons.GRENADES_CARRIED, rig.sim.weapon.grenades);
        if (dies) _ = vitals.applyDamage(&rig.sim.health, snapshot.PLAYER_ID_HOST, vitals.MAX_HP, @intCast(rig.sim.tick_index));
        for (0..limits.SIM_HZ) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
        const left: u8 = if (dies) weapons.GRENADES_CARRIED else weapons.GRENADES_CARRIED - 1;
        try testing.expectEqual(left, rig.sim.weapon.grenades);
    }
}

test "grenade: a client shows its own throw but decides nothing" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const history = try testing.allocator.create(input_log.InputHistory);
    defer testing.allocator.destroy(history);
    input_log.inputHistoryInitInPlace(history);
    rig.sim.input_history = history;
    rig.sim.player.pitch = -pawn.MAX_PITCH_RAD;
    var cmd = input_state.zero_command;
    cmd.grenade = 1;
    tickOnce(&rig.sim, TICK_PERIOD_S, &cmd);
    try testing.expectEqual(1, snapshot.renderClaim(rig.snapshots).latest.projectile_count);
    for (0..2 * limits.SIM_HZ) |_| tickOnce(&rig.sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(vitals.MAX_HP, rig.sim.health.hp[vitals.HOST_INDEX]);
}

test "grenade: a client shows another player's throw exactly as the server flies it" {
    // The server's player throws while running and turning. The client hears
    // of it nine ticks late, as after a lost packet.
    var server = try TestRig.init(testing.allocator);
    defer server.deinit(testing.allocator);
    var client = try TestRig.init(testing.allocator);
    defer client.deinit(testing.allocator);
    const history = try testing.allocator.create(input_log.InputHistory);
    defer testing.allocator.destroy(history);
    input_log.inputHistoryInitInPlace(history);
    driver.simAttachInputHistory(&client.sim, history);

    var cmd = input_state.zero_command;
    cmd.move_forward = 1;
    cmd.mouse_delta_x = 3.7;
    for (0..20) |_| tickOnce(&server.sim, TICK_PERIOD_S, &cmd);
    cmd.grenade = 1;
    tickOnce(&server.sim, TICK_PERIOD_S, &cmd);
    var seen: u64 = 0;
    var throw = server.sim.grenades.throws.next(&seen).?;
    try testing.expectEqual(null, server.sim.grenades.throws.next(&seen));
    try testing.expectEqual(vitals.HOST_INDEX, throw.owner);
    for (0..8) |_| tickOnce(&server.sim, TICK_PERIOD_S, &input_state.zero_command);

    throw.owner = 5;
    grenade.showThrow(&client.sim, &throw, 8);
    var blasts: u32 = 0;
    for (0..4 * limits.SIM_HZ) |index| {
        // The client makes up the tick that the server has already run.
        tickOnce(&client.sim, TICK_PERIOD_S, &input_state.zero_command);
        const real = &server.sim.grenades;
        const copy = &client.sim.grenades;
        try testing.expectEqual(real.count, copy.count);
        if (real.count == 1) {
            try testing.expectEqual(real.live[0].position, copy.live[0].position);
            try testing.expectEqual(real.live[0].left, copy.live[0].left);
            try testing.expectEqual(5, copy.live[0].owner);
            blasts += @intFromBool(real.live[0].burst and copy.live[0].burst);
        }
        // Long before the end, both blasts are over.
        if (index == 4 * limits.SIM_HZ - 1) try testing.expectEqual(0, real.count);
        tickOnce(&server.sim, TICK_PERIOD_S, &input_state.zero_command);
    }
    try testing.expectEqual(grenade.BURST_TICKS, blasts);
    try testing.expectEqual(vitals.MAX_HP, client.sim.health.hp[vitals.HOST_INDEX]);

    // News that comes after the blast shows nothing, however late.
    grenade.showThrow(&client.sim, &throw, 600);
    grenade.showThrow(&client.sim, &throw, std.math.maxInt(u32));
    try testing.expectEqual(0, client.sim.grenades.count);
}

test "grenade: a client follows the server's count, except during its own throw" {
    var server = try TestRig.init(testing.allocator);
    defer server.deinit(testing.allocator);
    server.sim.weapon.grenades = 1;
    tickOnce(&server.sim, TICK_PERIOD_S, &input_state.zero_command);
    var player = snapshot.renderClaim(server.snapshots).latest.players[0];

    var weapon: weapons.Weapon = undefined;
    weapons.initInPlace(&weapon);
    weapon.grenades = 0;
    weapon.throw_ticks = 1;
    grenade.adoptCount(&weapon, &player);
    try testing.expectEqual(0, weapon.grenades);
    weapon.throw_ticks = 0;
    grenade.adoptCount(&weapon, &player);
    try testing.expectEqual(1, weapon.grenades);
    player.health = 0;
    grenade.adoptCount(&weapon, &player);
    try testing.expectEqual(0, weapon.grenades);
}

test "respawn: a client dies and returns when the server says so, and not by itself" {
    var rig = try TestRig.init(testing.allocator);
    defer rig.deinit(testing.allocator);
    const history = try testing.allocator.create(input_log.InputHistory);
    defer testing.allocator.destroy(history);
    input_log.inputHistoryInitInPlace(history);
    driver.simAttachInputHistory(&rig.sim, history);
    const sim = &rig.sim;

    var cmd = input_state.zero_command;
    cmd.fire = 1;
    cmd.move_forward = 1;
    cmd.weapon = .sniper;
    tickOnce(sim, TICK_PERIOD_S, &cmd);
    try testing.expectEqual(1, sim.weapon.shots_fired);
    var player = snapshot.renderClaim(rig.snapshots).latest.players[0];

    // A wound stays as the server reports it, without healing here.
    player.health = 30;
    respawn.adoptOwnPlayer(sim, &player, 1);
    for (0..vitals.REGEN_DELAY_TICKS + 100) |_| tickOnce(sim, TICK_PERIOD_S, &input_state.zero_command);
    try testing.expectEqual(30, sim.health.hp[vitals.HOST_INDEX]);

    // Dead, and the news stops just before the return: no shot, no step,
    // no return, however long it takes.
    player.health = 0;
    const died_at: u32 = @intCast(sim.tick_index);
    const shots = sim.weapon.shots_fired;
    for (0..vitals.RESPAWN_DELAY_TICKS + 100) |age| {
        const news_age: u32 = @intCast(@min(age, vitals.RESPAWN_DELAY_TICKS - 1));
        respawn.adoptOwnPlayer(sim, &player, died_at + news_age);
        tickOnce(sim, TICK_PERIOD_S, &cmd);
        try testing.expectEqual(0, input_log.inputHistoryLookup(history, @intCast(sim.tick_index - 1)).?.cmd.move_forward);
    }
    try testing.expectEqual(0, sim.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(died_at, sim.health.death_tick[vitals.HOST_INDEX]);
    try testing.expectEqual(1, sim.health.deaths_total);
    try testing.expectEqual(shots, sim.weapon.shots_fired);

    // Still dead when the wait is over: killed again on the spot.
    const again_at = died_at + vitals.RESPAWN_DELAY_TICKS;
    for (0..3) |later| respawn.adoptOwnPlayer(sim, &player, again_at + @as(u32, @intCast(later)));
    try testing.expectEqual(again_at, sim.health.death_tick[vitals.HOST_INDEX]);
    try testing.expectEqual(2, sim.health.deaths_total);

    // Back with a loaded weapon of the same kind, which fires at once.
    player.health = vitals.MAX_HP;
    player.flags = snapshot.packRounds(4) | snapshot.packGrenades(2);
    respawn.adoptOwnPlayer(sim, &player, again_at + vitals.RESPAWN_DELAY_TICKS);
    try testing.expectEqual(vitals.MAX_HP, sim.health.hp[vitals.HOST_INDEX]);
    try testing.expectEqual(.sniper, sim.weapon.kind);
    try testing.expectEqual(4, sim.weapon.rounds);
    try testing.expectEqual(2, sim.weapon.grenades);
    tickOnce(sim, TICK_PERIOD_S, &cmd);
    try testing.expectEqual(1, sim.weapon.shots_fired);
}
