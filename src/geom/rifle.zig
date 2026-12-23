//! The first-person rifle, its two gloved hands and its muzzle flash.
//!
//! `gfx/viewmodel.zig` holds and moves this mesh. It is built from the same
//! flat plates as the runners. Its shape and colours follow Halo 2's battle
//! rifle: a blue-gray steel spine over black furniture.
//!
//! Model space: the origin is on the bore line above the grip, +X points
//! down the barrel, +Y is left and +Z is up.

const std = @import("std");

const plates = @import("plates.zig");

/// Written to `normal.w`; `viewmodel.metal` repeats the values.
const Material = enum(u8) { metal = 0, shell = 1, accent = 2, display = 3, flash = 4, steel = 5, glass = 6 };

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

/// Axis of the scope on top of the display. Zooming lifts it to the eye.
pub const SIGHT_Z: f32 = 0.100;

/// Laid out like Halo 2's battle rifle: a deep black handguard under a
/// steel arch, a thin barrel, a slim scope on a hump, the magazine behind
/// the grip and a deep stock. A piece that points up or down and narrows on
/// the way gives a part its sloped sides.
const gun_pieces = body_pieces ++ furniture_pieces ++ barrel_pieces ++ scope_pieces;

const body_pieces = [_]Piece{
    // Black core, open along the side behind the steel zigzag.
    .{ .from = .{ -0.20, 0, -0.010 }, .to = .{ 0.16, 0, -0.010 }, .from_half = .{ 0.028, 0.0215 }, .to_half = .{ 0.028, 0.0235 } },
    // Steel band along the top, with sloped shoulders where the scope
    // stands and on the stock. Between them the dark bolt cover shows.
    .{ .from = .{ -0.32, 0, 0.018 }, .to = .{ 0.165, 0, 0.018 }, .from_half = .{ 0.012, 0.024 }, .to_half = .{ 0.012, 0.027 }, .material = .steel },
    .{ .from = .{ 0.090, 0, 0.029 }, .to = .{ 0.090, 0, 0.046 }, .from_half = .{ 0.075, 0.026 }, .to_half = .{ 0.052, 0.014 }, .material = .steel },
    .{ .from = .{ -0.215, 0, 0.029 }, .to = .{ -0.215, 0, 0.048 }, .from_half = .{ 0.105, 0.024 }, .to_half = .{ 0.090, 0.014 }, .material = .steel },
    .{ .from = .{ -0.050, 0, 0.029 }, .to = .{ -0.050, 0, 0.037 }, .from_half = .{ 0.066, 0.018 }, .to_half = .{ 0.066, 0.012 } },
    // Steel band along the bottom of the open side, and the zigzag.
    .{ .from = .{ -0.20, 0, -0.026 }, .to = .{ 0.155, 0, -0.026 }, .from_half = .{ 0.004, 0.0235 }, .to_half = .{ 0.004, 0.0265 }, .material = .steel },
    zigzag(-0.105, 1),
    zigzag(-0.065, -1),
    zigzag(-0.025, 1),
    zigzag(0.015, -1),
    zigzag(0.055, 1),
    zigzag(0.095, -1),
    zigzag(0.135, 1),
    // Bolt handle on the left, the side the shooter sees.
    .{ .from = .{ -0.015, 0.024, 0.034 }, .to = .{ 0.020, 0.025, 0.034 }, .from_half = .{ 0.0045, 0.007 }, .to_half = .{ 0.0045, 0.005 }, .material = .accent, .joint = .bolt },
};

