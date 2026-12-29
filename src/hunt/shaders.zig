//! The hunt's shaders, put together from the engine's and its own.

const std = @import("std");

const anatomy = @import("hog.zig");
const hog_field = @import("hog_field.zig");
const plans = @import("plan.zig");
const shaders = @import("../gfx/shaders.zig");

/// The field is twice as wide as a roof, so its shadows' texels are too.
const sunlight = shaders.sunlightStepping(0.15);

/// The field and its wheat. How lanes wind comes from the plan, so the paint
/// and the gaps in the wheat cannot part.
pub const field_msl: [:0]const u8 = shaders.opaque_common ++ sunlight ++ places ++ @embedFile("harvest.metal") ++ @embedFile("field.metal");
const places = std.fmt.comptimePrint(
    "constant float LANE_SWAY = {d}, LANE_BEND = {d}, TRACK_HALF = {d};\nconstant float2 CLEARING = float2({d}, {d});\n",
    .{ plans.LANE_SWAY, plans.LANE_BEND, hog_field.TRACK_HALF, hog_field.CLEARING.y, hog_field.CLEARING.radius },
);

/// The rain.
pub const rain_msl: [:0]const u8 = shaders.opaque_common ++ @embedFile("harvest.metal") ++ @embedFile("rain.metal");

/// The hogs, and the hunter's shadow. The hog's joints come from its mesh,
/// so the two cannot disagree.
pub const figure_msl: [:0]const u8 = "#define OUTDOORS 1\n#define SPECIES 1\n" ++ sunlight ++ @embedFile("harvest.metal") ++ shaders.peer_common ++ joints ++ @embedFile("hog.metal");
const joints = std.fmt.comptimePrint(
    "constant float2 HOG_FRONT_HIP = float2({d}, {d}), HOG_REAR_HIP = float2({d}, {d}), HOG_NECK = float2({d}, {d});\nconstant float HOG_KNEE_Z = {d}, HOG_GROUND_Z = {d};\n",
    .{ anatomy.FRONT_HIP[0], anatomy.FRONT_HIP[1] + anatomy.GROUND_Z, anatomy.REAR_HIP[0], anatomy.REAR_HIP[1] + anatomy.GROUND_Z, anatomy.NECK[0], anatomy.NECK[1] + anatomy.GROUND_Z, anatomy.KNEE_Z + anatomy.GROUND_Z, anatomy.GROUND_Z },
);
