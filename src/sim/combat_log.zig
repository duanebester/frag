//! The last hits, in the order they landed.
//!
//! The simulation writes and the HUD reads. Several ticks can run between
//! two frames, so the reader keeps its own place and catches up, instead
//! of watching flags that live for one tick. Nothing in the simulation
//! reads the log, so it cannot change the outcome of a match.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const vitals = @import("health.zig");

/// `fall` is a death by falling off the map. The attacker is whoever hurt the
/// victim just before, or else the victim.
pub const Kind = enum(u8) { body, head, melee, grenade, fall };

pub const Hit = struct {
    /// Where the attacker stood when it landed, or where the grenade went
    /// off. The attacker may be elsewhere, or dead, once it is drawn.
    from: math.Vec3,
    /// Health table slots, like `teams.Teams`. Both are the same when a
    /// grenade hurts whoever threw it, or when someone falls by themselves.
    attacker: u8,
    victim: u8,
    kind: Kind,
    killed: bool,
};

/// What someone's hands feel of a fight, the weakest first.
pub const Jolt = enum(u8) { hit, kill, hurt };

/// One fighter lands at most one shot or swing per tick, so a reader that
/// looks every frame has room to spare for a few blasts as well.
pub const CAPACITY: u32 = 256;

comptime {
    assert(CAPACITY >= vitals.HEALTH_TABLE_SIZE * limits.MAX_SUBSTEPS_PER_FRAME);
}

pub const CombatLog = struct {
    hits: [CAPACITY]Hit,
    /// Hits ever written. Hit number `n` is at `n % CAPACITY`.
    total: u64,

    pub fn initInPlace(self: *CombatLog) void {
        // Slots are only read below `total`, so they can stay undefined.
        self.total = 0;
        assert(self.total == 0);
    }

    pub fn push(self: *CombatLog, hit: Hit) void {
        assert(hit.attacker < vitals.HEALTH_TABLE_SIZE);
        assert(hit.victim < vitals.HEALTH_TABLE_SIZE);
        if (hit.attacker == hit.victim) assert(hit.kind == .grenade or hit.kind == .fall);
        assert(hit.from.isFinite());
        self.hits[@intCast(self.total % CAPACITY)] = hit;
        self.total += 1;
    }

    /// The next hit for a reader that has seen `seen` of them, or null when
    /// it is up to date. A reader too far behind skips what was overwritten.
    pub fn next(self: *const CombatLog, seen: *u64) ?Hit {
        assert(seen.* <= self.total);
        if (seen.* == self.total) return null;
        seen.* = @max(seen.*, self.total -| CAPACITY);
        const hit = self.hits[@intCast(seen.* % CAPACITY)];
        seen.* += 1;
        assert(seen.* <= self.total);
        return hit;
    }

    /// The strongest of the hits that `who` landed or took since `seen`, or
    /// null for none. One frame can bring several, and a hand feels only one.
    pub fn jolt(self: *const CombatLog, seen: *u64, who: u8) ?Jolt {
        assert(who < vitals.HEALTH_TABLE_SIZE);
        var strongest: ?Jolt = null;
        for (0..CAPACITY) |_| {
            const hit = self.next(seen) orelse break;
            if (hit.attacker != who and hit.victim != who) continue;
            const felt: Jolt = if (hit.victim == who) .hurt else if (hit.killed) .kill else .hit;
            if (strongest == null or @backingInt(felt) > @backingInt(strongest.?)) strongest = felt;
        }
        assert(seen.* == self.total);
        return strongest;
    }
};

const testing = std.testing;

test "combat log: a reader sees every hit once, and skips only overwritten ones" {
    const log = try testing.allocator.create(CombatLog);
    defer testing.allocator.destroy(log);
    log.initInPlace();
    var seen: u64 = 0;
    try testing.expectEqual(null, log.next(&seen));

    var hit: Hit = .{ .from = math.Vec3.zero, .attacker = 1, .victim = 2, .kind = .body, .killed = false };
    log.push(hit);
    hit.victim = 3;
    log.push(hit);
    try testing.expectEqual(2, log.next(&seen).?.victim);
    try testing.expectEqual(3, log.next(&seen).?.victim);
    try testing.expectEqual(null, log.next(&seen));

    // Two past a full lap: the reader restarts at the oldest one left.
    for (0..CAPACITY + 2) |index| {
        hit.victim = if (index == 2) 9 else 4;
        log.push(hit);
    }
    try testing.expectEqual(9, log.next(&seen).?.victim);
    var left: u32 = 0;
    while (log.next(&seen)) |_| left += 1;
    try testing.expectEqual(CAPACITY - 1, left);
}

test "combat log: a hand feels the strongest of its own hits, once" {
    const log = try testing.allocator.create(CombatLog);
    defer testing.allocator.destroy(log);
    log.initInPlace();
    var seen: u64 = 0;
    const Case = struct { hits: []const [3]u8, felt: ?Jolt };
    // Attacker, victim and whether it killed. The hand is number 5's.
    for ([_]Case{
        .{ .hits = &.{}, .felt = null },
        .{ .hits = &.{.{ 1, 2, 1 }}, .felt = null },
        .{ .hits = &.{.{ 5, 2, 0 }}, .felt = .hit },
        .{ .hits = &.{ .{ 5, 2, 1 }, .{ 5, 3, 0 } }, .felt = .kill },
        .{ .hits = &.{ .{ 1, 5, 0 }, .{ 5, 1, 1 }, .{ 1, 2, 0 } }, .felt = .hurt },
    }) |case| {
        for (case.hits) |hit| log.push(.{ .from = math.Vec3.zero, .attacker = hit[0], .victim = hit[1], .kind = .body, .killed = hit[2] == 1 });
        try testing.expectEqual(case.felt, log.jolt(&seen, 5));
        try testing.expectEqual(null, log.jolt(&seen, 5));
    }
}
