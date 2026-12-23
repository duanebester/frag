//! The first-person rifle, its two gloved hands and its muzzle flash.
//!
//! `gfx/viewmodel.zig` holds and moves this mesh. It is built from the same
//! flat plates as the runners: white shell, charcoal metal, blue accents.
//!
//! Model space: the origin is on the bore line above the grip, +X points
//! down the barrel, +Y is left and +Z is up.

const std = @import("std");

const plates = @import("plates.zig");

/// Written to `normal.w`; `viewmodel.metal` repeats the values.
const Material = enum(u8) { metal = 0, shell = 1, accent = 2, display = 3, flash = 4 };

/// Written to `position.w`. The bolt slides back on each shot. Flash
/// pieces grow out of the muzzle and vanish within a few frames. The
/// magazine drops out and comes back during a reload.
const Joint = enum(u8) { none = 0, bolt = 1, flash = 2, magazine = 3 };

const Piece = plates.Piece(Material, Joint);

/// Where the resting muzzle sits from the eye, along the view's own axes.
/// The one source for both the drawn rifle (`gfx/viewmodel.zig`) and the
/// start of every tracer (`sim/weapons.zig`). The shot itself is traced
/// from the eye, so these change what players see and not what they hit.
/// Without the sideways offset a tracer would run straight down the view
/// axis and show as a single point.
pub const MUZZLE_FORWARD_M: f32 = 0.80;
pub const MUZZLE_RIGHT_M: f32 = 0.13;
pub const MUZZLE_DOWN_M: f32 = 0.135;

/// The same muzzle in model space, at the end of the bore line.
pub const MUZZLE_X: f32 = 0.58;

/// The ammo display: the back of the block on top of the rifle. The
/// fragment shader lights the digits on it, so they cost no geometry.
pub const DISPLAY_Z: f32 = 0.060;
pub const DISPLAY_HALF_WIDTH_M: f32 = 0.0205;
pub const DISPLAY_HALF_HEIGHT_M: f32 = 0.0155;

/// Middle of the sight, the open frame above the display. Aiming brings it
/// level with the eye, so the target is seen through it and the digits just
/// below. The frame is thin because everything it covers is battlefield.
pub const SIGHT_Z: f32 = DISPLAY_Z + DISPLAY_HALF_HEIGHT_M + 0.003 + SIGHT_HALF_HEIGHT_M;
const SIGHT_HALF_HEIGHT_M: f32 = 0.022;
const SIGHT_HALF_WIDTH_M: f32 = 0.0215;
const SIGHT_HALF_BAR_M: f32 = 0.0011;

