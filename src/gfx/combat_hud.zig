//! Tells the player how the fight is going: the score, their health, who
//! killed whom, and where the shots that hit them came from.
//!
//! `observe` catches up with the simulation's combat log once per frame and
//! keeps what has to fade. `append` draws it on top of `gfx/hud.zig`'s
//! elements, so the score and the killer's name stay readable through the
//! dimmed screen of a dead player.
//!
//! Sizes are in units of 1/1080 of the screen height, so the HUD takes the
//! same share of any display.

const std = @import("std");
const assert = std.debug.assert;

const combat_log = @import("../sim/combat_log.zig");
const glyphs = @import("glyphs.zig");
const hud = @import("hud.zig");
const match = @import("../game/match.zig");
const math = @import("../core/math.zig");
const limits = @import("../limits.zig");
const peers = @import("peers.zig");
const teams = @import("../sim/teams.zig");
const vitals = @import("../sim/health.zig");
const weapons = @import("../sim/weapons.zig");

const FEED_ROWS: u32 = 5;
const FEED_NS: u64 = 6 * std.time.ns_per_s;
/// More attackers than this at once and the oldest arc gives way.
const ARCS: u32 = 4;
const ARC_NS: u64 = 1_200 * std.time.ns_per_ms;
const HURT_NS: u64 = 350 * std.time.ns_per_ms;
const NOBODY: u8 = 0xFF;
/// Three digits. The match ends long before.
const SCORE_MAX: u32 = 999;

const WHITE = [3]f32{ 0.92, 0.95, 1.0 };
const DIM = [3]f32{ 0.55, 0.60, 0.66 };
const YELLOW = [3]f32{ 1.0, 0.78, 0.18 };
const RED = [3]f32{ 1.0, 0.13, 0.08 };
const SHIELD = [3]f32{ 0.23, 0.77, 0.95 };

/// One per health table slot below the player's own.
const callsigns = [_][]const u8{
    "KITE",  "ONYX", "VALE",  "ROOK",  "JADE",  "FLINT", "WREN",  "NOVA",
    "SABLE", "PIKE", "ECHO",  "DUSK",  "HAWK",  "IRIS",  "MICA",  "ZEPH",
    "LYNX",  "CROW", "EMBER", "FROST", "GALE",  "HEX",   "JINX",  "KNOX",
    "LARK",  "MOSS", "NYX",   "ORCA",  "QUILL", "RUNE",  "TALON", "VEX",
};
const NAME_MAX: u32 = 5;

comptime {
    assert(callsigns.len == limits.MAX_NET_PLAYERS);
    for (callsigns) |name| assert(name.len <= NAME_MAX);
}

fn nameOf(slot: u8) []const u8 {
    assert(slot < vitals.HEALTH_TABLE_SIZE);
    return if (slot == vitals.HOST_INDEX) "YOU" else callsigns[slot];
}

const Kill = struct { attacker: u8, victim: u8, kind: combat_log.Kind, at_ns: u64 };
const Arc = struct { attacker: u8, from: math.Vec3, at_ns: u64 };

