//! Replay determinism harness — Phase 4 Pass 3 gate (PLAN.md §7).
//!
//! What this proves
//! ----------------
//! Two runs of the sim, starting from the same seed and stepping
//! the same number of ticks, must produce byte-identical world
//! state and byte-identical published snapshots — every tick,
//! every byte, no exceptions. PLAN decision 11 (determinism) is
//! the contract; this module is its witness.
//!
//! Why determinism is non-negotiable
//! ---------------------------------
//! Phase 8's authoritative server runs the same sim code as the
//! client and reconciles by `memcmp` on the snapshot blob. If a
//! single bit drifts — say from a libm `sin`/`sqrt` flip across
//! macOS revisions, or a hash-iteration ordering change in a
//! query — the server would mark every client out of sync. This
//! harness catches those drifts at `zig build test`, not in the
//! field.
//!
//! Scope (Pass 3 v1)
//! -----------------
//! `runReplay` builds 4096 entities into the moving-collidable
//! archetype with seed-derived initial state, drives `tickOnce`
//! through 7680 ticks (1 minute of sim time at 128 Hz), and
//! captures one 64-bit hash per tick covering both the published
//! snapshot AND the world's component data. Two replays with the
//! same seed must produce identical hash sequences AND a
//! byte-identical final-snapshot blob. Phase 7 will extend the
//! input model with player commands; v1 has no player yet, so the
//! "input" here is the seed alone.
//!
//! Why hashes and not full byte capture
//! ------------------------------------
//! `REPLAY_TICKS * @sizeOf(WorldSnapshot)` ≈ 580 MiB for one
//! captured run — far past testing.allocator's comfort zone and
//! pointlessly slow under all four optimisation modes. A 64-bit
//! XxHash3 per tick is 60 KiB for the whole minute and the
//! collision probability across 7680 samples is on the order of
//! 1e-15 (birthday bound). We belt-and-braces the result by
//! `memcmp`-ing the FINAL snapshot byte-for-byte too — if a
//! mismatch slips past the hash, the final-state compare catches
//! it.
//!
//! Why this is a unit test (not the bench)
//! ---------------------------------------
//! Determinism is a *correctness* property — must hold under every
//! optimisation mode. The 4096-entity perf gate is a *performance*
//! property — only meaningful under `ReleaseFast`. Splitting them
//! keeps each gate at its right friction: this file's test is
//! quick (~150 ms in `Debug`, ~20 ms in `ReleaseFast`), the bench
//! lives in `parallel_for_bench.zig` and prints a verdict.

const std = @import("std");
const assert = std.debug.assert;

const archetype = @import("../ecs/archetype.zig");
const audio_event_ring = @import("../audio/event_ring.zig");
const accel = @import("../core/bvh.zig");
const components = @import("components.zig");
const decal = @import("decal_ring.zig");
const limits = @import("../limits.zig");
const input_state = @import("../game/input_state.zig");
const math = @import("../core/math.zig");
const rng = @import("../core/rng.zig");
const snapshot = @import("../core/snapshot.zig");
const tick = @import("tick.zig");
const tracer = @import("tracer_ring.zig");

// =============================================================================
// Constants
// =============================================================================

/// Number of ticks in one replay run. 7680 = 60 s × 128 Hz — the
/// PLAN gate phrasing ("a recorded input stream replayed twice")
/// is silent on length, but a full minute is the canonical
/// sanity bar; anything shorter doesn't probe the interesting
/// drift patterns (low bits of FMLA accumulators on long sums).
pub const REPLAY_TICKS: u32 = 7680;

/// Number of entities in the replay world. Matches the Pass 3 perf
/// gate's entity count so the determinism test exercises the same
/// worst-case archetype layout (4 chunks of 1024 each, since
/// `ENTITIES_PER_CHUNK = 1024`).
pub const REPLAY_ENTITIES: u32 = limits.MAX_ENTITIES;

