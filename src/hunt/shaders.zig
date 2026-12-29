//! The hunt's shaders, put together from the engine's and its own.

const std = @import("std");

const hog = @import("hog.zig");
const hog_field = @import("hog_field.zig");
const shaders = @import("../gfx/shaders.zig");

/// The field is twice as wide as a roof, so its shadows' texels are too.
const sunlight = shaders.sunlightStepping(0.15);

/// The field and its wheat. The lanes come from the map, so the paint and
/// the gaps in the wheat cannot part.
pub const field_msl: [:0]const u8 = shaders.opaque_common ++ sunlight ++ places ++ @embedFile("harvest.metal") ++ @embedFile("field.metal");
const places = text: {
    var text: []const u8 = std.fmt.comptimePrint(
        "constant float LANE_SWAY = {d}, LANE_BEND = {d}, TRACK_HALF = {d};\nconstant float2 CLEARING = float2({d}, {d});\nconstant uint LANE_COUNT = {d};\nconstant float3 LANES[{d}] = {{",
        .{ hog_field.LANE_SWAY, hog_field.LANE_BEND, hog_field.TRACK_HALF, hog_field.CLEARING.y, hog_field.CLEARING.radius, hog_field.lanes.len, hog_field.lanes.len },
    );
    for (hog_field.lanes) |lane| text = text ++ std.fmt.comptimePrint(" float3({d}, {d}, {d}),", .{ lane.y, lane.half, lane.turn });
    break :text text ++ " };\n";
};

/// The boars, and the hunter's shadow. The boar's joints come from its mesh,
/// so the two cannot disagree.
pub const figure_msl: [:0]const u8 = "#define OUTDOORS 1\n#define SPECIES 1\n" ++ sunlight ++ @embedFile("harvest.metal") ++ shaders.peer_common ++ joints ++ @embedFile("boar.metal");
const joints = std.fmt.comptimePrint(
    "constant float2 HOG_FRONT_HIP = float2({d}, {d}), HOG_REAR_HIP = float2({d}, {d}), HOG_NECK = float2({d}, {d});\nconstant float HOG_KNEE_Z = {d};\n",
    .{ hog.FRONT_HIP[0], hog.FRONT_HIP[1] + hog.GROUND_Z, hog.REAR_HIP[0], hog.REAR_HIP[1] + hog.GROUND_Z, hog.NECK[0], hog.NECK[1] + hog.GROUND_Z, hog.KNEE_Z + hog.GROUND_Z },
);