pub const CombatHud = struct {
    /// Place in the simulation's log.
    seen: u64,
    /// Newest first.
    feed: [FEED_ROWS]Kill,
    feed_count: u32,
    arcs: [ARCS]Arc,
    hurt_ns: u64,
    health: u16,
    killer: u8,

    pub fn initInPlace(self: *CombatHud) void {
        self.seen = 0;
        self.feed_count = 0;
        // A time of 0 has always faded out.
        for (&self.arcs) |*arc| arc.* = .{ .attacker = NOBODY, .from = math.Vec3.zero, .at_ns = 0 };
        self.hurt_ns = 0;
        self.health = 0;
        self.killer = NOBODY;
        assert(self.feed_count == 0);
    }

    /// Catch up with the fight. Returns whether the player was hurt since
    /// the last frame. That comes from their health and not from the log,
    /// because a network client only knows its health.
    pub fn observe(self: *CombatHud, log: *const combat_log.CombatLog, health: u16, now_ns: u64) bool {
        assert(now_ns > 0);
        assert(health <= vitals.MAX_HP);
        while (log.next(&self.seen)) |hit| {
            if (hit.victim == vitals.HOST_INDEX) self.pointAt(&hit, now_ns);
            if (hit.killed) self.addKill(&hit, now_ns);
        }
        const hurt = health < self.health;
        self.health = health;
        if (hurt) self.hurt_ns = now_ns;
        return hurt;
    }

    fn addKill(self: *CombatHud, hit: *const combat_log.Hit, now_ns: u64) void {
        assert(hit.killed);
        assert(self.feed_count <= FEED_ROWS);
        if (hit.victim == vitals.HOST_INDEX) self.killer = hit.attacker;
        std.mem.copyBackwards(Kill, self.feed[1..], self.feed[0 .. FEED_ROWS - 1]);
        self.feed[0] = .{ .attacker = hit.attacker, .victim = hit.victim, .kind = hit.kind, .at_ns = now_ns };
        self.feed_count = @min(self.feed_count + 1, FEED_ROWS);
    }

    /// One arc per attacker, so a burst refreshes its arc.
    fn pointAt(self: *CombatHud, hit: *const combat_log.Hit, now_ns: u64) void {
        assert(hit.victim == vitals.HOST_INDEX);
        assert(hit.from.isFinite());
        var chosen = &self.arcs[0];
        for (&self.arcs) |*arc| {
            if (arc.attacker == hit.attacker) {
                chosen = arc;
                break;
            }
            if (arc.at_ns < chosen.at_ns) chosen = arc;
        }
        chosen.* = .{ .attacker = hit.attacker, .from = hit.from, .at_ns = now_ns };
    }
};

pub const View = struct {
    now_ns: u64,
    width_px: f32,
    height_px: f32,
    /// Where the camera is and which way it looks this frame.
    eye: math.Vec3,
    yaw: f32,
    tick: u32,
    /// Null on a network client: the server does not send the score.
    match: ?*const match.MatchState,
    teams: ?*const teams.Teams,
    /// Left to throw.
    grenades: u8,
    letters: *const glyphs.Letters,
};

/// A frame to draw into, with the screen-relative unit.
const Canvas = struct {
    frame: *hud.HudFrame,
    letters: *const glyphs.Letters,
    unit: f32,
    width: f32,
    height: f32,

    fn text(self: *const Canvas, style: glyphs.Style, words: []const u8, x: f32, y: f32, color: math.Vec4) void {
        hud.appendText(self.frame, self.letters, style, words, x, y, color);
    }

    fn centred(self: *const Canvas, style: glyphs.Style, words: []const u8, x: f32, y: f32, color: math.Vec4) void {
        self.text(style, words, x - self.letters.widthOf(style, words) * 0.5, y, color);
    }
};

/// Premultiplied, as the HUD blends.
fn paint(rgb: [3]f32, alpha: f32) math.Vec4 {
    assert(alpha >= 0);
    assert(alpha <= 1);
    return math.Vec4.init(rgb[0] * alpha, rgb[1] * alpha, rgb[2] * alpha, alpha);
}

/// 1 when it happened, then a straight line to 0. The event time 0 means
/// never.
fn fade(at_ns: u64, now_ns: u64, length_ns: u64) f32 {
    assert(length_ns > 0);
    if (at_ns == 0) return 0;
    const age: f32 = @floatFromInt(now_ns -| at_ns);
    return std.math.clamp(1 - age / @as(f32, @floatFromInt(length_ns)), 0, 1);
}

pub fn append(self: *const CombatHud, frame: *hud.HudFrame, view: *const View) void {
    assert(view.width_px > 0);
    assert(view.height_px > 0);
    assert(view.eye.isFinite());
    const canvas: Canvas = .{ .frame = frame, .letters = view.letters, .unit = view.height_px / 1080.0, .width = view.width_px, .height = view.height_px };
    appendHurt(self, &canvas, view);
    if (self.health > 0) {
        appendHealth(self.health, &canvas);
        appendGrenades(view.grenades, &canvas);
    } else if (self.killer != NOBODY) {
        appendKiller(self.killer, &canvas, view.teams);
    }
    appendFeed(self, &canvas, view);
    const state = view.match orelse return;
    appendScore(state, &canvas, view.teams);
    switch (state.phase) {
        .live => {},
        .warmup => appendWarmup(state, &canvas, view.tick),
        .over => appendResult(state, &canvas, view.teams),
    }
}