/// Seed for the per-entity randomisation. Any 64-bit value works;
/// pinned here so a future "harness gives different results across
/// runs" symptom narrows to the harness, not the seed selection.
pub const REPLAY_SEED: u64 = 0xDEADBEEF_C0FFEE42;

/// Half-extent of the spawn arena, in metres. 32 m matches the
/// box map's order of magnitude (PLAN §7 Phase 5 — 64×64×8 m
/// arena). Entities won't hit the bounds in 60 s at the speeds
/// below; that's intentional — we don't want bounds bouncing in
/// v1, just clean integration.
const ARENA_HALF_M: f32 = 32.0;

/// Per-entity AABB half-size, in metres. 0.5 m → 1 m cubes, the
/// rough scale of Phase 7's player capsule and projectile
/// hitboxes.
const ENTITY_HALF_M: f32 = 0.5;

/// Maximum per-axis speed, in m/s. 5 m/s × 60 s = 300 m, an order
/// of magnitude past `ARENA_HALF_M = 32`, so most entities will
/// drift past the arena in a single replay — the integration
/// arithmetic is what we're testing, not the bounds.
const MAX_SPEED_M_PER_S: f32 = 5.0;

// =============================================================================
// Output buffer
// =============================================================================

/// One run's captured fingerprint. `tick_hashes[i]` covers both
/// the published snapshot and the world's component arrays after
/// the `i`-th `tickOnce` call. `final_snapshot` holds the bytes
/// of the last published snapshot for the belt-and-braces final
/// `memcmp`.
///
/// Heap-allocated by the test (via `testing.allocator`) — sized
/// at ~152 KiB total, too big to keep on the test stack alongside
/// the World (~2.3 MiB) and the Snapshots ring (~225 KiB).
pub const ReplayCapture = struct {
    tick_hashes: [REPLAY_TICKS]u64,
    final_snapshot: snapshot.WorldSnapshot,
};

comptime {
    // Pinned: a future bump to `REPLAY_TICKS` should be a
    // code-review event because the storage budget grows linearly.
    assert(@sizeOf(ReplayCapture) ==
        @as(usize, REPLAY_TICKS) * 8 + @sizeOf(snapshot.WorldSnapshot));
}

// =============================================================================
// Driver
// =============================================================================

