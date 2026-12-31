//! The hunt's shaders, put together from the engine's and its own.

const std = @import("std");

const anatomy = @import("hog.zig");
const hog_field = @import("hog_field.zig");
const shaders = @import("../gfx/shaders.zig");

/// The field is twice as wide as a roof, so its shadows' texels are too.
const sunlight = shaders.sunlightStepping(0.15);

/// The field and its wheat. How lanes wind comes with the mesh, so the paint
/// and the gaps in the wheat cannot part.
pub const field_msl: [:0]const u8 = shaders.opaque_common ++ sunlight ++ places ++ @embedFile("harvest.metal") ++ @embedFile("field.metal");
const places = std.fmt.comptimePrint(
    "constant float TRACK_HALF = {d};\nconstant float2 CLEARING = float2({d}, {d});\n",
    .{ hog_field.TRACK_HALF, hog_field.CLEARING.y, hog_field.CLEARING.radius },
);

/// The rain.
pub const rain_msl: [:0]const u8 = shaders.opaque_common ++ @embedFile("harvest.metal") ++ @embedFile("rain.metal");

/// The hogs, and the hunter's shadow. The hog's joints come from its mesh,
/// so the two cannot disagree.
pub const figure_msl: [:0]const u8 = "#define OUTDOORS 1\n#define SPECIES 1\n" ++ sunlight ++ @embedFile("harvest.metal") ++ shaders.peer_common ++ joints ++ @embedFile("hog.metal");
const joints = std.fmt.comptimePrint(
    "constant float2 HOG_FRONT_HIP = float2({d}, {d}), HOG_REAR_HIP = float2({d}, {d}), HOG_NECK = float2({d}, {d});\nconstant float HOG_KNEE_Z = {d}, HOG_GROUND_Z = {d}, HOG_BOSS_SIZE = {d};\nconstant float3 HOG_JAW = float3({d}, {d}, {d});\n",
    .{ anatomy.FRONT_HIP[0], anatomy.FRONT_HIP[1] + anatomy.GROUND_Z, anatomy.REAR_HIP[0], anatomy.REAR_HIP[1] + anatomy.GROUND_Z, anatomy.NECK[0], anatomy.NECK[1] + anatomy.GROUND_Z, anatomy.KNEE_Z + anatomy.GROUND_Z, anatomy.GROUND_Z, anatomy.BOSS_SIZE, anatomy.JAW[0], anatomy.JAW[1], anatomy.JAW[2] + anatomy.GROUND_Z },
);
