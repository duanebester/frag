//! The first-person gun: a list of flat plates and rods, plus the two gloved
//! hands and the muzzle flash that every gun gets.
//!
//! The guns themselves are files, read by `guns/guns.zig`. This module says
//! what a gun is, whether one is fit to be shown, and turns it into a mesh
//! for `gfx/viewmodel.zig` to hold and move.
//!
//! Model space: the origin is on the bore line above the grip, +X points
//! down the barrel, +Y is left and +Z is up.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");
const plates = @import("plates.zig");
const snapshot = @import("../core/snapshot.zig");

/// Written to `normal.w`, where the shader uses it to look up `Fit.tints`.
pub const Material = enum(u8) { metal = 0, shell = 1, accent = 2, display = 3, flash = 4, steel = 5, glass = 6 };
const MATERIAL_COUNT = @typeInfo(Material).@"enum".field_names.len;

/// Written to `position.w`. The bolt slides back on each shot. Flash
/// pieces grow out of the muzzle and vanish within a few frames. The
/// magazine drops out during a reload, and the front hand brings a new one.
/// The suppressor is there only while the player has one on.
pub const Joint = enum(u8) { none = 0, bolt = 1, flash = 2, magazine = 3, hand = 4, suppressor = 5 };

pub const Piece = plates.Piece(Material, Joint);

/// Where the resting muzzle sits from the eye, along the view's own axes.
/// The one source for both the drawn rifle (`gfx/viewmodel.zig`) and the
/// start of every tracer (`sim/weapons.zig`). The shot itself is traced
/// from the eye, so these change what players see and not what they hit.
/// Without the sideways offset a tracer would run straight down the view
/// axis and show as a single point.
pub const MUZZLE_FORWARD_M: f32 = 0.80;
pub const MUZZLE_RIGHT_M: f32 = 0.13;
pub const MUZZLE_DOWN_M: f32 = 0.135;

/// The muzzle those three describe, in model space. A gun that ends somewhere
/// else moves the start of its owner's tracers there, on their screen only.
pub const MUZZLE: math.Vec3 = math.Vec3.init(0.58, 0, 0);

/// Where the resting gun's origin sits from the eye. The same for every gun,
/// so the hands stay put whatever they hold.
pub const HOLD: math.Vec3 = math.Vec3.init(MUZZLE_FORWARD_M, -MUZZLE_RIGHT_M, -MUZZLE_DOWN_M).sub(MUZZLE);

/// Width of the ammo display against its height. Room for two digits.
pub const DISPLAY_ASPECT: f32 = 1.32;

/// Linear colours, in the order of `Material`. A gun file may change all but
/// the display's and the flash's.
pub const TINTS: [MATERIAL_COUNT]math.Vec4 = .{
    math.Vec4.init(0.050, 0.056, 0.070, 0), // metal
    math.Vec4.init(0.78, 0.80, 0.83, 0), // shell
    math.Vec4.init(0.04, 0.24, 0.80, 0), // accent, the blue team's
    math.Vec4.init(0.010, 0.014, 0.020, 0), // display, behind the digits
    math.Vec4.init(1.00, 0.62, 0.18, 0), // flash
    math.Vec4.init(0.19, 0.235, 0.29, 0), // steel
    math.Vec4.init(0.020, 0.070, 0.130, 0), // glass
};

/// The accent of the red team.
pub const RED_ACCENT: math.Vec4 = math.Vec4.init(0.80, 0.04, 0.03, 0);

pub const Gun = struct {
    pieces: []const Piece,
    /// What it shoots like. The server decides what that means.
    kind: snapshot.WeaponKind = .rifle,
    /// What the settings panel calls it (`game/panel.zig`).
    title: []const u8,
    fit: Fit,
};

/// What aiming shows: the picture in a scope, without the gun, or the gun with
/// a red ring in its open window.
pub const Sight = enum { scope, holo };

