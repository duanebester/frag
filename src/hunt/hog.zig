//! The hog: the plates it is drawn from and the volumes that bullets test.
//!
//! It takes a player's slot, so its position is a player's: the centre of a
//! standing capsule, `figure.PLAYER_HEIGHT / 2` above the ground. Everything
//! here is measured from the ground instead, because a hog is about 1 m tall
//! and that is easier to picture; `bake` shifts the mesh down.
//!
//! Model space: +X is forward, +Y is left, +Z is up.
//!
//! A runner fits in two upright cylinders. A hog is long and low, so it gets
//! a row of them along its back. They turn with it, and need no new ray test.

const std = @import("std");
const assert = std.debug.assert;

const figure = @import("../geom/figure.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const plates = @import("../geom/plates.zig");

/// Joints that `peers.metal` turns things about, as x and height.
pub const FRONT_HIP: [2]f32 = .{ 0.24, 0.52 };
pub const REAR_HIP: [2]f32 = .{ -0.52, 0.52 };
pub const KNEE_Z: f32 = 0.30;
pub const NECK: [2]f32 = .{ 0.46, 0.68 };
/// Where the left tusk leaves the jaw.
pub const JAW: [3]f32 = .{ 0.80, 0.06, 0.45 };

/// How far the head turns down to graze, in radians.
pub const DIP_MAX: f32 = 0.55;

/// Written to `normal.w`. They start after the runner's three, which is how
/// `peers.metal` tells the two apart and knows their colors. `plates.Piece`
/// wants a zero to start from, which no plate keeps.
const Material = enum(u8) { unpainted = 0, hide = 3, bristle = 4, snout = 5, tusk = 6, eye = 7, hoof = 8 };

/// Written to `position.w`, after the runner's. Each leg has a thigh and,
/// one higher, what hangs from the knee.
const Joint = enum(i8) {
    none = 0,
    front_left = 3,
    front_left_shin = 4,
    front_right = 5,
    front_right_shin = 6,
    rear_left = 7,
    rear_left_shin = 8,
    rear_right = 9,
    rear_right_shin = 10,
    head = 11,
};

const Piece = plates.Piece(Material, Joint);

fn part(from: [3]f32, to: [3]f32, from_half: [2]f32, to_half: [2]f32, material: Material, joint: Joint) Piece {
    return .{ .from = from, .to = to, .from_half = from_half, .to_half = to_half, .material = material, .joint = joint };
}

const body = [_]Piece{
    // Rump, barrel, shoulders and neck. The shoulders stand highest.
    part(.{ -0.80, 0, 0.62 }, .{ -0.55, 0, 0.63 }, .{ 0.12, 0.09 }, .{ 0.20, 0.17 }, .hide, .none),
    part(.{ -0.55, 0, 0.63 }, .{ -0.05, 0, 0.68 }, .{ 0.20, 0.17 }, .{ 0.27, 0.215 }, .hide, .none),
    part(.{ -0.05, 0, 0.68 }, .{ 0.36, 0, 0.71 }, .{ 0.27, 0.215 }, .{ 0.22, 0.165 }, .hide, .none),
    part(.{ 0.36, 0, 0.71 }, .{ 0.56, 0, 0.66 }, .{ 0.22, 0.165 }, .{ 0.155, 0.125 }, .hide, .none),
    // Tail and its tuft.
    part(.{ -0.79, 0, 0.68 }, .{ -0.90, 0, 0.52 }, .{ 0.018, 0.014 }, .{ 0.012, 0.010 }, .hide, .none),
    part(.{ -0.90, 0, 0.52 }, .{ -0.91, 0, 0.44 }, .{ 0.030, 0.020 }, .{ 0.008, 0.008 }, .bristle, .none),
    // Skull, jaw and snout.
    part(.{ 0.54, 0, 0.655 }, .{ 0.88, 0, 0.51 }, .{ 0.15, 0.12 }, .{ 0.07, 0.06 }, .hide, .head),
    part(.{ 0.58, 0, 0.53 }, .{ 0.86, 0, 0.43 }, .{ 0.045, 0.08 }, .{ 0.03, 0.05 }, .hide, .head),
    part(.{ 0.88, 0, 0.505 }, .{ 0.955, 0, 0.475 }, .{ 0.068, 0.062 }, .{ 0.062, 0.056 }, .snout, .head),
};

/// The red ridge along the back, which shows above the wheat.
const ridge = ridge: {
    var out: [7]Piece = undefined;
    for (&out, 0..) |*spike, index| {
        const i: f32 = @floatFromInt(index);
        const x = 0.42 - i * 0.135;
        const z = 0.88 + 0.05 * @sin(i / 6.0 * 3.1) - i * 0.012;
        spike.* = part(.{ x, 0, z }, .{ x - 0.10, 0, z + 0.17 - i * 0.014 }, .{ 0.085, 0.028 }, .{ 0.012, 0.006 }, .bristle, .none);
    }
    break :ridge out;
};

fn face(comptime side: f32) [4]Piece {
    assert(@abs(side) == 1);
    return .{
        part(.{ 0.56, side * 0.09, 0.76 }, .{ 0.47, side * 0.17, 0.92 }, .{ 0.02, 0.055 }, .{ 0.008, 0.012 }, .hide, .head),
        part(.{ 0.675, side * 0.102, 0.655 }, .{ 0.72, side * 0.093, 0.632 }, .{ 0.020, 0.014 }, .{ 0.014, 0.012 }, .eye, .head),
        part(.{ JAW[0], side * JAW[1], JAW[2] }, .{ 0.86, side * 0.115, 0.52 }, .{ 0.018, 0.016 }, .{ 0.013, 0.011 }, .tusk, .head),
        part(.{ 0.86, side * 0.115, 0.52 }, .{ 0.835, side * 0.12, 0.60 }, .{ 0.013, 0.011 }, .{ 0.003, 0.003 }, .tusk, .head),
    };
}

fn leg(comptime hip: [2]f32, comptime side: f32, comptime thigh: Joint) [3]Piece {
    assert(@abs(side) == 1);
    const shin: Joint = @fromBackingInt(@backingInt(thigh) + 1);
    const y = side * 0.12;
    const knee = hip[0] + if (hip[0] < 0) -0.04 else 0.02;
    return .{
        part(.{ hip[0], y, 0.60 }, .{ knee, y, KNEE_Z }, .{ 0.110, 0.065 }, .{ 0.055, 0.042 }, .hide, thigh),
        part(.{ knee, y, KNEE_Z + 0.02 }, .{ knee, y, 0.065 }, .{ 0.050, 0.040 }, .{ 0.032, 0.030 }, .hide, shin),
        part(.{ knee, y, 0.085 }, .{ knee + 0.02, y, 0.014 }, .{ 0.040, 0.036 }, .{ 0.050, 0.042 }, .hoof, shin),
    };
}

const pieces = body ++ ridge ++ face(1) ++ face(-1) ++
    leg(FRONT_HIP, 1, .front_left) ++ leg(FRONT_HIP, -1, .front_right) ++
    leg(REAR_HIP, 1, .rear_left) ++ leg(REAR_HIP, -1, .rear_right);

/// Height of the ground in the mesh, which is drawn from the capsule's centre.
pub const GROUND_Z: f32 = -figure.PLAYER_HEIGHT / 2.0;

/// Build the mesh at comptime; the slices land in `.rodata`.
pub inline fn bake() plates.Mesh {
    comptime var lowered = pieces;
    inline for (&lowered) |*piece| {
        piece.from[2] += GROUND_Z;
        piece.to[2] += GROUND_Z;
    }
    return plates.bake(&lowered);
}

/// How far down the head is of a hog that looks along `pitch`.
pub fn dipOf(pitch: f32) f32 {
    assert(std.math.isFinite(pitch));
    return std.math.clamp(-pitch, 0, DIP_MAX);
}

/// Where a hog looks that is about to charge. Its head can go no lower than
/// when it grazes, so only its pitch tells the two apart.
pub const BRACED_PITCH: f32 = -(DIP_MAX + 0.2);

/// How large the hog in each slot is, where 1 is the mesh as it is baked. The
/// slot decides, because the server, everybody who joined and the rewinding of
/// shots all know it, so none of them can take a hog for another size. The
/// average is 1, and any first few are a mixed lot.
///
/// The largest still fits behind a bale. Its snout just reaches the hay, and
/// only its ridge shows over the top.
const SIZES = [limits.MAX_HOGS]f32{ 1.0, 0.75, 1.2, 0.9, 1.1, 0.8, 1.0, 1.25 };

pub fn sizeOf(slot: u32) f32 {
    assert(slot < limits.MAX_HOGS);
    const size = SIZES[slot];
    assert(size > 0.5);
    return size;
}

/// The slot of the boss, on a level that has one, and its size there. It is
/// larger than any bale, but it never hides behind one.
pub const BOSS: u32 = 0;
pub const BOSS_SIZE: f32 = 1.6;

comptime {
    // By its size alone the shader tells it from the others.
    for (SIZES) |size| assert(size < BOSS_SIZE - 0.2);
    var sum: f32 = 0;
    for (SIZES) |size| sum += size;
    assert(@abs(sum / limits.MAX_HOGS - 1) < 0.01);
}

/// How close the middles of two hogs may come, whatever their size. Behind one
/// another, the snout of one then brushes the tail of the next. More would be
/// too much: the bales of a row stand 1.72 m apart, and a hog has to fit behind
/// each.
pub const TOUCH_M: f32 = 1.7;

/// An upright cylinder in model space.
pub const Volume = struct { x: f32, low: f32, high: f32, radius: f32, head: bool };

/// The head first. The rest are the body in a row, close enough together that
/// the dents between them are narrower than the hide, and one for the front
/// feet, which a gallop throws out under the chin.
pub const VOLUME_COUNT: u32 = 7;

/// Where bullets hit a hog of this size whose head is turned down by `dip`
/// radians. It grows from the ground up, so its feet stay there.
pub fn volumes(dip: f32, size: f32) [VOLUME_COUNT]Volume {
    assert(size > 0);
    var all = usualVolumes(dip);
    for (&all) |*volume| {
        volume.x *= size;
        volume.low *= size;
        volume.high *= size;
        volume.radius *= size;
    }
    return all;
}

fn usualVolumes(dip: f32) [VOLUME_COUNT]Volume {
    assert(dip >= 0);
    assert(dip <= DIP_MAX);
    // The middle of the head, turned about the neck like the plates.
    const x = 0.27;
    const z = -0.02;
    const middle_x = NECK[0] + x * @cos(dip) + z * @sin(dip);
    const middle_z = NECK[1] - x * @sin(dip) + z * @cos(dip);
    return .{
        .{ .x = middle_x, .low = middle_z - 0.34, .high = middle_z + 0.37, .radius = 0.26, .head = true },
        .{ .x = 0.33, .low = 0, .high = 1.07, .radius = 0.25, .head = false },
        .{ .x = 0.06, .low = 0, .high = 1.10, .radius = 0.26, .head = false },
        .{ .x = -0.22, .low = 0, .high = 1.05, .radius = 0.26, .head = false },
        .{ .x = -0.50, .low = 0, .high = 0.95, .radius = 0.25, .head = false },
        .{ .x = -0.76, .low = 0, .high = 0.80, .radius = 0.22, .head = false },
        .{ .x = 0.62, .low = 0, .high = 0.35, .radius = 0.20, .head = false },
    };
}

const testing = std.testing;

/// Turn a point of the head about the neck, as `peers.metal` does.
fn dipped(point: math.Vec3, dip: f32) math.Vec3 {
    const x = point.x() - NECK[0];
    const z = point.z() - NECK[1];
    return math.Vec3.init(NECK[0] + x * @cos(dip) + z * @sin(dip), point.y(), NECK[1] - x * @sin(dip) + z * @cos(dip));
}

test "every plate of a hog can be hit, head up or down" {
    // A plate outside every volume is something you can see and not shoot.
    // The tail is the one exception: it is as thin as a finger.
    const mesh = comptime bake();
    for ([_]f32{ 0, 0.3, DIP_MAX }) |dip| {
        const all = volumes(dip, 1);
        for (mesh.vertices, 0..) |*vertex, index| {
            const place = vertex.position;
            const level = math.Vec3.init(place.x(), place.y(), place.z() - GROUND_Z);
            const joint: Joint = @fromBackingInt(@as(i8, @intFromFloat(place.v[3])));
            const point = if (joint == .head) dipped(level, dip) else level;
            if (point.x() < -0.80 and point.z() > 0.4) continue;
            const inside = for (all) |volume| {
                const across = point.x() - volume.x;
                if (across * across + point.y() * point.y() > volume.radius * volume.radius) continue;
                if (point.z() >= volume.low and point.z() <= volume.high) break true;
            } else false;
            if (!inside) std.debug.print("dip {d}: piece {d} at {d:.3} {d:.3} {d:.3}\n", .{ dip, index / plates.PIECE_VERTS, point.x(), point.y(), point.z() });
            try testing.expect(inside);
        }
    }
}

test "a hog stands on the ground and its volumes are not much larger than it" {
    // The opposite lie: a volume so large that clear misses count. Nothing may
    // reach farther than a hand's width past the plates.
    const mesh = comptime bake();
    var low = math.Vec3.init(9, 9, 9);
    var high = math.Vec3.init(-9, -9, -9);
    for (mesh.vertices) |*vertex| {
        low = low.min(vertex.position);
        high = high.max(vertex.position);
    }
    try testing.expectApproxEqAbs(GROUND_Z, low.z(), 0.02);
    for (volumes(0, 1)) |volume| {
        try testing.expect(volume.x + volume.radius < high.x() + 0.1);
        try testing.expect(volume.x - volume.radius > low.x() - 0.1);
        try testing.expect(volume.radius < high.y() + 0.1);
        try testing.expect(volume.high < high.z() - GROUND_Z + 0.1);
    }
}
