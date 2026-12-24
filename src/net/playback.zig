//! What an online client shows of everybody else.
//!
//! A client simulates only its own player and hears about the others from
//! the server, 128 snapshots a second that the network delivers unevenly.
//! Drawing the newest one would make people stutter. So they are played
//! back on a smooth clock that runs a little behind the newest snapshot,
//! and drawn between the two snapshots around that moment.
//!
//! The client reports the same moment as `view_tick`, which is where the
//! server puts everyone before it checks a shot. What a player aims at is
//! therefore what the server tests, whatever the delay.
//!
//! The result has the shape of a world from the client's own simulation:
//! the player at this machine in entry 0, everybody else after it. Bodies,
//! radar and footsteps read it without knowing where it came from.

const std = @import("std");
const assert = std.debug.assert;

const gunfire = @import("gunfire.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const snapshot = @import("../core/snapshot.zig");
const snapshot_history = @import("snapshot_history.zig");

/// How fast the clock closes on its target, per second. Slow enough that
/// one late packet does not show, fast enough to follow a drifting clock.
const CATCH_UP_PER_S: f64 = 2;
/// A longer frame counts for this much.
const STEP_MAX_S: f64 = 0.25;

comptime {
    // Slowing down must never turn into running backwards.
    assert(CATCH_UP_PER_S * limits.PLAYBACK_SNAP_TICKS < limits.SIM_HZ);
}

/// About 150 KiB, so it lives on the heap.
pub const Playback = struct {
    /// The snapshots around the moment shown. Only the players and the
    /// grenades are filled in.
    before: snapshot.WorldSnapshot,
    after: snapshot.WorldSnapshot,
    /// Blend from `before` to `after`.
    alpha: f32,
    /// The moment shown, in the server's ticks. 0 before the first snapshot.
    moment_ticks: f64,
    last_ns: u64,
    /// The others' shots, fired again as they are shown.
    gunfire: gunfire.Gunfire,

    pub noinline fn initInPlace(self: *Playback) void {
        @memset(std.mem.asBytes(&self.before), 0);
        @memset(std.mem.asBytes(&self.after), 0);
        self.alpha = 0;
        self.moment_ticks = 0;
        self.last_ns = 0;
        self.gunfire.initInPlace();
        assert(self.before.player_count == 0);
        assert(self.after.player_count == 0);
    }

    /// The tick to report to the server, 0 while nothing is shown.
    pub fn viewTick(self: *const Playback) u32 {
        assert(self.moment_ticks >= 0);
        assert(self.moment_ticks <= std.math.maxInt(u32));
        return @intFromFloat(@round(self.moment_ticks));
    }

    /// Move the clock on to `now_ns` and rebuild both worlds. Once per frame.
    pub fn advance(self: *Playback, inputs: Inputs) void {
        assert(inputs.now_ns >= self.last_ns);
        const step_ns = if (self.last_ns == 0) 0 else inputs.now_ns - self.last_ns;
        self.last_ns = inputs.now_ns;
        const step_s = @min(@as(f64, @floatFromInt(step_ns)) / std.time.ns_per_s, STEP_MAX_S);
        self.moment_ticks = nextMoment(self.moment_ticks, inputs.newest_tick, step_s);

        const around = find(inputs.history, self.moment_ticks);
        fill(&self.before, inputs.own.prev, around.before, inputs.own_id);
        fill(&self.after, inputs.own.latest, around.after, inputs.own_id);
        self.alpha = around.alpha;
        assert(self.alpha >= 0);
        assert(self.alpha <= 1);
    }
};

pub const Inputs = struct {
    /// The client's own simulation, for entry 0.
    own: snapshot.RenderView,
    /// What the server sent lately.
    history: *const snapshot_history.SnapshotHistory,
    /// 0 without a server.
    newest_tick: u32,
    /// The slot the server gave this client.
    own_id: u32,
    now_ns: u64,
};

fn nextMoment(moment: f64, newest_tick: u32, step_s: f64) f64 {
    assert(step_s >= 0);
    assert(step_s <= STEP_MAX_S);
    if (newest_tick == 0) return 0;
    const newest: f64 = @floatFromInt(newest_tick);
    // Tick 0 means "nothing yet" to the server.
    const target = @max(newest - limits.PLAYBACK_DELAY_TICKS, 1);
    // Just joined, back after an outage, or the server started over.
    if (moment == 0 or @abs(target - moment) > limits.PLAYBACK_SNAP_TICKS) return target;

    const ran = moment + step_s * limits.SIM_HZ;
    const eased = ran + (target - ran) * (1 - @exp(-CATCH_UP_PER_S * step_s));
    // Nobody is drawn past what the server said: guesses would show people
    // where no shot can hit them.
    return std.math.clamp(eased, 1, newest);
}

const Around = struct {
    before: ?*const snapshot.WorldSnapshot,
    after: ?*const snapshot.WorldSnapshot,
    alpha: f32,
};

/// The nearest snapshots on both sides of `moment`. Lost packets leave
/// gaps, so they need not be one tick apart.
fn find(history: *const snapshot_history.SnapshotHistory, moment: f64) Around {
    assert(moment >= 0);
    if (moment == 0) return .{ .before = null, .after = null, .alpha = 0 };
    var before: ?*const snapshot.WorldSnapshot = null;
    var after: ?*const snapshot.WorldSnapshot = null;
    for (&history.slots, history.slot_ticks) |*slot, slot_tick| {
        if (slot_tick == 0) continue;
        const at: f64 = @floatFromInt(slot_tick);
        if (at <= moment) {
            if (before == null or slot.tick > before.?.tick) before = slot;
        } else {
            if (after == null or slot.tick < after.?.tick) after = slot;
        }
    }
    const from = before orelse return .{ .before = after, .after = after, .alpha = 0 };
    const to = after orelse return .{ .before = from, .after = from, .alpha = 0 };
    assert(from.tick < to.tick);
    const gap: f64 = @floatFromInt(to.tick - from.tick);
    const into = moment - @as(f64, @floatFromInt(from.tick));
    return .{ .before = from, .after = to, .alpha = @floatCast(std.math.clamp(into / gap, 0, 1)) };
}

/// The player at this machine from `own`, then everybody else from `theirs`.
fn fill(out: *snapshot.WorldSnapshot, own: *const snapshot.WorldSnapshot, theirs: ?*const snapshot.WorldSnapshot, own_id: u32) void {
    assert(own.player_count <= limits.MAX_PLAYERS);
    assert(own_id < limits.MAX_NET_PLAYERS);
    out.tick = own.tick;
    out.player_count = 0;
    out.projectile_count = 0;
    @memset(&out.player_ids, snapshot.PLAYER_ID_NONE);
    if (own.player_count == 0) return;
    out.players[0] = own.players[0];
    out.player_ids[0] = snapshot.PLAYER_ID_HOST;
    out.player_count = 1;
    // The client's simulation flies everybody's grenades. Bodies look here
    // for the blast that throws them.
    assert(own.projectile_count <= limits.MAX_PROJECTILES);
    out.projectile_count = own.projectile_count;
    @memcpy(out.projectiles[0..own.projectile_count], own.projectiles[0..own.projectile_count]);

    const world = theirs orelse return;
    assert(world.player_count <= limits.MAX_PLAYERS);
    for (world.players[0..world.player_count], world.player_ids[0..world.player_count]) |*player, id| {
        if (id == own_id) continue;
        // The ids come off the wire, and readers index tables with them.
        if (id >= limits.MAX_NET_PLAYERS and id != snapshot.PLAYER_ID_HOST) continue;
        // Here that id means the player at this machine, so the server's
        // own player gets the slot which that leaves free.
        const shown_id: u8 = if (id == snapshot.PLAYER_ID_HOST) @intCast(own_id) else id;
        // Full only in a world this client is not in yet.
        if (out.player_count == limits.MAX_PLAYERS) break;
        out.players[out.player_count] = player.*;
        out.player_ids[out.player_count] = shown_id;
        out.player_count += 1;
    }
    assert(out.player_count >= 1);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

const Scene = struct {
    playback: *Playback,
    history: *snapshot_history.SnapshotHistory,
    own: *snapshot.WorldSnapshot,
    sent: *snapshot.WorldSnapshot,

    fn init() !Scene {
        const playback = try testing.allocator.create(Playback);
        errdefer testing.allocator.destroy(playback);
        const history = try testing.allocator.create(snapshot_history.SnapshotHistory);
        errdefer testing.allocator.destroy(history);
        const own = try testing.allocator.create(snapshot.WorldSnapshot);
        errdefer testing.allocator.destroy(own);
        const sent = try testing.allocator.create(snapshot.WorldSnapshot);
        playback.initInPlace();
        snapshot_history.initInPlace(history);
        @memset(std.mem.asBytes(own), 0);
        @memset(std.mem.asBytes(sent), 0);
        own.player_count = 1;
        own.player_ids[0] = snapshot.PLAYER_ID_HOST;
        own.players[0].transform.position = math.Vec3.init(0, 50, 0);
        return .{ .playback = playback, .history = history, .own = own, .sent = sent };
    }

    fn deinit(self: *const Scene) void {
        testing.allocator.destroy(self.playback);
        testing.allocator.destroy(self.history);
        testing.allocator.destroy(self.own);
        testing.allocator.destroy(self.sent);
    }

    /// A snapshot in which everybody stands at x = tick / 100, each on the
    /// y of their own id.
    fn receive(self: *const Scene, tick: u32, ids: []const u8) void {
        self.sent.tick = tick;
        self.sent.player_count = @intCast(ids.len);
        for (ids, 0..) |id, index| {
            self.sent.player_ids[index] = id;
            self.sent.players[index].health = 100;
            self.sent.players[index].transform.position = math.Vec3.init(@as(f32, @floatFromInt(tick)) / 100, @floatFromInt(id), 0);
        }
        snapshot_history.record(self.history, self.sent);
    }

    fn show(self: *const Scene, newest_tick: u32, now_ns: u64) void {
        self.playback.advance(.{
            .own = .{ .prev = self.own, .latest = self.own },
            .history = self.history,
            .newest_tick = newest_tick,
            .own_id = 3,
            .now_ns = now_ns,
        });
    }
};

test "playback: everyone but the client itself, whichever slots they have" {
    const scene = try Scene.init();
    defer scene.deinit();
    const host = snapshot.PLAYER_ID_HOST;
    // Player 1 leaves between the snapshots, which moves the client from
    // entry 2 to entry 1. Id 200 is no player.
    scene.receive(100, &.{ host, 1, 3, 7 });
    scene.receive(103, &.{ host, 3, 7, 200 });
    scene.show(103, std.time.ns_per_s);
    try testing.expectEqualSlices(u8, &.{ host, 3, 1, 7 }, scene.playback.before.player_ids[0..scene.playback.before.player_count]);
    try testing.expectEqualSlices(u8, &.{ host, 3, 7 }, scene.playback.after.player_ids[0..scene.playback.after.player_count]);
    try testing.expectEqual(50, scene.playback.after.players[0].transform.position.y());
    try testing.expectEqual(7, scene.playback.after.players[2].transform.position.y());

    // Without the server only the client is left.
    snapshot_history.initInPlace(scene.history);
    scene.show(0, 2 * std.time.ns_per_s);
    try testing.expectEqual(1, scene.playback.after.player_count);
    try testing.expectEqual(0, scene.playback.viewTick());
}

test "playback: motion stays even through late and lost snapshots" {
    // The server's clock starts 1,000 ticks in and everyone moves 1 cm per
    // tick. Snapshots arrive up to 1.5 ticks late and every ninth is lost,
    // while the client draws at 120 Hz. Every frame must then move people
    // by about 128 / 120 of a tick, and never back.
    const scene = try Scene.init();
    defer scene.deinit();
    const frame_ns: u64 = std.time.ns_per_s / 120;
    const tick_ns: u64 = std.time.ns_per_s / limits.SIM_HZ;
    var newest: u32 = 1000;
    var next: u32 = 1001;
    scene.receive(newest, &.{ snapshot.PLAYER_ID_HOST, 3 });
    var last_x: f32 = 0;
    for (1..1200) |frame| {
        const now_ns = frame * frame_ns;
        while ((next - 1000) * tick_ns + (next % 4) * tick_ns / 2 <= now_ns) : (next += 1) {
            if (next % 9 == 0) continue;
            newest = next;
            scene.receive(newest, &.{ snapshot.PLAYER_ID_HOST, 3 });
        }
        scene.show(newest, now_ns);
        const shown = scene.playback;
        const from = shown.before.players[1].transform.position.x();
        const x = std.math.lerp(from, shown.after.players[1].transform.position.x(), shown.alpha);
        const moved = x - last_x;
        last_x = x;
        try testing.expect(shown.viewTick() <= newest);
        // The clock settles in the first second.
        if (frame <= 120) continue;
        try testing.expectApproxEqAbs(0.01 * 128.0 / 120.0, moved, 0.0025);
        // What the server is told is what was drawn, to half a tick.
        try testing.expectApproxEqAbs(x * 100, @as(f32, @floatFromInt(shown.viewTick())), 0.51);
    }
}

test "playback: a silent server freezes people, and a new one starts over" {
    const scene = try Scene.init();
    defer scene.deinit();
    scene.receive(5000, &.{ snapshot.PLAYER_ID_HOST, 3 });
    for (1..60) |frame| scene.show(5000, frame * std.time.ns_per_s / 60);
    try testing.expect(scene.playback.viewTick() <= 5000);
    try testing.expectEqual(50, scene.playback.after.players[1].transform.position.x());

    snapshot_history.initInPlace(scene.history);
    scene.receive(40, &.{ snapshot.PLAYER_ID_HOST, 3 });
    scene.show(40, 2 * std.time.ns_per_s);
    try testing.expectEqual(40 - limits.PLAYBACK_DELAY_TICKS, scene.playback.viewTick());
}