const furniture_pieces = [_]Piece{
    // Handguard: a black chin that narrows downwards, a team stripe, and
    // the steel arch with daylight between it and the barrel's shroud.
    .{ .from = .{ 0.256, 0, 0.012 }, .to = .{ 0.256, 0, -0.058 }, .from_half = .{ 0.105, 0.031 }, .to_half = .{ 0.068, 0.020 } },
    .{ .from = .{ 0.175, 0, 0.003 }, .to = .{ 0.345, 0, 0.003 }, .from_half = .{ 0.0022, 0.0304 }, .to_half = .{ 0.0022, 0.0304 }, .material = .accent },
    .{ .from = .{ 0.150, 0, 0.012 }, .to = .{ 0.355, 0, 0.012 }, .from_half = .{ 0.012, 0.017 }, .to_half = .{ 0.012, 0.015 } },
    .{ .from = .{ 0.140, 0, 0.039 }, .to = .{ 0.292, 0, 0.041 }, .from_half = .{ 0.007, 0.014 }, .to_half = .{ 0.006, 0.013 }, .material = .steel },
    .{ .from = .{ 0.288, 0, 0.041 }, .to = .{ 0.362, 0, 0.014 }, .from_half = .{ 0.006, 0.013 }, .to_half = .{ 0.009, 0.017 }, .material = .steel },
    .{ .from = .{ 0.350, 0, 0.002 }, .to = .{ 0.378, 0, 0 }, .from_half = .{ 0.024, 0.024 }, .to_half = .{ 0.016, 0.015 }, .material = .steel },
    // Stock, grip, trigger guard, and the magazine behind them.
    .{ .from = .{ -0.255, 0, 0.008 }, .to = .{ -0.262, 0, -0.095 }, .from_half = .{ 0.070, 0.022 }, .to_half = .{ 0.055, 0.016 } },
    .{ .from = .{ -0.015, 0, -0.135 }, .to = .{ 0.020, 0, -0.034 }, .from_half = .{ 0.018, 0.014 }, .to_half = .{ 0.024, 0.017 } },
    .{ .from = .{ 0.035, 0, -0.078 }, .to = .{ 0.095, 0, -0.070 }, .from_half = .{ 0.004, 0.008 }, .to_half = .{ 0.004, 0.008 } },
    .{ .from = .{ 0.095, 0, -0.074 }, .to = .{ 0.105, 0, -0.034 }, .from_half = .{ 0.004, 0.008 }, .to_half = .{ 0.004, 0.008 } },
    .{ .from = .{ -0.110, 0, -0.112 }, .to = .{ -0.100, 0, -0.030 }, .from_half = .{ 0.036, 0.016 }, .to_half = .{ 0.040, 0.019 }, .joint = .magazine },
    .{ .from = .{ -0.112, 0, -0.124 }, .to = .{ -0.110, 0, -0.111 }, .from_half = .{ 0.034, 0.017 }, .to_half = .{ 0.038, 0.018 }, .material = .steel, .joint = .magazine },
    // The ammo display under the scope: a hood and the lit face towards
    // the shooter.
    .{ .from = .{ 0.065, 0, DISPLAY_Z }, .to = .{ 0.130, 0, DISPLAY_Z - 0.004 }, .from_half = .{ DISPLAY_HALF_HEIGHT_M + 0.003, DISPLAY_HALF_WIDTH_M + 0.003 }, .to_half = .{ 0.012, 0.014 } },
    .{ .from = .{ 0.0635, 0, DISPLAY_Z }, .to = .{ 0.066, 0, DISPLAY_Z }, .from_half = .{ DISPLAY_HALF_HEIGHT_M, DISPLAY_HALF_WIDTH_M }, .to_half = .{ DISPLAY_HALF_HEIGHT_M, DISPLAY_HALF_WIDTH_M }, .material = .display },
};

/// Barrel, the gas tube below it, and the collar and three prongs of the
/// flash hider.
const barrel_pieces = rodPart(0, .{ 0.37, 0.53 }, .{ 0.0095, 0.0080 }, .metal) ++
    rodPart(-0.019, .{ 0.37, 0.425 }, .{ 0.0060, 0.0060 }, .steel) ++
    rodPart(0, .{ 0.515, 0.542 }, .{ 0.0120, 0.0135 }, .metal) ++ [_]Piece{
    .{ .from = .{ 0.540, 0, 0.010 }, .to = .{ MUZZLE_X, 0, 0.010 }, .from_half = .{ 0.0035, 0.0045 }, .to_half = .{ 0.0025, 0.0035 } },
    .{ .from = .{ 0.540, 0.009, -0.006 }, .to = .{ MUZZLE_X, 0.009, -0.006 }, .from_half = .{ 0.0045, 0.0035 }, .to_half = .{ 0.0035, 0.0025 } },
    .{ .from = .{ 0.540, -0.009, -0.006 }, .to = .{ MUZZLE_X, -0.009, -0.006 }, .from_half = .{ 0.0045, 0.0035 }, .to_half = .{ 0.0035, 0.0025 } },
};