/// Run one replay. Out-pointer per CLAUDE rule 13.
///
/// `world`, `snapshots`, `bvh`, and `capture` must be
/// freshly-initialised (the caller heap-allocates each, calls the
/// relevant `*InPlace` helper, and hands them in here). On return
/// the world holds the final entity state and `capture` is fully
/// populated.
///
/// `bvh` is the static-level BVH for the player's capsule sweep.
/// Pass an empty (`tri_count == 0`) BVH if you want the
/// no-collision pass-through; the determinism test below uses an
/// empty BVH so the player just integrates gravity from the origin
/// without colliding with anything (matching Pass 7.1's replay
/// behaviour bit-for-bit).
///
/// `decal_ring` is the static-level decal accumulator (Pass 7.3).
/// `tracer_ring` is the static-level tracer accumulator (Pass 7.4).
/// `audio_events` is the SPSC ring drained by the audio thread
/// (Pass 7.5.1). The replay's `zero_command.fire == 0` means all
/// three rings stay empty for the full run — the harness still
/// passes real pointers so the function-signature shape matches
/// `engine.zig`'s call site, and the audio ring's stays-at-zero
/// state is itself part of the determinism contract (audio is
/// not in the determinism boundary, but the ring's pointers must
/// be non-null for `simInitInPlace`'s asserts).
///
/// The function performs no allocations after entry; it walks
/// pre-built buffers and the entity SoA arrays only.
pub fn runReplay(
    world: *archetype.World,
    snapshots: *snapshot.Snapshots,
    bvh: *const accel.Bvh,
    decal_ring: *decal.DecalRing,
    tracer_ring: *tracer.TracerRing,
    audio_events: *audio_event_ring.AudioEventRing,
    capture: *ReplayCapture,
) void {
    // Wire sim onto the freshly-initialised world+snapshots.
    const ids = components.register(world);
    const arch_idx = archetype.createArchetype(world, components.movingCollidableMask(ids));

    seedEntities(world, ids, arch_idx);

    var sim_state: tick.SimState = undefined;
    // Replay sim spawns the player at the origin facing +X. The
    // determinism harness drives `tickOnce` with `zero_command`
    // every tick — the player capsule integrates gravity to the
    // floor and stays put, contributing one fixed `players[0]`
    // payload to the snapshot per tick. Any future drift in the
    // player path gets caught by the per-tick fingerprint.
    tick.simInitInPlace(
        &sim_state,
        world,
        snapshots,
        ids,
        bvh,
        decal_ring,
        tracer_ring,
        audio_events,
        math.Vec3.z_axis,
        0,
    );

    // Run the fixed-tick loop. `tickOnce` integrates physics, then
    // claims/writes/publishes a snapshot. After publish, render
    // could read the latest pair — we instead hash both halves of
    // the system fingerprint (snapshot bytes + world component
    // data) so any drift in either path lights up.
    var t: u32 = 0;
    while (t < REPLAY_TICKS) : (t += 1) {
        tick.tickOnce(&sim_state, tick.TICK_PERIOD_S, &input_state.zero_command);
        capture.tick_hashes[t] = fingerprintTick(world, ids, snapshots);
        // Determinism tripwire (CLAUDE rule 11): `tickOnce` writes
        // `tick_index` (pre-increment) into the snapshot, so after the
        // t-th call the latest published snapshot carries tick == t. A
        // stuck or skipping tick index would silently desync the two
        // runs' fingerprints; assert the lockstep here where both
        // counters are live.
        assert(snapshot.renderClaim(snapshots).latest.tick == t);
    }

    // Final-snapshot bytes for the belt-and-braces compare. Copy
    // out of the ring before the next claim could rotate it (sim
    // doesn't run again here, so the latest is stable, but the
    // copy is cheap and removes one source of "who held what"
    // confusion when the test fails).
    const view = snapshot.renderClaim(snapshots);
    capture.final_snapshot = view.latest.*;
}

// =============================================================================
// Internal: entity seeding
// =============================================================================

/// Spawn `REPLAY_ENTITIES` entities with seed-derived initial
/// state. Determinism: every value comes from the seeded RNG in a
/// fixed call order, so two seedings produce identical entity
/// state down to the bit.
///
/// CLAUDE rule 5 (70-line limit): the inner loop is split across
/// `seedOneEntity` so we keep the parent function small and the
/// per-entity arithmetic in one place.
fn seedEntities(world: *archetype.World, ids: components.Ids, arch_idx: u8) void {
    assert(world.entity_live_count == 0);
    assert(arch_idx < world.archetype_count);

    var r: rng.Rng = undefined;
    rng.initInPlace(&r, REPLAY_SEED);

    var i: u32 = 0;
    while (i < REPLAY_ENTITIES) : (i += 1) {
        const e = archetype.createEntity(world, arch_idx);
        seedOneEntity(world, e, ids, &r);
    }

    // Strict equality: every entity we asked for landed in the
    // archetype. Off-by-one disasters lose half the test if we
    // missed this.
    assert(world.entity_live_count == REPLAY_ENTITIES);
}

