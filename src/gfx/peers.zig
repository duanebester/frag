//! Peer-capsule render pass producer + GPU buffer ring -- Phase 7 Pass 7.7.
//!
//! What this file is
//! -----------------
//! The render-side complement to `geom/bot_proxy.zig`. The
//! engine owns:
//!
//!   * One **static two-cylinder mesh** uploaded once at init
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
//!   * `params = (cos(yaw), sin(yaw), 0, 0)`.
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
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const gfx_camera = @import("camera.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const shaders = @import("shaders.zig");
const snapshot = @import("../core/snapshot.zig");

// =============================================================================
// Constants
// =============================================================================

/// One instance per snapshot player slot, minus the local viewer
/// at slot 0. The producer never emits more than this, asserted at
/// the bottom of `produce`.
pub const MAX_PEER_INSTANCES: u32 = limits.MAX_PLAYERS - 1;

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
/// `MAX_PEER_INSTANCES * sizeof(PeerInstance)` =
/// 31 * 48 B = 1488 B -- inline-OK (CLAUDE rule 14, < 50 KiB cap).
pub const PeerFrame = struct {
    instances: [MAX_PEER_INSTANCES]shaders.PeerInstance,
    instance_count: u32,
};

/// Initialise an empty peer frame. Out-pointer per CLAUDE rule 13.
pub fn peerFrameInitInPlace(self: *PeerFrame) void {
    self.instance_count = 0;
    // `instances` left undefined -- `produce` overwrites every slot
    // it uses before bumping the count.
}

// =============================================================================
// PeerBuffers -- triple-buffered GPU ring + the shared static mesh
// =============================================================================

/// Bundles the static two-cylinder mesh handles and the triple-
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
    /// Triple-buffered ring of instance buffers, one per inflight
    /// drawable. Each is sized at
    /// `MAX_PEER_INSTANCES * sizeof(PeerInstance)` = 1488 B.
    instance_buffers: [PEER_INFLIGHT_SLOTS]objc.Id,
    /// Bytes per instance buffer; pinned at init, asserted by the
    /// per-frame upload.
    instance_capacity_bytes: u32,
    /// Index count of the static mesh -- passed to
    /// `drawIndexedPrimitives:indexCount:`. Captured at init so the
    /// encoder doesn't have to re-derive it from the comptime
    /// constants.
    index_count: u32,
};

/// Allocate the static capsule mesh on the GPU + the triple-
/// buffered instance ring. Out-pointer per CLAUDE rule 13;
/// `noinline` per CLAUDE rule 14 -- we pull in several `objc_msgSend`
/// trampolines and the inlined version would bloat engine init.
///
/// The mesh data comes from `bot_proxy.bake()` (comptime), so
/// the source slices live in `.rodata` and the upload is a single
/// `newBufferWithBytes:` call per buffer. Same `StorageModeShared`
/// the level mesh uses (Apple Silicon unified memory; no separate
/// CPU/GPU copy).
pub noinline fn peerBuffersInitInPlace(self: *PeerBuffers, device: objc.Id) void {
    assert(device != null);

    const mesh_data = comptime bot_proxy.bake();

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

    self.index_count = @intCast(mesh_data.indices.len);

    const cap: u32 = MAX_PEER_INSTANCES * @sizeOf(shaders.PeerInstance);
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
/// has no instances (the caller skips the pass entirely).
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
    if (frame.instance_count == 0) return null;
    assert(frame.instance_count <= MAX_PEER_INSTANCES);

    const slot: u32 = @intCast(frame_index % @as(u64, PEER_INFLIGHT_SLOTS));
    const buffer = self.instance_buffers[slot];
    assert(buffer != null);

    const bytes_to_copy: usize = @as(usize, frame.instance_count) *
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

/// Build the per-frame peer instance list from the latest published
/// snapshot. Skips `players[0]` (the local viewer, always at slot 0
/// per `sim/tick.zig:writePlayers` invariant), then appends one
/// instance per active peer slot whose HP > 0.
///
/// We *do* check `player_ids[i]` against `PLAYER_ID_NONE` even
/// though the snapshot writer pins trailing slots to that sentinel
/// already. The check is defensive (CLAUDE rule 11: positive
/// invariant on the visible range) -- if a future producer bug ever
/// left a stale slot in the visible range it would surface as a
/// rendering glitch (wrong colour, possibly identity-quat orientation),
/// not a crash.
///
/// Pass 7.7 follow-up -- skip slots with `health == 0`. Without
/// this gate, a killed bot's capsule stays parked at its
/// death-tick position for the full 8-second respawn window
/// (peer-player state is *not* deactivated on death; deactivate
/// is reserved for the disconnect lifecycle in `peer_players.zig`).
/// The shooter then sees no visual feedback for a kill -- the
/// capsule sits there absorbing tracers, dies silently, and 8 s
/// later "teleports" to a new spawn. Reading `health` from the
/// per-peer snapshot keeps the producer pure (no need for a
/// `HealthState` pointer) and matches the writer side, which
/// already populates `players[i].health` from sim's live HP
/// table every tick. CLAUDE rule 11: positive form -- render the
/// alive set, not "render minus the dead set."
/// Peers are drawn between their pose in `prev` and `latest` by
/// `alpha`, the same blend the local camera uses. Without it, peers
/// jump by however many ticks ran this frame: at 60 Hz that alternates
/// 2 and 3 ticks (128 / 60), so moving players visibly lurch. A peer is
/// matched across snapshots by `player_ids`, because slot indices shift
/// when players join or leave; one missing from `prev`, dead in `prev`,
/// or teleported (respawn) is drawn at `latest` without blending.
pub fn produce(
    frame: *PeerFrame,
    prev: *const snapshot.WorldSnapshot,
    snap: *const snapshot.WorldSnapshot,
    alpha: f32,
) void {
    assert(alpha >= 0.0);
    assert(alpha <= 1.0);
    frame.instance_count = 0;

    // `player_count` includes the local player at slot 0. Walk
    // `[1, player_count)` so we render every peer but never the
    // local viewer's own capsule (first-person camera; the player
    // wouldn't see their own feet anyway).
    if (snap.player_count <= 1) return;
    assert(snap.player_count <= limits.MAX_PLAYERS);

    var i: u32 = 1;
    while (i < snap.player_count) : (i += 1) {
        const p = &snap.players[i];
        const id: u8 = snap.player_ids[i];
        // Defensive guard -- see doc comment above.
        if (id == snapshot.PLAYER_ID_NONE) continue;
        // Pass 7.7 follow-up: dead peers do not render. The
        // shooter needs immediate visual feedback for kills.
        // CLAUDE rule 11: positive form.
        if (p.health == 0) continue;

        appendPeer(frame, blendedPose(prev, p, id, alpha), id);
    }

    assert(frame.instance_count <= MAX_PEER_INSTANCES);
}

// =============================================================================
// Internals
// =============================================================================

/// A peer's drawn position and facing for this frame.
const Pose = struct { position: math.Vec3, yaw: f32 };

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
    const latest: Pose = .{ .position = latest_pose.transform.position, .yaw = latest_pose.look_yaw };

    var i: u32 = 1;
    while (i < prev.player_count) : (i += 1) {
        if (prev.player_ids[i] != id) continue;
        const before = &prev.players[i];
        if (before.health == 0) return latest;
        const from = before.transform.position;
        if (from.sub(latest.position).length() > MAX_BLEND_DISTANCE_M) return latest;
        return .{
            .position = from.lerp(latest.position, alpha),
            .yaw = gfx_camera.lerpAngleShortest(before.look_yaw, latest.yaw, alpha),
        };
    }
    return latest;
}