/// What drawing and moving the gun needs to know about it.
pub const Fit = struct {
    /// Where the flash and the tracers start.
    muzzle: math.Vec3,
    /// Zooming brings this point to the eye.
    scope: math.Vec3,
    /// How many times larger the scope shows the world.
    zoom: f32 = 2,
    sight: Sight = .scope,
    /// Middle of the ammo display, which faces the shooter, and in `w` half
    /// its height. The shader lights the digits, so they cost no geometry.
    display: math.Vec4,
    /// The palm of the hand that holds the front.
    front_hand: math.Vec3 = FRONT_HAND,
    /// Underside of the magazine, where that hand holds a new one. A gun
    /// without a magazine is reloaded in front of its trigger guard.
    magazine: math.Vec3 = math.Vec3.init(0.12, 0, -0.10),
    tints: [MATERIAL_COUNT]math.Vec4 = TINTS,
};

/// The lowest end of the magazine among `pieces`, or null without one.
pub fn magazineFoot(pieces: []const Piece) ?math.Vec3 {
    assert(pieces.len > 0);
    assert(pieces.len <= limits.MAX_GUN_PIECES);
    var foot: ?math.Vec3 = null;
    for (pieces) |piece| {
        if (piece.joint != .magazine) continue;
        for ([_][3]f32{ piece.from, piece.to }) |end| {
            if (foot == null or end[2] < foot.?.z()) foot = vector(end);
        }
    }
    return foot;
}

// =============================================================================
// Checks
// =============================================================================

/// How far a gun may reach from its origin, against the muzzle's 0.58.
const REACH_BACK_M: f32 = 0.6;
const REACH_FRONT_M: f32 = 1.0;
const REACH_SIDE_M: f32 = 0.3;
/// Thinner than this flickers, and thicker than this is a wall.
const HALF_MIN_M: f32 = 0.0005;
const HALF_MAX_M: f32 = 0.2;
const LENGTH_MIN_M: f32 = 0.002;
/// Tangent of the angle around the crosshair to keep clear: 42 pixels on a
/// 1080-line screen, where the crosshair reaches 14.
const CLEAR_TANGENT: f32 = 0.06;

/// Whether `point` is close enough to the hands. False for NaN.
pub fn withinReach(point: math.Vec3) bool {
    const along = point.x() >= -REACH_BACK_M and point.x() <= REACH_FRONT_M;
    const beside = @abs(point.y()) <= REACH_SIDE_M and @abs(point.z()) <= REACH_SIDE_M;
    return along and beside;
}

/// What is wrong with a piece, or null. A piece without a fault bakes safely
/// and leaves the crosshair clear while the gun rests.
pub fn fault(piece: *const Piece) ?[]const u8 {
    assert(piece.joint != .flash);
    assert(piece.material != .display);
    const from = vector(piece.from);
    const to = vector(piece.to);
    if (!withinReach(from) or !withinReach(to)) return "is too far from the grip: X may be -0.6 to 1.0, Y and Z -0.3 to 0.3";
    for ([_]f32{ piece.from_half[0], piece.from_half[1], piece.to_half[0], piece.to_half[1] }) |half| {
        if (!(half >= HALF_MIN_M and half <= HALF_MAX_M)) return "has a half size outside 0.0005 to 0.2";
    }
    if (!(@abs(piece.roll) <= 2.0 * std.math.pi)) return "turns more than 360 degrees";
    const length = to.sub(from).length();
    if (length < LENGTH_MIN_M) return "is shorter than 0.002";
    if (@abs(to.y() - from.y()) >= plates.SIDEWAYS_MAX * length) return "runs straight sideways: run it along X or Z and make it wide instead";
    if (coversCrosshair(piece)) return "covers the crosshair";
    return null;
}

/// Whether a piece may come close to the middle of the screen. A box lies on
/// one side of a plane when its corners do, so it is clear if all of them are
/// beyond the same side of the clear square. That also holds for corners
/// behind the eye, where a projection would not.
fn coversCrosshair(piece: *const Piece) bool {
    var beyond: [4]bool = @splat(true);
    for (plates.boxVertices(piece.*)) |vertex| {
        const seen = vector(.{ vertex.position.x(), vertex.position.y(), vertex.position.z() }).add(HOLD);
        const margin = seen.x() * CLEAR_TANGENT;
        for (&beyond, [_]f32{ seen.y(), -seen.y(), seen.z(), -seen.z() }) |*side, reach| {
            side.* = side.* and reach >= margin;
        }
    }
    return std.mem.allEqual(bool, &beyond, false);
}

// =============================================================================
// Hands and flash
// =============================================================================

/// Where `front_hand` holds.
const FRONT_HAND: math.Vec3 = math.Vec3.init(0.27, 0, -0.058);