fn seedOneEntity(world: *archetype.World, e: archetype.Entity, ids: components.Ids, r: *rng.Rng) void {
    const px = rng.next_range_f32(r, -ARENA_HALF_M, ARENA_HALF_M);
    const py = rng.next_range_f32(r, -ARENA_HALF_M, ARENA_HALF_M);
    const pz = rng.next_range_f32(r, -ARENA_HALF_M, ARENA_HALF_M);
    const vx = rng.next_range_f32(r, -MAX_SPEED_M_PER_S, MAX_SPEED_M_PER_S);
    const vy = rng.next_range_f32(r, -MAX_SPEED_M_PER_S, MAX_SPEED_M_PER_S);
    const vz = rng.next_range_f32(r, -MAX_SPEED_M_PER_S, MAX_SPEED_M_PER_S);

    archetype.componentPtr(world, e, components.Transform, ids.transform).* = .{
        .position = math.Vec3.init(px, py, pz),
        .rotation = math.Quat.identity,
    };
    archetype.componentPtr(world, e, components.Velocity, ids.velocity).* = .{
        .linear = math.Vec3.init(vx, vy, vz),
    };
    archetype.componentPtr(world, e, components.BoxBounds, ids.box_bounds).* = .{
        .min = math.Vec3.init(px - ENTITY_HALF_M, py - ENTITY_HALF_M, pz - ENTITY_HALF_M),
        .max = math.Vec3.init(px + ENTITY_HALF_M, py + ENTITY_HALF_M, pz + ENTITY_HALF_M),
    };
}

// =============================================================================
// Internal: per-tick fingerprint
// =============================================================================

/// Hash the published snapshot bytes AND every chunk's component
/// arrays into one 64-bit value. Both halves are required:
///
///   * snapshot bytes only — would miss world-state drift that
///     hasn't (yet) made it into the snapshot (Pass 2 only writes
///     counts to the snapshot; the entity arrays carry the real
///     state)
///   * world arrays only — would miss snapshot-publication drift
///     (e.g. a future bug that writes the wrong tick index)
///
/// Hash function: `std.hash.XxHash3`. Stable across Zig versions
/// per its docs; CLAUDE rule 12 ("zero deps … standard library
/// excepted").
fn fingerprintTick(world: *archetype.World, ids: components.Ids, snapshots: *snapshot.Snapshots) u64 {
    // A mis-seeded harness with zero entities would hash an empty
    // world; the two-runs-identical check would then pass trivially
    // without exercising anything. Assert the seeded population is
    // present and lives in a real archetype (CLAUDE rule 11: positive
    // form). `REPLAY_ENTITIES` is the exact count `seedEntities`
    // installed and never changes mid-run.
    assert(world.entity_live_count == REPLAY_ENTITIES);
    assert(world.archetype_count > 0);

    var h: std.hash.XxHash3 = .init(0);

    // Snapshot bytes. We claim through render's API so the read
    // is the same one a real consumer would see — synchronises
    // with sim's release publish.
    const view = snapshot.renderClaim(snapshots);
    h.update(std.mem.asBytes(view.latest));

    // World state. Walk every archetype/chunk in the same
    // deterministic order the sim itself does (chunk index
    // ascending — see `forEachChunk`). We mix in the entity
    // back-pointers AND every component's SoA section so a
    // swap-remove that lands an entity in the wrong slot lights
    // up here.
    var ai: u8 = 0;
    while (ai < world.archetype_count) : (ai += 1) {
        hashArchetype(world, ai, ids, &h);
    }

    return h.final();
}

/// Hash one archetype's worth of chunks. Pulled out of the
/// fingerprint function to keep both under the 70-line cap.
fn hashArchetype(world: *archetype.World, ai: u8, ids: components.Ids, h: *std.hash.XxHash3) void {
    assert(ai < world.archetype_count);
    var ctx: HashCtx = .{ .ids = ids, .h = h };
    archetype.forEachChunk(world, ai, &ctx, hashChunkCallback);
}

const HashCtx = struct {
    ids: components.Ids,
    h: *std.hash.XxHash3,
};