/// Encode one peer's `PlayerSnapshot` + stable id into a
/// `PeerInstance`. Pre-computes `cos`/`sin` of the yaw so the
/// vertex shader runs the 2x2 rotation without trig.
inline fn appendPeer(
    frame: *PeerFrame,
    pose: Pose,
    id: u8,
) void {
    assert(frame.instance_count < MAX_PEER_INSTANCES);

    const yaw = pose.yaw;
    const cos_yaw: f32 = @cos(yaw);
    const sin_yaw: f32 = @sin(yaw);

    const color_xyz = colorForId(id);

    frame.instances[frame.instance_count] = .{
        .centre = math.Vec4.init(
            pose.position.x(),
            pose.position.y(),
            pose.position.z(),
            0.0, // CLAUDE rule 21 -- explicit zero on the unused lane.
        ),
        .params = math.Vec4.init(cos_yaw, sin_yaw, 0.0, 0.0),
        .color = math.Vec4.init(color_xyz[0], color_xyz[1], color_xyz[2], 1.0),
    };
    frame.instance_count += 1;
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
    // Eight pleasant linear-space RGB triples (gamma-aware would
    // be slightly off; close enough for v1). Indexed by
    // `id & 0x07` so the palette wraps at slot 8.
    const palette: [8][3]f32 = .{
        .{ 0.95, 0.30, 0.30 }, // red
        .{ 0.30, 0.55, 0.95 }, // blue
        .{ 0.35, 0.85, 0.40 }, // green
        .{ 0.95, 0.75, 0.20 }, // amber
        .{ 0.75, 0.40, 0.95 }, // purple
        .{ 0.95, 0.50, 0.20 }, // orange
        .{ 0.20, 0.85, 0.85 }, // cyan
        .{ 0.95, 0.50, 0.70 }, // pink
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

test "peerFrameInitInPlace produces an empty frame" {
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
}

test "produce on an empty snapshot emits zero instances" {
    var frame: PeerFrame = undefined;
    peerFrameInitInPlace(&frame);
    const snap = emptySnapshot();
    produce(&frame, &snap, &snap, 0.0);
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
    produce(&frame, &snap, &snap, 0.0);
    try testing.expectEqual(@as(u32, 0), frame.instance_count);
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

    produce(&frame, &snap, &snap, 0.0);
    try testing.expectEqual(@as(u32, 1), frame.instance_count);

    const inst = frame.instances[0];
    // Centre is forwarded verbatim.
    try testing.expectApproxEqAbs(@as(f32, 5.0), inst.centre.x(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.0), inst.centre.y(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.9), inst.centre.z(), 1e-6);
    // Unused lanes pinned to zero.
    try testing.expectEqual(@as(f32, 0.0), inst.centre.w());
    // params.x = cos(pi/2) ~ 0, params.y = sin(pi/2) = 1.
    try testing.expectApproxEqAbs(@as(f32, 0.0), inst.params.x(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.0), inst.params.y(), 1e-6);
    try testing.expectEqual(@as(f32, 0.0), inst.params.z());
    try testing.expectEqual(@as(f32, 0.0), inst.params.w());
    // Color alpha is solid 1.0.
    try testing.expectEqual(@as(f32, 1.0), inst.color.w());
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

    produce(&frame, &snap, &snap, 0.0);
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

    produce(&frame, &snap, &snap, 0.0);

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
    produce(&frame, &snap, &snap, 0.0);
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
    produce(&frame, &prev, &latest, 0.25);
    try testing.expectEqual(@as(u32, 2), frame.instance_count);
    try testing.expectApproxEqAbs(@as(f32, 4.02), frame.instances[0].centre.x(), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 15.0), frame.instances[1].centre.x(), 1e-6);
}