/// Red screen edges, and an arc around the crosshair towards each attacker.
fn appendHurt(self: *const CombatHud, canvas: *const Canvas, view: *const View) void {
    const hurt = fade(self.hurt_ns, view.now_ns, HURT_NS);
    assert(hurt <= 1);
    if (hurt > 0) hud.appendShape(
        canvas.frame,
        .{ .x = 0, .y = 0, .width = canvas.width, .height = canvas.height },
        paint(RED, 0.55 * hurt),
        .{ .kind = .edges },
    );
    const radius = 200 * canvas.unit;
    assert(radius > 0);
    for (&self.arcs) |*arc| {
        const strength = fade(arc.at_ns, view.now_ns, ARC_NS);
        if (strength == 0) continue;
        hud.appendShape(canvas.frame, .{
            .x = canvas.width * 0.5 - radius,
            .y = canvas.height * 0.5 - radius,
            .width = radius * 2,
            .height = radius * 2,
        }, paint(RED, 0.95 * strength), .{ .kind = .arc, .angle = screenAngle(view.eye, view.yaw, arc.from) });
    }
}

/// Which way `target` is from the camera, in radians clockwise from
/// straight ahead. World yaw turns the other way.
fn screenAngle(eye: math.Vec3, yaw: f32, target: math.Vec3) f32 {
    assert(std.math.isFinite(yaw));
    const to = target.sub(eye);
    const angle = yaw - std.math.atan2(to.y(), to.x());
    assert(std.math.isFinite(angle));
    return angle;
}

/// Body on the left, shield on the right, each as long as the damage it
/// takes. The body turns red once nothing covers it.
fn appendHealth(health: u16, canvas: *const Canvas) void {
    assert(health > 0);
    assert(health <= vitals.MAX_HP);
    const point = 3 * canvas.unit;
    const gap = 4 * canvas.unit;
    const height = 12 * canvas.unit;
    const body_width = point * vitals.BODY_HP;
    const left = (canvas.width - point * vitals.MAX_HP - gap) * 0.5;
    const top = canvas.height - 48 * canvas.unit;
    const shield = health -| vitals.BODY_HP;
    const body = health - shield;
    const track = paint(.{ 0.02, 0.03, 0.04 }, 0.7);
    const body_rgb = if (shield > 0) WHITE else RED;
    for ([_]struct { x: f32, full: u16, now: u16, rgb: [3]f32 }{
        .{ .x = left, .full = vitals.BODY_HP, .now = body, .rgb = body_rgb },
        .{ .x = left + body_width + gap, .full = vitals.SHIELD_HP, .now = shield, .rgb = SHIELD },
    }) |bar| {
        assert(bar.now <= bar.full);
        const full: f32 = @floatFromInt(bar.full);
        const now: f32 = @floatFromInt(bar.now);
        hud.appendRect(canvas.frame, .{ .x = bar.x, .y = top, .width = point * full, .height = height }, track);
        if (bar.now > 0) hud.appendRect(canvas.frame, .{ .x = bar.x, .y = top, .width = point * now, .height = height }, paint(bar.rgb, 1));
    }
}

/// One round mark for each grenade left, beside the shield bar.
fn appendGrenades(count: u8, canvas: *const Canvas) void {
    assert(count <= weapons.GRENADES_CARRIED);
    const cap = canvas.letters.capHeight(.body);
    const icon = [_]u8{glyphs.GRENADE};
    const step = canvas.letters.widthOf(.body, &icon) + cap * 0.1;
    const pad = cap * 0.4;
    const bars_right = canvas.width * 0.5 + 1.5 * canvas.unit * vitals.MAX_HP;
    const top = canvas.height - 42 * canvas.unit - cap * 0.5;
    assert(top > 0);
    // Pale floors and the pale rifle both pass behind these.
    const plate: hud.Box = .{
        .x = bars_right + 12 * canvas.unit,
        .y = top - pad,
        .width = step * weapons.GRENADES_CARRIED + pad * 2,
        .height = cap + pad * 2,
    };
    hud.appendRect(canvas.frame, plate, paint(.{ 0.02, 0.03, 0.04 }, 0.7));
    for (0..weapons.GRENADES_CARRIED) |index| {
        const left = plate.x + pad + @as(f32, @floatFromInt(index)) * step;
        canvas.text(.body, &icon, left, top, if (index < count) paint(WHITE, 1) else paint(DIM, 0.35));
    }
}