/// Per-chunk callback. Stride-and-count slices keep us inside the
/// live region (`[0..entity_count)`); padding past the live count
/// is uninitialised on a freshly-allocated chunk and would poison
/// the hash if we read it.
fn hashChunkCallback(ctx_opaque: *anyopaque, view: *const archetype.ChunkView) void {
    const ctx: *HashCtx = @ptrCast(@alignCast(ctx_opaque));
    const count: u32 = view.entity_count;
    // The slices below run `[0..count)` across each SoA section; a
    // count past the chunk cap would hash into the next archetype's
    // memory (CLAUDE rule 3, pairs with the writer's cap asserts).
    assert(count <= limits.ENTITIES_PER_CHUNK);
    if (count == 0) return;

    // Entity back-pointers — the chunk's own bookkeeping. A
    // swap-remove drift would mis-pair these with the component
    // arrays; folding them in catches that.
    const entity_bytes = @as([*]const u8, @ptrCast(view.entities))[0 .. count * @sizeOf(archetype.Entity)];
    ctx.h.update(entity_bytes);

    // Components. The Pass 1 v1 archetype has only the three; we
    // hash each in registration order so the byte stream is
    // stable.
    hashComponentSection(view, ctx.ids.transform, count, ctx.h);
    hashComponentSection(view, ctx.ids.velocity, count, ctx.h);
    hashComponentSection(view, ctx.ids.box_bounds, count, ctx.h);
}

fn hashComponentSection(
    view: *const archetype.ChunkView,
    comp_id: archetype.ComponentId,
    count: u32,
    h: *std.hash.XxHash3,
) void {
    assert(comp_id < limits.MAX_COMPONENT_TYPES);
    assert(count <= limits.ENTITIES_PER_CHUNK);
    const stride: u32 = view.component_strides[comp_id];
    if (stride == 0) return; // archetype lacks this component
    const base = view.component_arrays[comp_id] orelse unreachable;
    h.update(base[0 .. count * stride]);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "replay: two runs from the same seed produce identical fingerprints" {
    // Each run allocates fresh state because the world's chunk
    // pool, snapshot ring, and entity slot table all carry "since
    // last init" state that would otherwise leak across runs and
    // mask determinism bugs.
    //
    // Heap allocations: World ~2.3 MiB, Snapshots ~225 KiB,
    // ReplayCapture ~76 KiB. Two of each ⇒ ~5.2 MiB total.
    // testing.allocator handles it without complaint.

    const world_a = try testing.allocator.create(archetype.World);
    defer testing.allocator.destroy(world_a);
    archetype.worldInitInPlace(world_a);

    const snapshots_a = try testing.allocator.create(snapshot.Snapshots);
    defer testing.allocator.destroy(snapshots_a);
    snapshot.snapshotsInitInPlace(snapshots_a);

    // Empty BVH — see runReplay's docstring. The replay's player
    // never touches the world geometry, so the no-collision
    // pass-through is bit-stable and matches Pass 7.1's path.
    const bvh_a = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh_a);
    accel.initInPlace(bvh_a);

    const decal_a = try testing.allocator.create(decal.DecalRing);
    defer testing.allocator.destroy(decal_a);
    decal.initInPlace(decal_a);

    const tracer_a = try testing.allocator.create(tracer.TracerRing);
    defer testing.allocator.destroy(tracer_a);
    tracer.initInPlace(tracer_a);

    const audio_a = try testing.allocator.create(audio_event_ring.AudioEventRing);
    defer testing.allocator.destroy(audio_a);
    audio_event_ring.initInPlace(audio_a);

    const capture_a = try testing.allocator.create(ReplayCapture);
    defer testing.allocator.destroy(capture_a);

    runReplay(world_a, snapshots_a, bvh_a, decal_a, tracer_a, audio_a, capture_a);

    const world_b = try testing.allocator.create(archetype.World);
    defer testing.allocator.destroy(world_b);
    archetype.worldInitInPlace(world_b);

    const snapshots_b = try testing.allocator.create(snapshot.Snapshots);
    defer testing.allocator.destroy(snapshots_b);
    snapshot.snapshotsInitInPlace(snapshots_b);

    const bvh_b = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh_b);
    accel.initInPlace(bvh_b);

    const decal_b = try testing.allocator.create(decal.DecalRing);
    defer testing.allocator.destroy(decal_b);
    decal.initInPlace(decal_b);

    const tracer_b = try testing.allocator.create(tracer.TracerRing);
    defer testing.allocator.destroy(tracer_b);
    tracer.initInPlace(tracer_b);

    const audio_b = try testing.allocator.create(audio_event_ring.AudioEventRing);
    defer testing.allocator.destroy(audio_b);
    audio_event_ring.initInPlace(audio_b);

    const capture_b = try testing.allocator.create(ReplayCapture);
    defer testing.allocator.destroy(capture_b);

    runReplay(world_b, snapshots_b, bvh_b, decal_b, tracer_b, audio_b, capture_b);

    // Per-tick hash sequences must match exactly. We loop
    // explicitly so a failure points at the *first* divergent
    // tick — not the whole array. That's what you want when
    // hunting drift; the first tick that disagrees is the one
    // closest to the bug.
    var t: u32 = 0;
    while (t < REPLAY_TICKS) : (t += 1) {
        if (capture_a.tick_hashes[t] != capture_b.tick_hashes[t]) {
            std.debug.print(
                "replay: hash divergence at tick {d}: a=0x{x:0>16} b=0x{x:0>16}\n",
                .{ t, capture_a.tick_hashes[t], capture_b.tick_hashes[t] },
            );
            return error.ReplayHashMismatch;
        }
    }

    // Belt-and-braces: byte-for-byte compare of the final
    // snapshot. A hash collision that aligned both runs would
    // slip past the loop above; this is the catch-all.
    const a_bytes = std.mem.asBytes(&capture_a.final_snapshot);
    const b_bytes = std.mem.asBytes(&capture_b.final_snapshot);
    try testing.expect(std.mem.eql(u8, a_bytes, b_bytes));
}