/// Eyepiece, tube and front bell, held by two rings. The display's hood
/// carries the rear ring and a leg on the arch carries the front one.
const scope_pieces = rodPart(SIGHT_Z, .{ 0.062, 0.092 }, .{ 0.0175, 0.0165 }, .metal) ++
    rodPart(SIGHT_Z, .{ 0.0610, 0.0630 }, .{ 0.0135, 0.0135 }, .glass) ++
    rodPart(SIGHT_Z, .{ 0.090, 0.200 }, .{ 0.0120, 0.0120 }, .metal) ++
    rodPart(SIGHT_Z, .{ 0.108, 0.120 }, .{ 0.0150, 0.0150 }, .steel) ++
    rodPart(SIGHT_Z, .{ 0.172, 0.184 }, .{ 0.0150, 0.0150 }, .steel) ++
    rodPart(SIGHT_Z, .{ 0.195, 0.262 }, .{ 0.0130, 0.0200 }, .metal) ++ [_]Piece{
    .{ .from = .{ 0.146, 0, SIGHT_Z + 0.008 }, .to = .{ 0.146, 0, SIGHT_Z + 0.020 }, .from_half = .{ 0.009, 0.009 }, .to_half = .{ 0.007, 0.007 } },
    .{ .from = .{ 0.137, 0.015, SIGHT_Z }, .to = .{ 0.155, 0.015, SIGHT_Z }, .from_half = .{ 0.007, 0.006 }, .to_half = .{ 0.007, 0.006 } },
    .{ .from = .{ 0.114, 0, 0.044 }, .to = .{ 0.114, 0, SIGHT_Z - 0.008 }, .from_half = .{ 0.010, 0.010 }, .to_half = .{ 0.006, 0.008 }, .material = .steel },
    .{ .from = .{ 0.178, 0, 0.040 }, .to = .{ 0.178, 0, SIGHT_Z - 0.008 }, .from_half = .{ 0.016, 0.011 }, .to_half = .{ 0.006, 0.008 }, .material = .steel },
};

/// One slanted bar of the zigzag, centred on `x`. It runs through the
/// whole body, so it shows on both sides.
fn zigzag(comptime x: f32, comptime slope: f32) Piece {
    return .{ .from = .{ x - 0.018, 0, -0.008 - slope * 0.017 }, .to = .{ x + 0.018, 0, -0.008 + slope * 0.017 }, .from_half = .{ 0.0032, 0.0252 }, .to_half = .{ 0.0032, 0.0252 }, .material = .steel };
}

/// An eight-sided part of the scope or barrel, at height `z`. `along` is
/// where it starts and ends, and `radii` its size at both ends.
fn rodPart(comptime z: f32, comptime along: [2]f32, comptime radii: [2]f32, comptime material: Material) [4]Piece {
    return plates.rod(Piece{ .from = .{ along[0], 0, z }, .to = .{ along[1], 0, z }, .from_half = @splat(radii[0]), .to_half = @splat(radii[1]), .material = material });
}

const hand_pieces = [_]Piece{
    // Right hand on the grip, its sleeve running back past the eye and
    // clear of the magazine.
    .{ .from = .{ -0.020, -0.004, -0.100 }, .to = .{ 0.022, -0.004, -0.045 }, .from_half = .{ 0.034, 0.030 }, .to_half = .{ 0.032, 0.028 } },
    .{ .from = .{ -0.28, -0.17, -0.25 }, .to = .{ -0.035, -0.016, -0.095 }, .from_half = .{ 0.055, 0.050 }, .to_half = .{ 0.032, 0.030 } },
    // Left hand under the handguard, with thumb and fingers up its side.
    .{ .from = .{ 0.215, 0.006, -0.076 }, .to = .{ 0.325, 0.004, -0.068 }, .from_half = .{ 0.022, 0.037 }, .to_half = .{ 0.018, 0.032 } },
    .{ .from = .{ 0.245, 0.040, -0.062 }, .to = .{ 0.262, 0.034, -0.020 }, .from_half = .{ 0.012, 0.009 }, .to_half = .{ 0.009, 0.006 } },
    .{ .from = .{ 0.272, 0.038, -0.060 }, .to = .{ 0.287, 0.033, -0.022 }, .from_half = .{ 0.011, 0.009 }, .to_half = .{ 0.008, 0.006 } },
    .{ .from = .{ 0.298, 0.036, -0.058 }, .to = .{ 0.311, 0.031, -0.024 }, .from_half = .{ 0.010, 0.008 }, .to_half = .{ 0.007, 0.005 } },
    // Its cuff, sleeve and forearm guard.
    .{ .from = .{ 0.170, 0.050, -0.116 }, .to = .{ 0.220, 0.024, -0.086 }, .from_half = .{ 0.034, 0.036 }, .to_half = .{ 0.028, 0.032 }, .material = .accent },
    .{ .from = .{ -0.10, 0.19, -0.286 }, .to = .{ 0.175, 0.048, -0.114 }, .from_half = .{ 0.046, 0.046 }, .to_half = .{ 0.029, 0.031 } },
    .{ .from = .{ -0.02, 0.150, -0.204 }, .to = .{ 0.140, 0.067, -0.104 }, .from_half = .{ 0.012, 0.030 }, .to_half = .{ 0.008, 0.022 }, .material = .shell },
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