fn appendKiller(killer: u8, canvas: *const Canvas, table: ?*const teams.Teams) void {
    const words = "KILLED BY ";
    // Only a grenade can do that.
    const name = if (killer == vitals.HOST_INDEX) "YOUR OWN GRENADE" else nameOf(killer);
    const lead = canvas.letters.widthOf(.heading, words);
    const left = (canvas.width - lead - canvas.letters.widthOf(.heading, name)) * 0.5;
    const top = canvas.height * 0.53;
    canvas.text(.heading, words, left, top, paint(WHITE, 1));
    canvas.text(.heading, name, left + lead, top, paint(fighterColor(killer, table), 1));
    assert(left > 0);
}

/// Newest kill on top, against the right edge.
fn appendFeed(self: *const CombatHud, canvas: *const Canvas, view: *const View) void {
    assert(self.feed_count <= FEED_ROWS);
    const cap = canvas.letters.capHeight(.feed);
    const row_step = cap * 2.1;
    var top = 20 * canvas.unit;
    for (self.feed[0..self.feed_count]) |*kill| {
        // Full strength until the last fifth of its time.
        const alpha = @min(1, 5 * fade(kill.at_ns, view.now_ns, FEED_NS));
        if (alpha == 0) continue;
        appendKill(kill, canvas, view.teams, .{ .top = top, .cap = cap, .alpha = alpha });
        top += row_step;
    }
    assert(top < canvas.height);
}

fn appendKill(kill: *const Kill, canvas: *const Canvas, table: ?*const teams.Teams, row: struct { top: f32, cap: f32, alpha: f32 }) void {
    assert(row.cap > 0);
    assert(row.alpha > 0);
    const symbol: []const u8 = switch (kill.kind) {
        .body => ">",
        .head => &.{glyphs.HEADSHOT},
        .melee => &.{glyphs.FIST},
        .grenade => &.{glyphs.GRENADE},
    };
    const parts = [_]struct { words: []const u8, rgb: [3]f32 }{
        .{ .words = nameOf(kill.attacker), .rgb = fighterColor(kill.attacker, table) },
        .{ .words = symbol, .rgb = if (kill.kind == .body) DIM else YELLOW },
        .{ .words = nameOf(kill.victim), .rgb = fighterColor(kill.victim, table) },
    };
    const pad = row.cap * 0.6;
    const height = row.cap * 1.8;
    var width = pad;
    for (&parts) |*part| width += canvas.letters.widthOf(.feed, part.words) + pad;
    const left = canvas.width - 20 * canvas.unit - width;
    assert(left > 0);
    hud.appendRect(canvas.frame, .{ .x = left, .y = row.top, .width = width, .height = height }, paint(.{ 0.02, 0.03, 0.04 }, 0.85 * row.alpha));
    const yours = kill.attacker == vitals.HOST_INDEX or kill.victim == vitals.HOST_INDEX;
    if (yours) hud.appendRect(canvas.frame, .{ .x = left + width, .y = row.top, .width = row.cap * 0.25, .height = height }, paint(YELLOW, row.alpha));
    var x = left + pad;
    for (&parts) |*part| {
        canvas.text(.feed, part.words, x, row.top + (height - row.cap) * 0.5, paint(part.rgb, row.alpha));
        x += canvas.letters.widthOf(.feed, part.words) + pad;
    }
}

/// Armour colours, lightened to read as text on a dark plate.
fn fighterColor(slot: u8, table: ?*const teams.Teams) [3]f32 {
    assert(slot < vitals.HEALTH_TABLE_SIZE);
    if (table) |sides| return sideColor(sides.sides[slot]);
    return if (slot == vitals.HOST_INDEX) YELLOW else WHITE;
}