const back_hand = [_]Piece{
    // Right hand on the grip, its sleeve running back past the eye and
    // clear of the magazine.
    .{ .from = .{ -0.020, -0.004, -0.100 }, .to = .{ 0.022, -0.004, -0.045 }, .from_half = .{ 0.034, 0.030 }, .to_half = .{ 0.032, 0.028 } },
    .{ .from = .{ -0.28, -0.17, -0.25 }, .to = .{ -0.035, -0.016, -0.095 }, .from_half = .{ 0.055, 0.050 }, .to_half = .{ 0.032, 0.030 } },
};

/// Held under the handguard, and moved with `Fit.front_hand`.
const front_hand = [_]Piece{
    // Left hand under the handguard, with thumb and fingers up its side.
    .{ .from = .{ 0.215, 0.006, -0.076 }, .to = .{ 0.325, 0.004, -0.068 }, .from_half = .{ 0.022, 0.037 }, .to_half = .{ 0.018, 0.032 }, .joint = .hand },
    .{ .from = .{ 0.245, 0.040, -0.062 }, .to = .{ 0.262, 0.034, -0.020 }, .from_half = .{ 0.012, 0.009 }, .to_half = .{ 0.009, 0.006 }, .joint = .hand },
    .{ .from = .{ 0.272, 0.038, -0.060 }, .to = .{ 0.287, 0.033, -0.022 }, .from_half = .{ 0.011, 0.009 }, .to_half = .{ 0.008, 0.006 }, .joint = .hand },
    .{ .from = .{ 0.298, 0.036, -0.058 }, .to = .{ 0.311, 0.031, -0.024 }, .from_half = .{ 0.010, 0.008 }, .to_half = .{ 0.007, 0.005 }, .joint = .hand },
    // Its cuff, sleeve and forearm guard.
    .{ .from = .{ 0.170, 0.050, -0.116 }, .to = .{ 0.220, 0.024, -0.086 }, .from_half = .{ 0.034, 0.036 }, .to_half = .{ 0.028, 0.032 }, .material = .accent, .joint = .hand },
    .{ .from = .{ -0.10, 0.19, -0.286 }, .to = .{ 0.175, 0.048, -0.114 }, .from_half = .{ 0.046, 0.046 }, .to_half = .{ 0.029, 0.031 }, .joint = .hand },
    .{ .from = .{ -0.02, 0.150, -0.204 }, .to = .{ 0.140, 0.067, -0.104 }, .from_half = .{ 0.012, 0.030 }, .to_half = .{ 0.008, 0.022 }, .material = .shell, .joint = .hand },
};

/// How far a suppressor reaches past the muzzle. The flash and the tracers then
/// start at its end.
pub const SUPPRESSOR_M: f32 = 0.13;

/// The same one for every gun, screwed on over the muzzle: a dark tube with a
/// steel collar.
const suppressor =
    plates.rod(4, Piece{ .from = .{ -0.012, 0, 0 }, .to = .{ SUPPRESSOR_M, 0, 0 }, .from_half = @splat(0.018), .to_half = @splat(0.018), .joint = .suppressor }) ++
    plates.rod(4, Piece{ .from = .{ -0.018, 0, 0 }, .to = .{ 0.004, 0, 0 }, .from_half = @splat(0.0192), .to_half = @splat(0.0192), .material = .steel, .joint = .suppressor });

/// A star of thin spikes from the muzzle: solid geometry, so the flash needs
/// no blending and no pass of its own.
const flash_spikes = [_]Piece{
    flashSpike(.{ 0.20, 0, 0 }, 0.026),
    flashSpike(.{ 0.05, 0.085, 0.030 }, 0.013),
    flashSpike(.{ 0.05, -0.085, 0.030 }, 0.013),
    flashSpike(.{ 0.05, 0.045, -0.080 }, 0.012),
    flashSpike(.{ 0.05, -0.045, -0.080 }, 0.012),
    flashSpike(.{ 0.05, 0, 0.100 }, 0.013),
};

fn flashSpike(reach: [3]f32, half: f32) Piece {
    return .{ .from = .{ 0, 0, 0 }, .to = reach, .from_half = .{ half, half }, .to_half = .{ 0.001, 0.001 }, .material = .flash, .joint = .flash };
}

