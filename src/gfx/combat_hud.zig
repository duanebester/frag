//! Tells the player how the fight is going.
//!
//! In play that is one long bar for body and shield, a radar, and an arc
//! towards whoever hits them. Rounds are on the rifle itself. The score, the
//! players and the kill feed show only while the stats key is held.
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
const builtin = @import("builtin");

const combat_log = @import("../sim/combat_log.zig");
const glyphs = @import("glyphs.zig");
const hud = @import("hud.zig");
const match = @import("../game/match.zig");
const math = @import("../core/math.zig");
const limits = @import("../limits.zig");
const peers = @import("peers.zig");
const snapshot = @import("../core/snapshot.zig");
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
/// The clock shows by itself in the last minute. Before that it comes with
/// the stats.
const LAST_CALL_TICKS: u32 = 60 * limits.SIM_HZ;

const WHITE = [3]f32{ 0.92, 0.95, 1.0 };
const DIM = [3]f32{ 0.55, 0.60, 0.66 };
const YELLOW = [3]f32{ 1.0, 0.78, 0.18 };
/// Apart from the wheat and the red of the player's own wounds.
const ORANGE = [3]f32{ 1.0, 0.22, 0.01 };
const RED = [3]f32{ 1.0, 0.13, 0.08 };
const BONE = [3]f32{ 0.90, 0.91, 0.88 };
const PLATE = [3]f32{ 0.02, 0.03, 0.04 };
const FRIEND = [3]f32{ 0.02, 0.50, 0.12 };
const ENEMY = [3]f32{ 0.85, 0.03, 0.02 };

/// The bottom bar, in HUD units. Its middle is the middle of the screen.
const BAR_WIDTH: f32 = 720;
const BAR_HEIGHT: f32 = 10;
const BAR_BOTTOM: f32 = 40;

/// The scope's circle.
const SCOPE_RADIUS: f32 = 410;

/// One bar for each thing that others may break, in a row above the note.
const MARK_WIDTH: f32 = 40;
const MARK_HEIGHT: f32 = 8;
const MARK_STEP: f32 = 46;
/// The bar over the thing itself, as large from any distance.
const MARK_OVER_WIDTH: f32 = 84;
/// Longer than the pause between two blows, so it lasts as long as they do.
const MARK_NS: u64 = 2_500 * std.time.ns_per_ms;

/// The bar of the one big opponent.
const FOE_WIDTH: f32 = 360;

const RADAR_RADIUS: f32 = 84;
const RADAR_MARGIN: f32 = 30;
const RADAR_RANGE_M: f32 = 25;
/// Enemies show while they run or shoot, and this long afterwards. Standing
/// still hides them, so the radar warns without giving away every ambush.
const RADAR_LINGER_NS: u64 = 1_000 * std.time.ns_per_ms;
const RADAR_SPEED_M_S: f32 = 1.5;