const gun_pieces = [_]Piece{
    // Receiver: a dark body under a white shell that stops short of the
    // stock, because the part nearest the eye covers the most screen.
    .{ .from = .{ -0.16, 0, -0.012 }, .to = .{ 0.17, 0, -0.014 }, .from_half = .{ 0.024, 0.016 }, .to_half = .{ 0.030, 0.021 } },
    .{ .from = .{ 0.045, 0, 0.014 }, .to = .{ 0.19, 0, 0.012 }, .from_half = .{ 0.019, 0.021 }, .to_half = .{ 0.025, 0.024 }, .material = .shell },
    .{ .from = .{ -0.035, 0, 0.006 }, .to = .{ 0.035, 0, 0.012 }, .from_half = .{ 0.013, 0.018 }, .to_half = .{ 0.018, 0.021 }, .material = .shell },
    .{ .from = .{ 0.034, 0, 0.012 }, .to = .{ 0.046, 0, 0.013 }, .from_half = .{ 0.0175, 0.0205 }, .to_half = .{ 0.0175, 0.0205 }, .material = .accent },
    // Handguard, with a dark vent along the side the shooter sees.
    .{ .from = .{ 0.18, 0, 0.002 }, .to = .{ 0.42, 0, 0.004 }, .from_half = .{ 0.033, 0.026 }, .to_half = .{ 0.021, 0.017 }, .material = .shell },
    .{ .from = .{ 0.215, 0.0235, 0.012 }, .to = .{ 0.375, 0.0175, 0.010 }, .from_half = .{ 0.006, 0.003 }, .to_half = .{ 0.004, 0.003 } },
    .{ .from = .{ 0.20, 0, 0.0365 }, .to = .{ 0.405, 0, 0.0265 }, .from_half = .{ 0.004, 0.009 }, .to_half = .{ 0.003, 0.006 }, .material = .accent },
    .{ .from = .{ 0.41, 0, 0 }, .to = .{ 0.53, 0, 0 }, .from_half = .{ 0.011, 0.011 }, .to_half = .{ 0.009, 0.009 } },
    .{ .from = .{ 0.52, 0, 0 }, .to = .{ MUZZLE_X, 0, 0 }, .from_half = .{ 0.017, 0.015 }, .to_half = .{ 0.013, 0.012 } },
    // Stock, grip and magazine.
    .{ .from = .{ -0.34, 0, -0.050 }, .to = .{ -0.15, 0, -0.016 }, .from_half = .{ 0.045, 0.014 }, .to_half = .{ 0.017, 0.013 } },
    .{ .from = .{ -0.085, 0, -0.135 }, .to = .{ -0.045, 0, -0.040 }, .from_half = .{ 0.018, 0.014 }, .to_half = .{ 0.022, 0.016 } },
    .{ .from = .{ 0.115, 0, -0.150 }, .to = .{ 0.080, 0, -0.040 }, .from_half = .{ 0.022, 0.012 }, .to_half = .{ 0.026, 0.014 }, .joint = .magazine },
    .{ .from = .{ 0.120, 0, -0.164 }, .to = .{ 0.115, 0, -0.149 }, .from_half = .{ 0.026, 0.015 }, .to_half = .{ 0.025, 0.015 }, .material = .accent, .joint = .magazine },
    // Ammo display: a foot, a hood and the lit face towards the shooter.
    .{ .from = .{ 0.055, 0, 0.037 }, .to = .{ 0.135, 0, 0.039 }, .from_half = .{ 0.007, 0.011 }, .to_half = .{ 0.007, 0.011 } },
    .{ .from = .{ 0.065, 0, DISPLAY_Z }, .to = .{ 0.130, 0, DISPLAY_Z - 0.004 }, .from_half = .{ DISPLAY_HALF_HEIGHT_M + 0.003, DISPLAY_HALF_WIDTH_M + 0.003 }, .to_half = .{ 0.012, 0.014 } },
    .{ .from = .{ 0.0635, 0, DISPLAY_Z }, .to = .{ 0.066, 0, DISPLAY_Z }, .from_half = .{ DISPLAY_HALF_HEIGHT_M, DISPLAY_HALF_WIDTH_M }, .to_half = .{ DISPLAY_HALF_HEIGHT_M, DISPLAY_HALF_WIDTH_M }, .material = .display },
    // Sight: two posts on the hood's edges and a bar across them.
    sightBar(.{ SIGHT_HALF_WIDTH_M, SIGHT_Z }, .{ SIGHT_HALF_HEIGHT_M, SIGHT_HALF_BAR_M }),
    sightBar(.{ -SIGHT_HALF_WIDTH_M, SIGHT_Z }, .{ SIGHT_HALF_HEIGHT_M, SIGHT_HALF_BAR_M }),
    sightBar(.{ 0, SIGHT_Z + SIGHT_HALF_HEIGHT_M }, .{ SIGHT_HALF_BAR_M, SIGHT_HALF_WIDTH_M + SIGHT_HALF_BAR_M }),
    // Bolt handle on the left, the side the shooter sees.
    .{ .from = .{ 0.095, 0.026, 0.010 }, .to = .{ 0.145, 0.026, 0.010 }, .from_half = .{ 0.005, 0.007 }, .to_half = .{ 0.005, 0.005 }, .material = .accent, .joint = .bolt },
};

/// `at` is left and up, `half` is height and width.
fn sightBar(comptime at: [2]f32, comptime half: [2]f32) Piece {
    return .{ .from = .{ 0.066, at[0], at[1] }, .to = .{ 0.074, at[0], at[1] }, .from_half = half, .to_half = half };
}