// =============================================================================
// Mesh
// =============================================================================

const PIECES_MAX = limits.MAX_GUN_PIECES + back_hand.len + front_hand.len + suppressor.len + flash_spikes.len + 1;

/// Room to build one gun: about 640 KB, so it goes on the heap.
pub const Workbench = struct {
    pieces: [PIECES_MAX]Piece,
    vertices: [PIECES_MAX * plates.PIECE_VERTS]mesh.Vertex,
    indices: [PIECES_MAX * plates.PIECE_INDICES]u32,
};

/// Build the mesh of `gun` with its hands and flash. The result points into
/// `bench`.
pub noinline fn build(bench: *Workbench, gun: *const Gun) plates.Mesh {
    assert(gun.pieces.len > 0);
    assert(gun.pieces.len <= limits.MAX_GUN_PIECES);
    var count: u32 = 0;
    count = append(bench, count, gun.pieces, math.Vec3.zero);
    count = append(bench, count, &back_hand, math.Vec3.zero);
    count = append(bench, count, &front_hand, gun.fit.front_hand.sub(FRONT_HAND));
    count = append(bench, count, &suppressor, gun.fit.muzzle);
    count = append(bench, count, &flash_spikes, gun.fit.muzzle);
    count = append(bench, count, &.{displayFace(&gun.fit)}, math.Vec3.zero);
    const vertices = bench.vertices[0 .. count * plates.PIECE_VERTS];
    const indices = bench.indices[0 .. count * plates.PIECE_INDICES];
    plates.bakeInto(bench.pieces[0..count], vertices, indices);
    return .{ .vertices = vertices, .indices = indices };
}

fn append(bench: *Workbench, count: u32, pieces: []const Piece, shift: math.Vec3) u32 {
    assert(count + pieces.len <= PIECES_MAX);
    assert(shift.isFinite());
    for (bench.pieces[count..][0..pieces.len], pieces) |*out, piece| {
        out.* = piece;
        for (&out.from, &out.to, [_]f32{ shift.x(), shift.y(), shift.z() }) |*from, *to, by| {
            from.* += by;
            to.* += by;
        }
    }
    return count + @as(u32, @intCast(pieces.len));
}

/// A thin plate whose back is the display.
fn displayFace(fit: *const Fit) Piece {
    const half = fit.display.w();
    assert(half > 0);
    assert(fit.display.xyz().isFinite());
    const at: [3]f32 = .{ fit.display.x(), fit.display.y(), fit.display.z() };
    const halves: [2]f32 = .{ half, half * DISPLAY_ASPECT };
    return .{ .from = at, .to = .{ at[0] + 0.0025, at[1], at[2] }, .from_half = halves, .to_half = halves, .material = .display };
}

fn vector(point: [3]f32) math.Vec3 {
    return math.Vec3.init(point[0], point[1], point[2]);
}

test "a gun part may be anywhere but in front of the crosshair" {
    // The eye looks along +X past the gun, up and to the left of it.
    const eye_line = HOLD.neg();
    const Case = struct { y: f32, z: f32, x: f32 = 0.4, half: f32 = 0.01, covers: bool };
    for ([_]Case{
        .{ .y = eye_line.y(), .z = eye_line.z(), .covers = true },
        .{ .y = eye_line.y(), .z = eye_line.z() - 0.045, .covers = true }, // 0.037 to clear at 0.62 m
        .{ .y = eye_line.y(), .z = eye_line.z() - 0.05, .covers = false },
        .{ .y = eye_line.y() - 0.06, .z = eye_line.z(), .covers = false },
        .{ .y = eye_line.y() + 0.06, .z = eye_line.z(), .covers = false },
        .{ .y = 0, .z = 0, .covers = false },
        // Corners on every side of the middle, though none is near it.
        .{ .y = eye_line.y(), .z = eye_line.z(), .half = 0.15, .covers = true },
    }) |case| {
        const piece: Piece = .{ .from = .{ case.x - 0.02, case.y, case.z }, .to = .{ case.x, case.y, case.z }, .from_half = @splat(case.half), .to_half = @splat(case.half) };
        const found = fault(&piece);
        try std.testing.expectEqual(case.covers, found != null);
        if (found) |reason| try std.testing.expectEqualStrings("covers the crosshair", reason);
    }
}