fn sideColor(side: teams.Side) [3]f32 {
    var rgb = peers.sideColor(side);
    for (&rgb) |*channel| {
        channel.* = 0.28 + 0.72 * channel.*;
        assert(channel.* <= 1);
    }
    return rgb;
}

const Score = struct { ours: u32, theirs: u32, our_name: []const u8, their_name: []const u8, our_rgb: [3]f32, their_rgb: [3]f32 };

/// Two sides, or the player against the best of the others.
fn scoreOf(state: *const match.MatchState, table: ?*const teams.Teams) Score {
    if (table) |sides| {
        const side = sides.sides[vitals.HOST_INDEX];
        const other: teams.Side = if (side == .west) .east else .west;
        return .{
            .ours = @min(sides.score(state, side), SCORE_MAX),
            .theirs = @min(sides.score(state, other), SCORE_MAX),
            .our_name = "US",
            .their_name = "THEM",
            .our_rgb = sideColor(side),
            .their_rgb = sideColor(other),
        };
    }
    var best: u32 = 0;
    for (state.frags, 0..) |frags, slot| {
        if (slot != vitals.HOST_INDEX) best = @max(best, frags);
    }
    return .{
        .ours = @min(state.frags[vitals.HOST_INDEX], SCORE_MAX),
        .theirs = @min(best, SCORE_MAX),
        .our_name = "YOU",
        .their_name = "BEST",
        .our_rgb = YELLOW,
        .their_rgb = WHITE,
    };
}

/// A plate at the top: both scores, the limit between them, and the
/// player's own count below.
fn appendScore(state: *const match.MatchState, canvas: *const Canvas, table: ?*const teams.Teams) void {
    const score = scoreOf(state, table);
    const unit = canvas.unit;
    const middle = canvas.width * 0.5;
    const top = 14 * unit;
    assert(middle > 210 * unit);
    hud.appendRect(canvas.frame, .{ .x = middle - 210 * unit, .y = top, .width = 420 * unit, .height = 82 * unit }, paint(.{ 0.02, 0.03, 0.04 }, 0.68));

    var buffer: [48]u8 = undefined;
    const digits_top = top + 11 * unit;
    const ours = print(&buffer, "{d}", .{score.ours});
    canvas.text(.score, ours, middle - 48 * unit - canvas.letters.widthOf(.score, ours), digits_top, paint(score.our_rgb, 1));
    canvas.text(.small, score.our_name, middle - 196 * unit, digits_top, paint(score.our_rgb, 1));
    const theirs = print(&buffer, "{d}", .{score.theirs});
    canvas.text(.score, theirs, middle + 48 * unit, digits_top, paint(score.their_rgb, 1));
    canvas.text(.small, score.their_name, middle + 196 * unit - canvas.letters.widthOf(.small, score.their_name), digits_top, paint(score.their_rgb, 1));

    canvas.centred(.small, print(&buffer, "TO {d}", .{@min(state.frag_limit, SCORE_MAX)}), middle, digits_top + 11 * unit, paint(DIM, 1));
    const kills = @min(state.frags[vitals.HOST_INDEX], SCORE_MAX);
    const deaths = @min(state.deaths[vitals.HOST_INDEX], SCORE_MAX);
    canvas.centred(.small, print(&buffer, "{d} KILL{s}     {d} DEATH{s}", .{
        kills, plural(kills), deaths, plural(deaths),
    }), middle, top + 58 * unit, paint(WHITE, 1));
}

fn appendWarmup(state: *const match.MatchState, canvas: *const Canvas, tick: u32) void {
    assert(state.phase == .warmup);
    const left_ticks = limits.MATCH_WARMUP_TICKS -| (tick -% state.phase_started_tick);
    const seconds = std.math.divCeil(u32, left_ticks, limits.SIM_HZ) catch unreachable; // the divisor is a constant
    var buffer: [48]u8 = undefined;
    const middle = canvas.width * 0.5;
    const plate = 240 * canvas.unit;
    hud.appendRect(canvas.frame, .{ .x = middle - plate, .y = 108 * canvas.unit, .width = plate * 2, .height = 76 * canvas.unit }, paint(.{ 0.02, 0.03, 0.04 }, 0.68));
    canvas.centred(.heading, print(&buffer, "WARMUP {d}", .{seconds}), middle, 118 * canvas.unit, paint(YELLOW, 1));
    canvas.centred(.small, "KILLS DO NOT COUNT YET", middle, 160 * canvas.unit, paint(WHITE, 1));
    assert(seconds <= limits.MATCH_WARMUP_TICKS);
}