const hand_pieces = [_]Piece{
    // Right hand on the grip, its sleeve running back past the eye.
    .{ .from = .{ -0.090, -0.004, -0.100 }, .to = .{ -0.045, -0.004, -0.045 }, .from_half = .{ 0.034, 0.030 }, .to_half = .{ 0.032, 0.028 } },
    .{ .from = .{ -0.36, -0.10, -0.25 }, .to = .{ -0.105, -0.012, -0.095 }, .from_half = .{ 0.055, 0.050 }, .to_half = .{ 0.032, 0.030 } },
    // Left hand under the handguard, with thumb and fingers up its side.
    .{ .from = .{ 0.215, 0.006, -0.050 }, .to = .{ 0.325, 0.004, -0.040 }, .from_half = .{ 0.022, 0.036 }, .to_half = .{ 0.018, 0.030 } },
    .{ .from = .{ 0.245, 0.036, -0.036 }, .to = .{ 0.262, 0.030, 0.006 }, .from_half = .{ 0.012, 0.009 }, .to_half = .{ 0.009, 0.006 } },
    .{ .from = .{ 0.272, 0.034, -0.034 }, .to = .{ 0.287, 0.028, 0.004 }, .from_half = .{ 0.011, 0.009 }, .to_half = .{ 0.008, 0.006 } },
    .{ .from = .{ 0.298, 0.031, -0.032 }, .to = .{ 0.311, 0.026, 0.002 }, .from_half = .{ 0.010, 0.008 }, .to_half = .{ 0.007, 0.005 } },
    // Its cuff, sleeve and forearm guard.
    .{ .from = .{ 0.170, 0.050, -0.090 }, .to = .{ 0.220, 0.024, -0.060 }, .from_half = .{ 0.034, 0.036 }, .to_half = .{ 0.028, 0.032 }, .material = .accent },
    .{ .from = .{ -0.10, 0.19, -0.26 }, .to = .{ 0.175, 0.048, -0.088 }, .from_half = .{ 0.046, 0.046 }, .to_half = .{ 0.029, 0.031 } },
    .{ .from = .{ -0.02, 0.150, -0.178 }, .to = .{ 0.140, 0.067, -0.078 }, .from_half = .{ 0.012, 0.030 }, .to_half = .{ 0.008, 0.022 }, .material = .shell },
};

/// A star of thin spikes: solid geometry, so the flash needs no blending
/// and no pass of its own.
const flash_pieces = [_]Piece{
    flashSpike(.{ 0.20, 0, 0 }, 0.026),
    flashSpike(.{ 0.05, 0.085, 0.030 }, 0.013),
    flashSpike(.{ 0.05, -0.085, 0.030 }, 0.013),
    flashSpike(.{ 0.05, 0.045, -0.080 }, 0.012),
    flashSpike(.{ 0.05, -0.045, -0.080 }, 0.012),
    flashSpike(.{ 0.05, 0, 0.100 }, 0.013),
};

fn flashSpike(comptime reach: [3]f32, comptime half: f32) Piece {
    return .{
        .from = .{ MUZZLE_X, 0, 0 },
        .to = .{ MUZZLE_X + reach[0], reach[1], reach[2] },
        .from_half = .{ half, half },
        .to_half = .{ 0.001, 0.001 },
        .material = .flash,
        .joint = .flash,
    };
}

const pieces = gun_pieces ++ hand_pieces ++ flash_pieces;

pub const TOTAL_VERTS: u32 = pieces.len * plates.PIECE_VERTS;

/// Build the mesh at comptime; the slices land in `.rodata`.
pub inline fn bake() plates.Mesh {
    return plates.bake(&pieces);
}

test "the barrel ends at the muzzle that tracers start from" {
    // `gfx/viewmodel.zig` hangs the mesh by its muzzle, so a longer barrel here would swallow the tracer's start.
    const m = comptime bake();
    var tip: f32 = 0;
    for (m.vertices) |vertex| {
        if (vertex.normal.v[3] == @as(f32, @floatFromInt(@backingInt(Material.flash)))) continue;
        tip = @max(tip, vertex.position.x());
    }
    try std.testing.expectApproxEqAbs(MUZZLE_X, tip, 1e-5);
}