/// Players listed per side.
const TABLE_ROWS: u32 = 8;
const TABLE_WIDTH: f32 = 430;
/// From the top of the table to the words above its columns.
const HEADER_AT: f32 = 14;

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
/// When a fighter last ran or shot, and their shot count then.
const Noise = struct { at_ns: u64, shots: u32 };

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
    /// Whether that was by a fall.
    fell: bool,
    noises: [vitals.HEALTH_TABLE_SIZE]Noise,

    pub fn initInPlace(self: *CombatHud) void {
        self.seen = 0;
        self.feed_count = 0;
        // A time of 0 has always faded out.
        for (&self.arcs) |*arc| arc.* = .{ .attacker = NOBODY, .from = math.Vec3.zero, .at_ns = 0 };
        self.hurt_ns = 0;
        self.health = 0;
        self.killer = NOBODY;
        self.fell = false;
        self.noises = @splat(.{ .at_ns = 0, .shots = 0 });
        assert(self.feed_count == 0);
    }

    /// Note who runs or shoots, for the radar.
    pub fn listen(self: *CombatHud, world: *const snapshot.WorldSnapshot, now_ns: u64) void {
        assert(now_ns > 0);
        assert(world.player_count <= limits.MAX_PLAYERS);
        // Entry 0 is the player at this machine.
        for (1..@max(world.player_count, 1)) |index| {
            const id = world.player_ids[index];
            if (id == snapshot.PLAYER_ID_NONE) continue;
            const player = &world.players[index];
            const noise = &self.noises[vitals.healthIndexForId(id)];
            // A respawn sets the count back to 0, which is no shot.
            const shot = player.shots_fired > noise.shots;
            noise.shots = player.shots_fired;
            if (shot or player.velocity.linear.length() > RADAR_SPEED_M_S) noise.at_ns = now_ns;
        }
    }

    /// Catch up with the fight. Returns whether the player was hurt since
    /// the last frame. That comes from their health and not from the log,
    /// because a network client only knows its health.
    pub fn observe(self: *CombatHud, log: *const combat_log.CombatLog, health: u16, now_ns: u64) bool {
        assert(now_ns > 0);
        assert(health <= vitals.MAX_HP);
        while (log.next(&self.seen)) |hit| {
            // A fall comes from nowhere.
            if (hit.victim == vitals.HOST_INDEX and hit.kind != .fall) self.pointAt(&hit, now_ns);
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
        if (hit.victim == vitals.HOST_INDEX) {
            self.killer = hit.attacker;
            self.fell = hit.kind == .fall;
        }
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

/// Something that the player has to protect.
pub const Mark = struct {
    /// Where its bar floats in the world.
    position: math.Vec3,
    /// What is left of it, from 1 down to 0 for broken.
    left: f32,
    /// Its last damage, 0 for never.
    hit_ns: u64,
};

/// One opponent who counts for more than the others.
pub const Foe = struct {
    name: []const u8,
    /// Its health, from 1 down to more than 0.
    left: f32,
};

pub const View = struct {
    now_ns: u64,
    width_px: f32,
    height_px: f32,
    /// Where the camera is and which way it looks this frame.
    eye: math.Vec3,
    yaw: f32,
    /// Null on a network client that has not heard from its server yet.
    match: ?*const match.MatchState,
    teams: ?*const teams.Teams,
    /// Left to throw. Null in a game without them.
    grenades: ?u8,
    /// Left in the rifle. Shown only with the scope, which hides the
    /// rifle's own display.
    rounds: u8,
    weapon: snapshot.WeaponKind,
    /// How much of the scope to show, 0 to 1.
    scope: f32,
    /// Null before the first tick.
    world: ?*const snapshot.WorldSnapshot,
    radar: bool,
    show_stats: bool,
    /// Something the player must know now, such as a lost server.
    notice: ?[]const u8,
    /// About changing sides.
    side_note: ?[]const u8,
    /// How far the game has got, or null. Only without teams.
    progress: ?[]const u8 = null,
    /// Why the round ended as it did, or null to name its best player.
    verdict: ?[]const u8 = null,
    /// In the order of their bars, from the left.
    marks: []const Mark = &.{},
    foe: ?Foe = null,
    /// From the world to the screen, for what floats in the world.
    view_proj: math.Mat4 = .identity,
    letters: *const glyphs.Letters,
    /// What a phone's camera and round corners take from each side.
    side_inset_px: f32 = 0,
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

    fn disc(self: *const Canvas, x: f32, y: f32, radius: f32, color: math.Vec4) void {
        assert(radius > 0);
        hud.appendShape(self.frame, .{ .x = x - radius, .y = y - radius, .width = radius * 2, .height = radius * 2 }, color, .{ .kind = .disc });
    }

    fn ring(self: *const Canvas, x: f32, y: f32, radius: f32, thickness: f32, color: math.Vec4) void {
        assert(thickness > 0);
        assert(thickness < radius);
        hud.appendShape(self.frame, .{ .x = x - radius, .y = y - radius, .width = radius * 2, .height = radius * 2 }, color, .{ .kind = .ring, .angle = thickness / radius });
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
    const canvas: Canvas = .{ .frame = frame, .letters = view.letters, .unit = limits.HUD_SCALE * view.height_px / 1080.0, .width = view.width_px, .height = view.height_px };
    // First, so that nothing else is darkened by it.
    if (view.scope > 0 and self.health > 0) appendScope(view, &canvas);
    appendHurt(self, &canvas, view);
    if (self.health > 0) {
        appendHealth(self.health, &canvas);
        if (view.grenades) |count| appendGrenades(count, &canvas);
        if (view.radar) if (view.world) |world| appendRadar(self, &canvas, view, world);
    } else if (self.killer != NOBODY and !(view.match != null and view.match.?.phase == .over)) {
        // The result covers its place.
        if (self.fell and self.killer == vitals.HOST_INDEX)
            canvas.centred(.heading, "YOU FELL", canvas.width * 0.5, canvas.height * 0.53, paint(WHITE, 1))
        else
            appendKiller(self.killer, &canvas, view.teams);
    }
    if (view.marks.len > 0) appendMarks(&canvas, view);
    if (view.show_stats) appendFeed(self, &canvas, view);
    if (view.notice) |words| appendNotice(words, &canvas);
    if (view.side_note) |words| appendSideNote(words, &canvas, view.scope > 0);
    const state = view.match orelse return;
    if (view.show_stats or state.phase == .over) {
        appendScore(state, &canvas, view.teams);
        if (view.world) |world| appendTable(state, &canvas, view, world);
    }
    switch (state.phase) {
        .live => if (!view.show_stats) {
            if (state.time_left_ticks < LAST_CALL_TICKS) appendLastCall(state, &canvas);
            if (view.foe) |*foe| appendFoe(foe, &canvas);
        },
        .over => appendResult(state, &canvas, view.teams, view.verdict),
    }
}

/// Above the crosshair, on a plate that keeps it readable against white.
fn appendNotice(words: []const u8, canvas: *const Canvas) void {
    assert(words.len > 0);
    const unit = canvas.unit;
    const width = canvas.letters.widthOf(.body, words) + 56 * unit;
    assert(width < canvas.width);
    const top = canvas.height * 0.24;
    hud.appendRect(canvas.frame, .{ .x = (canvas.width - width) * 0.5, .y = top, .width = width, .height = 58 * unit }, paint(PLATE, 0.78));
    canvas.centred(.body, words, canvas.width * 0.5, top + 17 * unit, paint(WHITE, 1));
}

fn noteTop(canvas: *const Canvas, scoped: bool) f32 {
    const top = canvas.height - (BAR_BOTTOM + @as(f32, if (scoped) 122 else 56)) * canvas.unit;
    assert(top > 0);
    return top;
}

/// How much is left of everything the player protects. Whatever is being
/// broken right now also has a bar in the world, or, out of view, an arc
/// around the crosshair that says where to turn.
fn appendMarks(canvas: *const Canvas, view: *const View) void {
    assert(view.marks.len > 0);
    assert(view.marks.len <= limits.MAX_HUD_MARKS);
    const unit = canvas.unit;
    const count: f32 = @floatFromInt(view.marks.len);
    const top = noteTop(canvas, view.scope > 0) - (MARK_HEIGHT + 8) * unit;
    var x = (canvas.width - (count * MARK_STEP - (MARK_STEP - MARK_WIDTH)) * unit) * 0.5;
    for (view.marks) |*mark| {
        const struck = fade(mark.hit_ns, view.now_ns, MARK_NS) > 0;
        appendMarkBar(canvas, .{ .x = x, .y = top, .width = MARK_WIDTH * unit, .height = MARK_HEIGHT * unit }, mark.left, struck);
        x += MARK_STEP * unit;
        if (!struck) continue;
        if (onScreen(canvas, &view.view_proj, mark.position)) |at| {
            const width = MARK_OVER_WIDTH * unit;
            appendMarkBar(canvas, .{ .x = at[0] - width * 0.5, .y = at[1], .width = width, .height = MARK_HEIGHT * unit }, mark.left, true);
        } else {
            // Outside the red arcs, so that both can show.
            const angle = screenAngle(view.eye, view.yaw, mark.position);
            appendArc(canvas, 240 * unit, angle, paint(PLATE, 0.6));
            appendArc(canvas, 236 * unit, angle, paint(ORANGE, 1));
        }
    }
}

/// A broken thing keeps a red bar, so that the losses can be counted.
fn appendMarkBar(canvas: *const Canvas, box: hud.Box, left: f32, struck: bool) void {
    assert(left >= 0);
    assert(left <= 1);
    const edge = 2 * canvas.unit;
    hud.appendRect(canvas.frame, .{ .x = box.x - edge, .y = box.y - edge, .width = box.width + 2 * edge, .height = box.height + 2 * edge }, paint(PLATE, 0.7));
    const broken = left == 0;
    const rgb = if (broken) RED else if (struck) ORANGE else BONE;
    hud.appendRect(canvas.frame, .{ .x = box.x, .y = box.y, .width = if (broken) box.width else box.width * left, .height = box.height }, paint(rgb, if (broken) 0.8 else 1));
}

/// The pixel where a point of the world shows, or null if it is out of view.
fn onScreen(canvas: *const Canvas, view_proj: *const math.Mat4, point: math.Vec3) ?[2]f32 {
    assert(point.isFinite());
    const clip = view_proj.mulVec4(math.Vec4.fromVec3(point, 1));
    // The bar has to fit as well.
    const most = 0.94 * clip.w();
    if (clip.w() <= 0 or @abs(clip.x()) > most or @abs(clip.y()) > most) return null;
    return .{ (clip.x() / clip.w() + 1) * 0.5 * canvas.width, (1 - clip.y() / clip.w()) * 0.5 * canvas.height };
}

/// Small, just above the health bar, clear of the score table. The scope has
/// the round count there, so the note goes above that.
fn appendSideNote(words: []const u8, canvas: *const Canvas, scoped: bool) void {
    assert(words.len > 0);
    const unit = canvas.unit;
    const width = canvas.letters.widthOf(.small, words) + 32 * unit;
    assert(width < canvas.width);
    const top = noteTop(canvas, scoped);
    hud.appendRect(canvas.frame, .{ .x = (canvas.width - width) * 0.5, .y = top, .width = width, .height = 38 * unit }, paint(PLATE, 0.78));
    canvas.centred(.small, words, canvas.width * 0.5, top + 11 * unit, paint(WHITE, 1));
}

/// The view through the scope: a clear circle in a darkened screen, which
/// still shows somebody coming from the side, and the rounds left below it.
fn appendScope(view: *const View, canvas: *const Canvas) void {
    const share = view.scope;
    assert(share > 0);
    assert(share <= 1);
    const unit = canvas.unit;
    const middle = canvas.width * 0.5;
    // It already fills the height of any screen.
    const radius = SCOPE_RADIUS * unit / limits.HUD_SCALE;
    hud.appendShape(
        canvas.frame,
        .{ .x = 0, .y = 0, .width = canvas.width, .height = canvas.height },
        paint(PLATE, 0.62 * share),
        .{ .kind = .scope, .angle = radius / (canvas.height * 0.5) },
    );
    canvas.ring(middle, canvas.height * 0.5, radius + 2 * unit, 4 * unit, paint(PLATE, 0.9 * share));
    var buffer: [48]u8 = undefined;
    const rgb = if (view.rounds > weapons.specOf(view.weapon).low_rounds) WHITE else RED;
    canvas.centred(.body, print(&buffer, "{d}", .{view.rounds}), middle, canvas.height * 0.5 + radius + 22 * unit, paint(rgb, share));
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
        appendArc(canvas, radius, screenAngle(view.eye, view.yaw, arc.from), paint(RED, 0.95 * strength));
    }
}

/// Part of a circle around the crosshair, on the side that `angle` says.
fn appendArc(canvas: *const Canvas, radius: f32, angle: f32, color: math.Vec4) void {
    assert(radius > 0);
    assert(std.math.isFinite(angle));
    hud.appendShape(canvas.frame, .{
        .x = canvas.width * 0.5 - radius,
        .y = canvas.height * 0.5 - radius,
        .width = radius * 2,
        .height = radius * 2,
    }, color, .{ .kind = .arc, .angle = angle });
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

/// One off-white bar that empties from the right, the shield first. A notch
/// marks where the shield ends and the body begins. What is left turns red
/// once nothing covers the body.
fn appendHealth(health: u16, canvas: *const Canvas) void {
    assert(health > 0);
    assert(health <= vitals.MAX_HP);
    const unit = canvas.unit;
    const width = BAR_WIDTH * unit;
    const height = BAR_HEIGHT * unit;
    const left = (canvas.width - width) * 0.5;
    const top = canvas.height - BAR_BOTTOM * unit;
    assert(left > 0);
    // The dark edge keeps a white bar visible on a white roof.
    const edge = 2 * unit;
    hud.appendRect(canvas.frame, .{ .x = left - edge, .y = top - edge, .width = width + 2 * edge, .height = height + 2 * edge }, paint(PLATE, 0.55));
    const share = @as(f32, @floatFromInt(health)) / vitals.MAX_HP;
    const rgb = if (health > vitals.BODY_HP) BONE else RED;
    hud.appendRect(canvas.frame, .{ .x = left, .y = top, .width = width * share, .height = height }, paint(rgb, 1));
    const notch = left + width * vitals.BODY_HP / vitals.MAX_HP;
    hud.appendRect(canvas.frame, .{ .x = notch - unit, .y = top, .width = 2 * unit, .height = height }, paint(PLATE, 1));
}

/// A dot for each grenade left, at the right end of the bar.
fn appendGrenades(count: u8, canvas: *const Canvas) void {
    assert(count <= weapons.GRENADES_CARRIED);
    const radius = 6 * canvas.unit;
    const y = canvas.height - (BAR_BOTTOM - BAR_HEIGHT * 0.5) * canvas.unit;
    assert(y > 0);
    for (0..weapons.GRENADES_CARRIED) |index| {
        const x = canvas.width * 0.5 + (BAR_WIDTH * 0.5 + 18 + 19 * @as(f32, @floatFromInt(index))) * canvas.unit;
        canvas.disc(x, y, radius + 2 * canvas.unit, paint(PLATE, 0.55));
        if (index < count) canvas.disc(x, y, radius, paint(BONE, 1));
    }
}

/// A white dial in the bottom left corner, or on a phone in the top left one,
/// where no thumb covers it. The player is in the middle and ahead is up.
fn appendRadar(self: *const CombatHud, canvas: *const Canvas, view: *const View, world: *const snapshot.WorldSnapshot) void {
    assert(world.player_count <= limits.MAX_PLAYERS);
    const unit = canvas.unit;
    const radius = RADAR_RADIUS * unit;
    const x = view.side_inset_px + RADAR_MARGIN * unit + radius;
    const edge = RADAR_MARGIN * unit + radius;
    const y = if (builtin.target.os.tag == .ios) edge else canvas.height - edge;
    assert(y > radius);
    canvas.disc(x, y, radius + 2 * unit, paint(PLATE, 0.45));
    canvas.disc(x, y, radius, paint(BONE, 0.88));
    canvas.ring(x, y, radius * 0.5, 1.5 * unit, paint(PLATE, 0.22));
    canvas.disc(x, y, 4 * unit, paint(PLATE, 0.9));
    for (1..@max(world.player_count, 1)) |index| {
        const id = world.player_ids[index];
        const player = &world.players[index];
        if (id == snapshot.PLAYER_ID_NONE or player.health == 0) continue;
        const slot = vitals.healthIndexForId(id);
        const friend = teams.allied(view.teams, slot, vitals.HOST_INDEX);
        const strength = if (friend) 1 else fade(self.noises[slot].at_ns, view.now_ns, RADAR_LINGER_NS);
        const way = player.transform.position.sub(view.eye);
        const flat = @sqrt(way.x() * way.x() + way.y() * way.y());
        if (strength == 0 or flat >= RADAR_RANGE_M) continue;
        const angle = screenAngle(view.eye, view.yaw, player.transform.position);
        // Dots stay whole at the rim.
        const reach = flat / RADAR_RANGE_M * (radius - 7 * unit);
        canvas.disc(x + @sin(angle) * reach, y - @cos(angle) * reach, 6 * unit, paint(if (friend) FRIEND else ENEMY, strength));
    }
}

fn appendKiller(killer: u8, canvas: *const Canvas, table: ?*const teams.Teams) void {
    const words = "KILLED BY ";
    // Only a grenade can do that, or a fall, which has words of its own.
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
        appendKill(kill, canvas, view.teams, .{ .top = top, .right = canvas.width - view.side_inset_px, .cap = cap, .alpha = alpha });
        top += row_step;
    }
    assert(top < canvas.height);
}

fn appendKill(kill: *const Kill, canvas: *const Canvas, table: ?*const teams.Teams, row: struct { top: f32, right: f32, cap: f32, alpha: f32 }) void {
    assert(row.cap > 0);
    assert(row.alpha > 0);
    const symbol: []const u8 = switch (kill.kind) {
        .body => ">",
        .head => &.{glyphs.HEADSHOT},
        .melee => &.{glyphs.FIST},
        .grenade => &.{glyphs.GRENADE},
        .fall => "FELL",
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
    const left = row.right - 20 * canvas.unit - width;
    assert(left > 0);
    hud.appendRect(canvas.frame, .{ .x = left, .y = row.top, .width = width, .height = height }, paint(PLATE, 0.85 * row.alpha));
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

/// A plate at the top: both scores, and the limit between them.
fn appendScore(state: *const match.MatchState, canvas: *const Canvas, table: ?*const teams.Teams) void {
    const score = scoreOf(state, table);
    const unit = canvas.unit;
    const middle = canvas.width * 0.5;
    const top = 14 * unit;
    assert(middle > 210 * unit);
    hud.appendRect(canvas.frame, .{ .x = middle - 210 * unit, .y = top, .width = 420 * unit, .height = 58 * unit }, paint(PLATE, 0.68));

    var buffer: [48]u8 = undefined;
    const digits_top = top + 11 * unit;
    const ours = print(&buffer, "{d}", .{score.ours});
    canvas.text(.score, ours, middle - 48 * unit - canvas.letters.widthOf(.score, ours), digits_top, paint(score.our_rgb, 1));
    canvas.text(.small, score.our_name, middle - 196 * unit, digits_top, paint(score.our_rgb, 1));
    const theirs = print(&buffer, "{d}", .{score.theirs});
    canvas.text(.score, theirs, middle + 48 * unit, digits_top, paint(score.their_rgb, 1));
    canvas.text(.small, score.their_name, middle + 196 * unit - canvas.letters.widthOf(.small, score.their_name), digits_top, paint(score.their_rgb, 1));

    canvas.centred(.small, clockWords(state, &buffer), middle, top + 13 * unit, paint(WHITE, 1));
    if (state.frag_limit != match.NO_FRAG_LIMIT) canvas.centred(.small, print(&buffer, "TO {d}", .{@min(state.frag_limit, SCORE_MAX)}), middle, top + 35 * unit, paint(DIM, 1));
}

/// Time left as minutes and seconds. It reads 0:00 only when time is up.
fn clockWords(state: *const match.MatchState, buffer: *[48]u8) []const u8 {
    comptime assert(limits.SIM_HZ > 0);
    // A server decides this number, so it is bounded and not asserted.
    const seconds = @min(std.math.divCeil(u32, state.time_left_ticks, limits.SIM_HZ) catch unreachable, 99 * 60 + 59);
    return print(buffer, "{d}:{d:0>2}", .{ seconds / 60, seconds % 60 });
}

/// The last minute at the top of the screen, and then what a tie means.
fn appendLastCall(state: *const match.MatchState, canvas: *const Canvas) void {
    assert(state.phase == .live);
    assert(state.time_left_ticks < LAST_CALL_TICKS);
    const unit = canvas.unit;
    var buffer: [48]u8 = undefined;
    const words = if (state.time_left_ticks == 0) "TIED. THE NEXT KILL WINS" else clockWords(state, &buffer);
    const width = canvas.letters.widthOf(.body, words) + 40 * unit;
    hud.appendRect(canvas.frame, .{ .x = (canvas.width - width) * 0.5, .y = 14 * unit, .width = width, .height = 44 * unit }, paint(PLATE, 0.68));
    canvas.centred(.body, words, canvas.width * 0.5, 14 * unit + 11 * unit, paint(if (state.time_left_ticks == 0) YELLOW else WHITE, 1));
}

/// Its name and health at the top of the screen, below the last call.
fn appendFoe(foe: *const Foe, canvas: *const Canvas) void {
    assert(foe.name.len > 0);
    assert(foe.left > 0);
    assert(foe.left <= 1);
    const unit = canvas.unit;
    const width = FOE_WIDTH * unit;
    const left = (canvas.width - width) * 0.5;
    const top = 68 * unit;
    hud.appendRect(canvas.frame, .{ .x = left - 12 * unit, .y = top, .width = width + 24 * unit, .height = 50 * unit }, paint(PLATE, 0.68));
    canvas.centred(.small, foe.name, canvas.width * 0.5, top + 9 * unit, paint(WHITE, 1));
    hud.appendRect(canvas.frame, .{ .x = left, .y = top + 31 * unit, .width = width, .height = 10 * unit }, paint(PLATE, 0.8));
    hud.appendRect(canvas.frame, .{ .x = left, .y = top + 31 * unit, .width = width * foe.left, .height = 10 * unit }, paint(RED, 1));
}

/// Everyone's kills and deaths: a column per team, or one for all.
fn appendTable(state: *const match.MatchState, canvas: *const Canvas, view: *const View, world: *const snapshot.WorldSnapshot) void {
    const table = view.teams;
    assert(world.player_count <= limits.MAX_PLAYERS);
    const middle = canvas.width * 0.5;
    // Below the result, or below the score.
    const top = if (state.phase == .over) canvas.height * 0.24 + 226 * canvas.unit else 84 * canvas.unit;
    const width = TABLE_WIDTH * canvas.unit;
    assert(middle > width);
    var roster: Roster = .{};
    if (table) |sides| {
        const side = sides.sides[vitals.HOST_INDEX];
        const other: teams.Side = if (side == .west) .east else .west;
        roster.gather(state, sides, side, world);
        appendColumn(state, canvas, table, &roster, middle - width - 6 * canvas.unit, top);
        roster.gather(state, sides, other, world);
        appendColumn(state, canvas, table, &roster, middle + 6 * canvas.unit, top);
    } else {
        roster.gather(state, null, .west, world);
        appendColumn(state, canvas, table, &roster, middle - width * 0.5, top);
        // Left of the names of the columns.
        if (view.progress) |words| canvas.text(.small, words, middle - width * 0.5 + 20 * canvas.unit, top + HEADER_AT * canvas.unit, paint(WHITE, 1));
    }
}

/// The best fighters of one side, most kills first.
const Roster = struct {
    slots: [TABLE_ROWS]u8 = undefined,
    count: u32 = 0,

    /// `side` counts only with teams.
    fn gather(self: *Roster, state: *const match.MatchState, table: ?*const teams.Teams, side: teams.Side, world: *const snapshot.WorldSnapshot) void {
        assert(world.player_count <= limits.MAX_PLAYERS);
        self.count = 0;
        for (1..@max(world.player_count, 1)) |index| {
            const id = world.player_ids[index];
            if (id == snapshot.PLAYER_ID_NONE) continue;
            const slot: u8 = @intCast(vitals.healthIndexForId(id));
            if (table) |sides| if (sides.sides[slot] != side) continue;
            self.insert(state, slot);
        }
        // Last, so that nobody can push the player off a full table.
        if (table == null or table.?.sides[vitals.HOST_INDEX] == side) self.insert(state, vitals.HOST_INDEX);
        assert(self.count <= TABLE_ROWS);
    }

    fn insert(self: *Roster, state: *const match.MatchState, slot: u8) void {
        assert(slot < vitals.HEALTH_TABLE_SIZE);
        var place = self.count;
        while (place > 0 and ahead(state, slot, self.slots[place - 1])) place -= 1;
        // The player always has a row, if only the last.
        if (slot == vitals.HOST_INDEX) place = @min(place, TABLE_ROWS - 1);
        if (place == TABLE_ROWS) return;
        const last: u32 = @min(self.count, TABLE_ROWS - 1);
        var move = last;
        while (move > place) : (move -= 1) self.slots[move] = self.slots[move - 1];
        self.slots[place] = slot;
        self.count = last + 1;
    }

    fn ahead(state: *const match.MatchState, slot: u8, other: u8) bool {
        assert(slot != other);
        if (state.frags[slot] != state.frags[other]) return state.frags[slot] > state.frags[other];
        return state.deaths[slot] < state.deaths[other];
    }
};

fn appendColumn(state: *const match.MatchState, canvas: *const Canvas, table: ?*const teams.Teams, roster: *const Roster, left: f32, top: f32) void {
    assert(roster.count <= TABLE_ROWS);
    assert(left > 0);
    const unit = canvas.unit;
    const row = 38 * unit;
    const kills_right = left + (TABLE_WIDTH - 130) * unit;
    const deaths_right = left + (TABLE_WIDTH - 20) * unit;
    hud.appendRect(canvas.frame, .{ .x = left, .y = top, .width = TABLE_WIDTH * unit, .height = 48 * unit + row * @as(f32, @floatFromInt(roster.count)) }, paint(PLATE, 0.78));
    for ([_][]const u8{ "KILLS", "DEATHS" }, [_]f32{ kills_right, deaths_right }) |label, right| {
        canvas.text(.small, label, right - canvas.letters.widthOf(.small, label), top + HEADER_AT * unit, paint(DIM, 1));
    }
    var buffer: [48]u8 = undefined;
    var y = top + 44 * unit;
    for (roster.slots[0..roster.count]) |slot| {
        if (slot == vitals.HOST_INDEX) hud.appendRect(canvas.frame, .{ .x = left, .y = y - 8 * unit, .width = 4 * unit, .height = row }, paint(YELLOW, 1));
        canvas.text(.body, nameOf(slot), left + 20 * unit, y, paint(fighterColor(slot, table), 1));
        for ([_]u32{ state.frags[slot], state.deaths[slot] }, [_]f32{ kills_right, deaths_right }) |value, right| {
            const digits = print(&buffer, "{d}", .{@min(value, SCORE_MAX)});
            canvas.text(.body, digits, right - canvas.letters.widthOf(.body, digits), y, paint(WHITE, 1));
        }
        y += row;
    }
}

fn appendResult(state: *const match.MatchState, canvas: *const Canvas, table: ?*const teams.Teams, verdict: ?[]const u8) void {
    assert(state.phase == .over);
    assert(state.leader_slot < vitals.HEALTH_TABLE_SIZE);
    const best: u8 = @intCast(state.leader_slot);
    const won = best == vitals.HOST_INDEX or teams.allied(table, best, vitals.HOST_INDEX);
    const middle = canvas.width * 0.5;
    const top = canvas.height * 0.24;
    hud.appendRect(canvas.frame, .{ .x = 0, .y = top, .width = canvas.width, .height = 210 * canvas.unit }, paint(PLATE, 0.78));
    canvas.centred(.title, if (won) "VICTORY" else "DEFEAT", middle, top + 36 * canvas.unit, paint(if (won) YELLOW else RED, 1));
    if (verdict) |words| return canvas.centred(.body, words, middle, top + 156 * canvas.unit, paint(WHITE, 1));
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
const cameras = @import("camera.zig");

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
            .match = null,
            .teams = null,
            .grenades = weapons.GRENADES_CARRIED,
            .rounds = weapons.MAGAZINE_ROUNDS,
            .weapon = .rifle,
            .scope = 0,
            .world = null,
            .radar = true,
            .show_stats = false,
            .notice = null,
            .side_note = null,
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
    sides.initInPlace(.{ .first_slot = 0, .enemies = 16, .teammates = 16 });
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
    const world = try crowd();
    defer testing.allocator.destroy(world);
    var view = rig.view();
    view.match = &state;
    view.teams = &sides;
    view.world = world;
    view.show_stats = true;
    view.scope = 1;
    view.side_note = "WRECKED 5 OF 5     8 HOGS LEFT     SUPPRESSOR WORN OUT";
    view.marks = &@as([limits.MAX_HUD_MARKS]Mark, @splat(.{ .position = math.Vec3.init(5, 0, 0), .left = 0.5, .hit_ns = 990 * MS }));
    for ([_]match.MatchPhase{ .live, .over }) |phase| {
        state.phase = phase;
        // Dead shows the killer, alive the radar with everyone on it.
        for ([_]u16{ 0, vitals.MAX_HP }) |health| {
            rig.combat.health = health;
            hud.initInPlace(&rig.frame);
            append(&rig.combat, &rig.frame, &view);
            try testing.expect(rig.frame.instance_count <= hud.HUD_COMBAT_INSTANCES);
        }
    }
}

test "marks: each keeps its bar, and what is being broken shows where it is" {
    // The camera is a matrix that looks along +X. One thing is struck in view,
    // one behind, one was struck long ago and one is broken.
    const rig = try Rig.create();
    defer testing.allocator.destroy(rig);
    rig.combat.health = vitals.MAX_HP;
    const camera = cameras.Camera.init(math.Vec3.zero, math.Vec3.x_axis, math.Vec3.z_axis, 1.3, 0.05, 400);
    var view = rig.view();
    view.radar = false;
    view.view_proj = camera.viewProj(1920.0 / 1080.0);
    view.now_ns = 60_000 * MS;
    const now = view.now_ns;
    view.marks = &.{
        .{ .position = math.Vec3.init(30, 5, 0), .left = 0.75, .hit_ns = now - 100 * MS },
        .{ .position = math.Vec3.init(-30, 0, 0), .left = 0.5, .hit_ns = now - 100 * MS },
        .{ .position = math.Vec3.init(20, 0, 0), .left = 0.25, .hit_ns = now - MARK_NS },
        .{ .position = math.Vec3.init(20, 0, 0), .left = 0, .hit_ns = now - MARK_NS },
    };
    append(&rig.combat, &rig.frame, &view);
    var struck: u32 = 0;
    var broken: u32 = 0;
    var arcs: u32 = 0;
    for (hud.instanceBytes(&rig.frame)) |instance| {
        const width = instance.rect.z();
        if (instance.shape.kind == .arc) {
            arcs += 1;
            // Behind is down.
            try testing.expectApproxEqAbs(@as(f32, -1), @cos(instance.shape.angle), 1e-5);
        }
        if (instance.shape.kind != .solid) continue;
        if (instance.color.y() == ORANGE[1]) {
            struck += 1;
            // Over the first one, which is left of the middle.
            if (width > MARK_WIDTH) try testing.expect(instance.rect.x() + width < 960);
            if (width > MARK_WIDTH) try testing.expectApproxEqAbs(0.75 * MARK_OVER_WIDTH * limits.HUD_SCALE, width, 1e-2);
        }
        if (instance.color.y() == RED[1] * 0.8) {
            broken += 1;
            try testing.expectApproxEqAbs(MARK_WIDTH * limits.HUD_SCALE, width, 1e-2);
        }
    }
    try testing.expectEqual(3, struck);
    try testing.expectEqual(1, broken);
    // With its dark edge.
    try testing.expectEqual(2, arcs);
}

/// A full server with everyone running, a metre away.
fn crowd() !*snapshot.WorldSnapshot {
    const world = try testing.allocator.create(snapshot.WorldSnapshot);
    world.* = std.mem.zeroes(snapshot.WorldSnapshot);
    world.player_count = limits.MAX_PLAYERS;
    for (&world.players, 0..) |*player, index| {
        player.health = vitals.MAX_HP;
        player.velocity.linear = math.Vec3.init(5, 0, 0);
        player.transform.position = math.Vec3.init(1, 0, 0);
        world.player_ids[index] = if (index == 0) snapshot.PLAYER_ID_HOST else @intCast(index - 1);
    }
    return world;
}

/// Centres of the radar's dots of one colour, from the middle of the dial.
fn dots(frame: *const hud.HudFrame, rgb: [3]f32, out: *[4][2]f32) u32 {
    var count: u32 = 0;
    for (hud.instanceBytes(frame)) |instance| {
        if (instance.shape.kind != .disc) continue;
        const shade = paint(rgb, 1);
        if (instance.color.x() != shade.x() or instance.color.y() != shade.y()) continue;
        const middle = instance.rect.z() * 0.5;
        out[count] = .{ instance.rect.x() + middle - (RADAR_MARGIN + RADAR_RADIUS), instance.rect.y() + middle - (1080 - RADAR_MARGIN - RADAR_RADIUS) };
        count += 1;
    }
    return count;
}

test "radar: friends green and always there, enemies red and only when they run or shoot" {
    const rig = try Rig.create();
    defer testing.allocator.destroy(rig);
    const world = try crowd();
    defer testing.allocator.destroy(world);
    // Slot 0 is an enemy and slot 1 a teammate.
    var sides: teams.Teams = undefined;
    sides.initInPlace(.{ .first_slot = 0, .enemies = 1, .teammates = 1 });
    world.player_count = 3;
    world.players[1].transform.position = math.Vec3.init(10, 0, 0); // ahead
    world.players[2].transform.position = math.Vec3.init(0, -10, 0); // right
    for (world.players[1..3]) |*player| player.velocity.linear = math.Vec3.zero;
    rig.combat.health = vitals.MAX_HP;
    var view = rig.view();
    view.world = world;
    view.teams = &sides;

    var found: [4][2]f32 = undefined;
    rig.combat.listen(world, view.now_ns);
    append(&rig.combat, &rig.frame, &view);
    try testing.expectEqual(0, dots(&rig.frame, ENEMY, &found));
    try testing.expectEqual(1, dots(&rig.frame, FRIEND, &found));
    try testing.expect(found[0][0] > 20);
    try testing.expectApproxEqAbs(0, found[0][1], 1e-2);

    // A game may have no radar.
    view.radar = false;
    hud.initInPlace(&rig.frame);
    append(&rig.combat, &rig.frame, &view);
    try testing.expectEqual(0, dots(&rig.frame, FRIEND, &found));
    view.radar = true;

    world.players[1].shots_fired = 1;
    rig.combat.listen(world, view.now_ns);
    hud.initInPlace(&rig.frame);
    append(&rig.combat, &rig.frame, &view);
    try testing.expectEqual(1, dots(&rig.frame, ENEMY, &found));
    try testing.expectApproxEqAbs(0, found[0][0], 1e-2);
    try testing.expect(found[0][1] < -20);

    // Gone once quiet for a while, dead, or out of range.
    world.players[1].transform.position = math.Vec3.init(RADAR_RANGE_M + 1, 0, 0);
    world.players[2].health = 0;
    hud.initInPlace(&rig.frame);
    append(&rig.combat, &rig.frame, &view);
    try testing.expectEqual(0, dots(&rig.frame, ENEMY, &found) + dots(&rig.frame, FRIEND, &found));
    world.players[1].transform.position = math.Vec3.init(5, 0, 0);
    view.now_ns += RADAR_LINGER_NS;
    hud.initInPlace(&rig.frame);
    append(&rig.combat, &rig.frame, &view);
    try testing.expectEqual(0, dots(&rig.frame, ENEMY, &found));
}

test "the table lists the best first and always the player" {
    const world = try crowd();
    defer testing.allocator.destroy(world);
    var state: match.MatchState = undefined;
    state.initInPlace(50, 0);
    // Everyone beats the player, and slot 20 beats everyone.
    for (state.frags[0..vitals.HOST_INDEX], 0..) |*frags, slot| frags.* = @intCast(if (slot == 20) 40 else 1 + slot % 7);
    var roster: Roster = .{};
    roster.gather(&state, null, .west, world);
    try testing.expectEqual(TABLE_ROWS, roster.count);
    try testing.expectEqual(20, roster.slots[0]);
    for (roster.slots[1 .. TABLE_ROWS - 1]) |slot| try testing.expect(state.frags[slot] >= 6);
    try testing.expectEqual(vitals.HOST_INDEX, roster.slots[TABLE_ROWS - 1]);
}