fn appendResult(state: *const match.MatchState, canvas: *const Canvas, table: ?*const teams.Teams) void {
    assert(state.phase == .over);
    assert(state.leader_slot < vitals.HEALTH_TABLE_SIZE);
    const best: u8 = @intCast(state.leader_slot);
    const won = best == vitals.HOST_INDEX or teams.allied(table, best, vitals.HOST_INDEX);
    const middle = canvas.width * 0.5;
    const top = canvas.height * 0.24;
    hud.appendRect(canvas.frame, .{ .x = 0, .y = top, .width = canvas.width, .height = 210 * canvas.unit }, paint(.{ 0.02, 0.03, 0.04 }, 0.78));
    canvas.centred(.title, if (won) "VICTORY" else "DEFEAT", middle, top + 36 * canvas.unit, paint(if (won) YELLOW else RED, 1));
    var buffer: [48]u8 = undefined;
    const kills = @min(state.frags[best], SCORE_MAX);
    canvas.centred(.body, print(&buffer, "BEST PLAYER     {s}     {d} KILL{s}", .{
        nameOf(best), kills, plural(kills),
    }), middle, top + 156 * canvas.unit, paint(fighterColor(best, table), 1));
}

fn plural(count: u32) []const u8 {
    return if (count == 1) "" else "S";
}