test "replay: tick hashes are non-trivial (not all zero, not all the same)" {
    // Sanity: if the hash function or the fingerprint walk silently
    // returned 0 for everything, the determinism test above would
    // pass spuriously. Assert at least two distinct hash values
    // across the run, and no all-zero output.
    const world = try testing.allocator.create(archetype.World);
    defer testing.allocator.destroy(world);
    archetype.worldInitInPlace(world);

    const snapshots = try testing.allocator.create(snapshot.Snapshots);
    defer testing.allocator.destroy(snapshots);
    snapshot.snapshotsInitInPlace(snapshots);

    const bvh = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(bvh);
    accel.initInPlace(bvh);

    const decal_ring = try testing.allocator.create(decal.DecalRing);
    defer testing.allocator.destroy(decal_ring);
    decal.initInPlace(decal_ring);

    const tracer_ring = try testing.allocator.create(tracer.TracerRing);
    defer testing.allocator.destroy(tracer_ring);
    tracer.initInPlace(tracer_ring);

    const audio_events = try testing.allocator.create(audio_event_ring.AudioEventRing);
    defer testing.allocator.destroy(audio_events);
    audio_event_ring.initInPlace(audio_events);

    const capture = try testing.allocator.create(ReplayCapture);
    defer testing.allocator.destroy(capture);

    runReplay(world, snapshots, bvh, decal_ring, tracer_ring, audio_events, capture);

    var distinct_count: u32 = 0;
    var zero_count: u32 = 0;
    const seen_first: u64 = capture.tick_hashes[0];
    var t: u32 = 0;
    while (t < REPLAY_TICKS) : (t += 1) {
        const h = capture.tick_hashes[t];
        if (h == 0) zero_count += 1;
        if (h != seen_first) distinct_count += 1;
    }
    try testing.expectEqual(@as(u32, 0), zero_count);
    try testing.expect(distinct_count > 0);
}