fn print(buffer: *[48]u8, comptime format: []const u8, values: anytype) []const u8 {
    // Numbers stop at three digits and names at five letters, so the
    // longest message is far shorter than the buffer.
    const words = std.fmt.bufPrint(buffer, format, values) catch unreachable;
    assert(words.len > 0);
    return words;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

const Rig = struct {
    log: combat_log.CombatLog,
    combat: CombatHud,
    frame: hud.HudFrame,
    letters: glyphs.Letters,

    fn create() !*Rig {
        const rig = try testing.allocator.create(Rig);
        errdefer testing.allocator.destroy(rig);
        const pixels = try testing.allocator.alloc(u8, glyphs.ATLAS_BYTES);
        defer testing.allocator.free(pixels);
        try rig.letters.bake(pixels, 1080);
        rig.log.initInPlace();
        rig.combat.initInPlace();
        hud.initInPlace(&rig.frame);
        return rig;
    }

    fn view(self: *const Rig) View {
        return .{
            .now_ns = 1_000 * MS,
            .width_px = 1920,
            .height_px = 1080,
            .eye = math.Vec3.zero,
            .yaw = 0,
            .tick = 0,
            .match = null,
            .teams = null,
            .grenades = weapons.GRENADES_CARRIED,
            .letters = &self.letters,
        };
    }
};

const MS = std.time.ns_per_ms;

fn hitOn(victim: u8, attacker: u8, from: math.Vec3) combat_log.Hit {
    return .{ .from = from, .attacker = attacker, .victim = victim, .kind = .body, .killed = false };
}

test "hit direction: clockwise from ahead, and it follows the view" {
    // Looking along +X, the right-hand side is -Y.
    const eye = math.Vec3.init(2, 3, 1);
    const quarter = std.math.pi / 2.0;
    for ([_]struct { from: math.Vec3, yaw: f32, sine: f32, cosine: f32 }{
        .{ .from = math.Vec3.init(9, 3, 1), .yaw = 0, .sine = 0, .cosine = 1 }, // ahead
        .{ .from = math.Vec3.init(2, -4, 5), .yaw = 0, .sine = 1, .cosine = 0 }, // right
        .{ .from = math.Vec3.init(2, 8, 1), .yaw = 0, .sine = -1, .cosine = 0 }, // left
        .{ .from = math.Vec3.init(-5, 3, 1), .yaw = 0, .sine = 0, .cosine = -1 }, // behind
        // Turned left by a quarter: what was ahead is now on the right.
        .{ .from = math.Vec3.init(9, 3, 1), .yaw = quarter, .sine = 1, .cosine = 0 },
    }) |case| {
        const angle = screenAngle(eye, case.yaw, case.from);
        try testing.expectApproxEqAbs(case.sine, @sin(angle), 1e-5);
        try testing.expectApproxEqAbs(case.cosine, @cos(angle), 1e-5);
    }
}

test "only hits on the player point at an attacker, and a burst keeps one arc" {
    const rig = try Rig.create();
    defer testing.allocator.destroy(rig);
    const you: u8 = vitals.HOST_INDEX;
    try testing.expect(!rig.combat.observe(&rig.log, vitals.MAX_HP, 900 * MS));
    rig.log.push(hitOn(4, you, math.Vec3.init(1, 0, 0)));
    for (0..3) |_| rig.log.push(hitOn(you, 4, math.Vec3.init(0, -6, 0)));
    try testing.expect(rig.combat.observe(&rig.log, vitals.MAX_HP - 24, 1_000 * MS));

    append(&rig.combat, &rig.frame, &rig.view());
    var arcs: u32 = 0;
    for (hud.instanceBytes(&rig.frame)) |instance| {
        if (instance.shape.kind != .arc) continue;
        arcs += 1;
        try testing.expectApproxEqAbs(@as(f32, 1), @sin(instance.shape.angle), 1e-5);
    }
    try testing.expectEqual(1, arcs);

    // Healing is not being hurt.
    try testing.expect(!rig.combat.observe(&rig.log, vitals.MAX_HP, 1_100 * MS));
}

test "the kill feed credits the attacker, and names whoever killed the player" {
    const rig = try Rig.create();
    defer testing.allocator.destroy(rig);
    const you: u8 = vitals.HOST_INDEX;
    var kill = hitOn(7, you, math.Vec3.zero);
    kill.killed = true;
    kill.kind = .head;
    rig.log.push(kill);
    kill = hitOn(you, 2, math.Vec3.init(3, 0, 0));
    kill.killed = true;
    rig.log.push(kill);
    _ = rig.combat.observe(&rig.log, 0, 1_000 * MS);
    try testing.expectEqual(2, rig.combat.feed_count);
    try testing.expectEqual(2, rig.combat.feed[0].attacker);
    try testing.expectEqual(you, rig.combat.feed[0].victim);
    try testing.expectEqual(you, rig.combat.feed[1].attacker);
    try testing.expectEqual(2, rig.combat.killer);
}

test "everything at once fits the instances set aside for it" {
    const rig = try Rig.create();
    defer testing.allocator.destroy(rig);
    const you: u8 = vitals.HOST_INDEX;
    var sides: teams.Teams = undefined;
    sides.initInPlace(16, 16);
    for (0..ARCS) |index| {
        var hit = hitOn(you, @intCast(index), math.Vec3.init(1, 1, 0));
        hit.killed = true;
        rig.log.push(hit);
    }
    // The longest names, last so that they stay in the feed.
    for (0..FEED_ROWS) |_| {
        var kill = hitOn(8, 28, math.Vec3.zero);
        kill.killed = true;
        rig.log.push(kill);
    }
    _ = rig.combat.observe(&rig.log, vitals.MAX_HP, 900 * MS);
    _ = rig.combat.observe(&rig.log, 0, 1_000 * MS);
    var state: match.MatchState = undefined;
    state.initInPlace(999, 0);
    @memset(&state.frags, 9_999);
    @memset(&state.deaths, 9_999);
    state.leader_slot = 8;
    var view = rig.view();
    view.match = &state;
    view.teams = &sides;
    for ([_]match.MatchPhase{ .warmup, .live, .over }) |phase| {
        state.phase = phase;
        hud.initInPlace(&rig.frame);
        append(&rig.combat, &rig.frame, &view);
        try testing.expect(rig.frame.instance_count <= hud.HUD_COMBAT_INSTANCES);
    }
}
