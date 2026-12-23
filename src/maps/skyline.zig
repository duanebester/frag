//! Skyline: a raised north crossing over an open underpass, with a
//! screened service route south. Only the roof participates in simulation.
const std = @import("std");
const assert = std.debug.assert;
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const accel = @import("../core/bvh.zig");
const bake = @import("../geom/bake.zig");
const carve = @import("../geom/carve.zig");
const geom = @import("../geom/comptime.zig");
const occlusion = @import("../geom/ao.zig");
const surfaces = @import("../geom/canvas.zig");
const rng = @import("../core/rng.zig");
const Vec3 = math.Vec3;
const v = Vec3.init;
const Brush = bake.BrushDesc;
const deck = 3.6;

pub const desc = bake.MapDesc{
    .brushes = &brushes,
    .spawns = &.{ v(-25, -8.5, 1), v(25, -8.5, 1), v(-25, 10.5, 1), v(25, 10.5, 1) },
    .spawn_yaws = &.{ 0.53, std.math.pi - 0.53, -0.65, std.math.pi + 0.65 },
    .sun_dir = v(0.48, -0.64, -0.6),
    .look = .skyline,
    .zones = &.{
        .{ .name = "west", .bounds_min = v(-30, -20, 0), .bounds_max = v(-17, 20, 6) },
        .{ .name = "east", .bounds_min = v(17, -20, 0), .bounds_max = v(30, 20, 6) },
        .{ .name = "bridge", .bounds_min = v(-15, 5, deck), .bounds_max = v(15, 10, 7) },
        .{ .name = "underpass", .bounds_min = v(-10, 5, 0), .bounds_max = v(10, 10, 3) },
        .{ .name = "tunnel", .bounds_min = v(-6.5, -14.4, 0), .bounds_max = v(6.5, -12.6, 2.4) },
        .{ .name = "service", .bounds_min = v(-17, -20, 0), .bounds_max = v(17, -8, 4) },
    },
};

/// Skyline for the director: the bridge splits in two and slides apart
/// while cover rises out of the plaza. The strip under the arch stays, so
/// the gap can still be crossed on a half-metre beam in the open.
pub const shifting = bake.MapDesc{
    .brushes = &fixed_brushes,
    .spawns = desc.spawns,
    .spawn_yaws = desc.spawn_yaws,
    .sun_dir = desc.sun_dir,
    .look = .skyline,
    .zones = desc.zones ++ &[_]geom.Zone{
        .{ .name = "plaza", .bounds_min = v(-10, -7.5, 0), .bounds_max = v(10, 4.5, 3) },
    },
    .pieces = &.{
        .{ .shift = v(-4, 0, 0), .brushes = &bridgeHalf(-1) },
        .{ .shift = v(4, 0, 0), .brushes = &bridgeHalf(1) },
        .{ .shift = v(0, 0, tall_cover), .brushes = &(cover(-4.4, 3.2, tall_cover) ++ cover(4.4, 3.2, tall_cover)) },
        .{ .shift = v(0, 0, low_cover), .brushes = &(cover(-3.6, -6.3, low_cover) ++ cover(3.6, -6.3, low_cover)) },
    },
    .shift = .{ .out_from = "bridge", .back_from = "plaza" },
};
const tall_cover = 2.42;
const low_cover = 1.12;

/// Skyline without what slides: everything standing on the bridge deck or
/// hanging under it.
const fixed_brushes = fixed: {
    @setEvalBranchQuota(20_000);
    var kept: [brushes.len]Brush = undefined;
    var count = 0;
    for (brushes) |brush| {
        if (onBridge(brush)) continue;
        kept[count] = brush;
        count += 1;
    }
    break :fixed kept[0..count].*;
};

fn onBridge(brush: Brush) bool {
    const b = switch (brush) {
        .box => |b| b,
        else => return false,
    };
    assert(b.min.z() < b.max.z());
    return b.min.z() > 2.7 and @abs(b.min.x() + b.max.x()) < 30 and b.min.y() >= 4.5 and b.min.y() < 10 and b.max.y() <= 10.5;
}

/// One side of the bridge. Its ribs run between the fixed fins below, and
/// its portal clears the arch, so nothing slides through anything.
fn bridgeHalf(comptime side: f32) [12]Brush {
    assert(@abs(side) == 1);
    const mast = 8 * side;
    const team: bake.Material = if (side < 0) .west else .east;
    var out: [12]Brush = undefined;
    out[0] = span(side, 0, 15, v(0, 5, 3.05), v(0, 10, deck), .plain);
    // Shorter than on Skyline: slid out, a longer rail would launch a jump
    // onto the gate pergola.
    out[1] = span(side, 0, 8, v(0, 9.6, deck), v(0, 10, 4.4), .plain);
    out[2] = span(side, 0, 5, v(0, 5, deck), v(0, 5.32, 4.25), .runner);
    out[3] = box(v(mast - 0.6, 5.35, deck), v(mast + 0.6, 6.1, 9), .plain);
    out[4] = box(v(mast - 0.6, 8.9, deck), v(mast + 0.6, 9.6, 9), .plain);
    out[5] = box(v(mast - 0.6, 4.5, 9), v(mast + 0.6, 9.95, 9.5), .plain);
    out[6] = box(v(mast - 0.6, 5.3, 5), v(mast + 0.6, 5.35, 8.6), team);
    for (out[7..], 0..) |*rib, index| {
        const x = (1 + 1.6 * @as(f32, index)) * side;
        rib.* = box(v(x - 0.12, 6.15, 2.78), v(x + 0.12, 8.85, 3.05), .plain);
    }
    return out;
}

/// A box from `near` to `far` metres out along x on one side.
fn span(comptime side: f32, near: f32, far: f32, low: Vec3, high: Vec3, material: bake.Material) Brush {
    assert(near >= 0);
    assert(near < far);
    const a = side * near;
    const b = side * far;
    return box(v(@min(a, b), low.y(), low.z()), v(@max(a, b), high.y(), high.z()), material);
}

/// Cover that waits just under the paving, with a yellow cap that shows
/// where it is the moment it cracks the surface.
fn cover(comptime x: f32, comptime y: f32, comptime height: f32) [2]Brush {
    assert(height > 0.5);
    assert(@abs(x) < 6);
    const top = -0.02;
    return .{
        box(v(x - 1.3, y - 0.3, top - height), v(x + 1.3, y + 0.3, top - 0.12), .plain),
        box(v(x - 1.34, y - 0.34, top - 0.12), v(x + 1.34, y + 0.34, top), .runner),
    };
}

const brushes = [_]Brush{
    // `finish` paves the top of this first box.
    box(v(-30, -20, -0.5), v(30, 20, 0), .plain),
    box(v(-30, -20, 0), v(30, -19.5, 1.8), .plain),
    // The north parapet must clear a jump from the 1.2 m cover.
    box(v(-30, 19.5, 0), v(30, 20, 3), .plain),
    box(v(-15, 5, 3.05), v(15, 10, deck), .plain),
    // The rail stops short of the ends: from there it would launch a jump
    // onto the gate pergola, and from the gate roof off the map.
    box(v(-12, 9.6, deck), v(12, 10, 4.4), .plain),
    box(v(-5, 5, deck), v(5, 5.32, 4.25), .runner),
    // The service block: one solid wall with a vaulted tunnel along it, a
    // doorway across it, and windows that look right through both sides.
    // Tunnel and doorway share a crown, so their vaults meet in a cross.
    .{ .carved = .{ .min = v(-6.5, -15.3, 0), .max = v(6.5, -11.7, block_top), .cuts = &.{
        .{ .min = v(-8, -14.4, -1), .max = v(8, -12.6, 2.5), .along = .x, .rise = 0.9 },
        .{ .min = v(-0.9, -17, -1), .max = v(0.9, -10, 2.5), .rise = 0.9 },
        .{ .min = v(-5.2, -17, 1), .max = v(-4.2, -10, 1.95) },
        .{ .min = v(-3.1, -17, 1), .max = v(-2.1, -10, 1.95) },
        .{ .min = v(2.1, -17, 1), .max = v(3.1, -10, 1.95) },
        .{ .min = v(4.2, -17, 1), .max = v(5.2, -10, 1.95) },
        shaft,
    } } },
    .{ .carved = .{ .min = v(-6.9, -15.7, block_top), .max = v(6.9, -11.3, block_roof), .cuts = &.{shaft} } },
    .{ .cylinder = .{ .center = v(0, -2, 0), .radius = 2.25, .height = 3.2, .segments = 40, .material = .plain } },
    .{ .cylinder = .{ .center = v(0, -2, 3.2), .radius = 2.45, .height = 0.24, .segments = 40, .material = .runner } },
    // A tied arch carries the bridge from two pylons, clear of the deck.
    .{ .arch = .{ .center = v(0, 10.25, deck), .radius_x = 14.4, .radius_z = arch_rise, .thickness = 0.55, .width = 0.5, .segments = 56 } },
    box(v(-15, 10, 3.05), v(15, 10.5, deck), .plain),
    // Coping overhangs both long parapets.
    box(v(-30, -20, 1.8), v(30, -19.38, 1.98), .plain),
    box(v(-30, 19.38, 3), v(30, 20, 3.18), .plain),
} ++ half(-1) ++ half(1) ++ structure(-1) ++ structure(1);
const arch_rise = 8.2;
const block_top = 3.1;
const block_roof = 3.35;
/// Lights the crossing from above, through the block and its roof.
const shaft: carve.Cut = .{ .min = v(-0.5, -14, 2), .max = v(0.5, -13, 4) };

/// Structure that gives the walls depth: arch hangers, bridge ribs,
/// louvres, a sun-breaking pergola and pilasters. These are real brushes,
/// so what a player sees is what stops a shot. Everything a player could
/// bump into is either above head height or flush against a wall.
fn structure(comptime side: f32) [57]Brush {
    @setEvalBranchQuota(20_000);
    assert(@abs(side) == 1);
    const gate = 21 * side;
    const edge = 29.75 * side;
    var out: [57]Brush = undefined;
    var count: usize = 0;
    const list = struct {
        fn add(all: *[57]Brush, used: *usize, brush: Brush) void {
            all[used.*] = brush;
            used.* += 1;
        }
    };
    list.add(&out, &count, box(v(14.8 * side - 0.6, 10, 0), v(14.8 * side + 0.6, 10.7, deck + 0.02), .plain));
    list.add(&out, &count, box(v(edge - 0.37, -19.38, 1.8), v(edge + 0.25, 19.38, 1.98), .plain));
    for (0..5) |index| {
        const x = (2.4 + 2.4 * @as(f32, index)) * side;
        const top = deck + 0.1 + arch_rise * @sqrt(1 - (x / 14.4) * (x / 14.4));
        list.add(&out, &count, box(v(x - 0.04, 10.21, deck), v(x + 0.04, 10.29, top), .plain));
        // Ribs under the deck, above a standing player.
        const rib = (1 + 1.6 * @as(f32, index)) * side;
        list.add(&out, &count, box(v(rib - 0.12, 5.02, 2.78), v(rib + 0.12, 9.98, 3.05), .plain));
        const pier = (5 + 5 * @as(f32, index)) * side;
        list.add(&out, &count, box(v(pier - 0.3, -19.5, 0), v(pier + 0.3, -19.36, 1.8), .plain));
        list.add(&out, &count, box(v(pier - 0.3, 19.36, 0), v(pier + 0.3, 19.5, 3), .plain));
    }
    for (0..7) |index| {
        const y = 0.35 + 0.55 * @as(f32, index);
        list.add(&out, &count, box(v(gate - 2.05, y - 0.06, 2.6), v(gate - 1.8, y + 0.06, 5.6), .plain));
        list.add(&out, &count, box(v(gate + 1.8, y - 0.06, 2.6), v(gate + 2.05, y + 0.06, 5.6), .plain));
        const pier = -15 + 5 * @as(f32, index);
        list.add(&out, &count, box(v(edge - 0.39 * side - 0.01, pier - 0.3, 0), v(edge - 0.39 * side + 0.15, pier + 0.3, 1.8), .plain));
    }
    list.add(&out, &count, box(v(gate - 2.4, 4.6, 5.64), v(gate - 2.15, 9.4, 5.96), .plain));
    list.add(&out, &count, box(v(gate + 2.15, 4.6, 5.64), v(gate + 2.4, 9.4, 5.96), .plain));
    for (0..8) |index| {
        const y = 5.1 + 0.57 * @as(f32, index);
        list.add(&out, &count, box(v(gate - 2.15, y - 0.07, 5.7), v(gate + 2.15, y + 0.07, 5.9), .plain));
    }
    // Vents and a stack on the service block, out of reach.
    list.add(&out, &count, .{ .cylinder = .{ .center = v(2.6 * side, -13.5, block_roof), .radius = 0.42, .height = 1.3, .segments = 20, .material = .plain } });
    list.add(&out, &count, .{ .cylinder = .{ .center = v(2.6 * side, -13.5, block_roof + 1.3), .radius = 0.55, .height = 0.16, .segments = 20, .material = .runner } });
    list.add(&out, &count, box(v(1.3 * side - 0.5, -14.3, block_roof), v(1.3 * side + 0.5, -12.7, block_roof + 0.75), .plain));
    list.add(&out, &count, box(v(12.5 * side - 0.8, -12.4, 2.65), v(12.5 * side + 0.8, -10.8, 3.3), .plain));
    assert(count == out.len);
    return out;
}

fn box(minimum: Vec3, maximum: Vec3, material: bake.Material) Brush {
    assert(minimum.x() < maximum.x());
    assert(minimum.y() < maximum.y());
    return .{ .box = .{ .min = minimum, .max = maximum, .material = material } };
}

// Mirror the entire approach, including the height and spacing of cover.
fn half(comptime side: f32) [19]Brush {
    assert(@abs(side) == 1);
    assert(deck < 5);
    const team: bake.Material = if (side < 0) .west else .east;
    const edge = 29.75 * side;
    const ramp = 12.5 * side;
    const gate = 21 * side;
    const mast = 8 * side;
    return .{
        box(v(edge - 0.25, -19.5, 0), v(edge + 0.25, 19.5, 1.8), .plain),
        box(v(gate - 0.6, -14, 0), v(gate + 0.6, -8, 2.7), team),
        // Ends a jump's length short of the north parapet.
        box(v(gate - 0.6, 9, 0), v(gate + 0.6, 12.5, 2.7), team),
        box(v(gate - 1.8, 0, 0), v(gate + 1.8, 4, 5.6), .plain),
        box(v(gate - 2.4, -0.6, 5.6), v(gate + 2.4, 4.6, 6), .plain),
        box(v(gate - 1.25, 0.6, 6), v(gate + 1.25, 3.4, 7.5), team),
        .{ .wedge = .{ .min = v(ramp - 2.5, -5, 0), .max = v(ramp + 2.5, 5, deck), .rising_axis = .y } },
        box(v(ramp - 2.5, 5, 0), v(ramp + 2.5, 10, 3.05), .plain),
        // Tall paired fins frame the bridge without closing the underpass.
        box(v(mast - 0.6, 5.35, 0), v(mast + 0.6, 6.1, 3.05), .plain),
        box(v(mast - 0.6, 8.9, 0), v(mast + 0.6, 9.6, 3.05), .plain),
        box(v(mast - 0.6, 5.35, deck), v(mast + 0.6, 6.1, 9), .plain),
        box(v(mast - 0.6, 8.9, deck), v(mast + 0.6, 9.6, 9), .plain),
        box(v(mast - 0.6, 4.5, 9), v(mast + 0.6, 10.5, 9.5), .plain),
        box(v(mast - 0.6, 5.3, 5), v(mast + 0.6, 5.35, 8.6), team),
        box(v(mast - 1.25, -5, 0), v(mast + 1.25, -3, 1.05), team),
        box(v(ramp - 1.4, -13, 0), v(ramp + 1.4, -10, 2.2), .plain),
        box(v(ramp - 1.8, -13.4, 2.2), v(ramp + 1.8, -9.6, 2.65), .plain),
        box(v(ramp - 2, 14, 0), v(ramp + 2, 16, 1.2), team),
        // Keep the vents above jump reach from the bridge rail.
        .{ .cylinder = .{ .center = v(4.5 * side, 14, 0), .radius = 1.35, .height = 6.2, .segments = 24, .material = .plain } },
    };
}

// The visual mesh lives after the collision mesh in the same pool, so
// neither bullets nor movement ever see the bevels or the city.
pub const Surface = struct {
    vertices: []const geom.Vertex,
    indices: []const u32,
    light: []const f32,
    /// The drawn vertices and indices of each of the map's pieces.
    pieces: [limits.MAX_MAP_PIECES]geom.Piece = undefined,
    piece_count: u32 = 0,
};

/// Draw any rooftop `map`. Its first brush is the roof.
pub fn finish(gpa: std.mem.Allocator, map: *const bake.MapDesc, pool: *bake.MapPool, tree: *const accel.Bvh, ambient: *occlusion.AoPool) !Surface {
    assert(tree.tri_count * 3 == pool.map.indices.len);
    assert(map.look.outdoors());
    assert(map.sun_dir.z() < 0);
    const canvas = try gpa.create(surfaces.Canvas);
    defer gpa.destroy(canvas);

    const vertices = pool.vertices[pool.map.vertices.len..];
    const indices = pool.indices[pool.map.indices.len..];
    canvas.initInPlace(vertices, indices, &ambient.ao_values);
    var surface: Surface = .{ .vertices = &.{}, .indices = &.{}, .light = &.{}, .piece_count = @intCast(map.pieces.len) };
    try compose(canvas, &pool.carver, map, 0, surface.pieces[0..map.pieces.len]);
    try canvas.bakeLight(tree, map.sun_dir.neg());
    canvas.finishLight();
    city(canvas);
    ambient.count = canvas.vertex_count;
    surface.vertices = vertices[0..canvas.vertex_count];
    surface.indices = indices[0..canvas.index_count];
    surface.light = ambient.slice();
    return surface;
}

/// Sky light and packed bounce for each drawn vertex once every piece has
/// slid out. `tree` must hold the map in that shape. Draws the whole roof
/// again in scratch memory, since light reaches far beyond the pieces.
/// The caller frees the result.
pub fn lightSlidOut(gpa: std.mem.Allocator, map: *const bake.MapDesc, surface: *const Surface, carver: *carve.Carver, tree: *const accel.Bvh) ![][2]f32 {
    assert(map.pieces.len > 0);
    assert(surface.vertices.len > 0);
    const canvas = try gpa.create(surfaces.Canvas);
    defer gpa.destroy(canvas);

    const vertices = try gpa.alloc(geom.Vertex, surface.vertices.len);
    defer gpa.free(vertices);

    const indices = try gpa.alloc(u32, surface.indices.len);
    defer gpa.free(indices);

    const sky = try gpa.alloc(f32, surface.vertices.len);
    defer gpa.free(sky);

    const light = try gpa.alloc([2]f32, surface.vertices.len);
    errdefer gpa.free(light);

    canvas.initInPlace(vertices, indices, sky);
    var pieces: [limits.MAX_MAP_PIECES]geom.Piece = undefined;
    try compose(canvas, carver, map, 1, pieces[0..map.pieces.len]);
    try canvas.bakeLight(tree, map.sun_dir.neg());
    canvas.finishLight();
    // The city is too far away to notice.
    for (light, surface.vertices, surface.light) |*out, vertex, open| out.* = .{ open, vertex.position.v[3] };
    for (light[0..canvas.vertex_count], vertices[0..canvas.vertex_count], sky[0..canvas.vertex_count]) |*out, vertex, open| {
        out.* = .{ open, vertex.position.v[3] };
    }
    return light;
}

/// Draw the roof with its pieces at `phase` of their way out.
fn compose(canvas: *surfaces.Canvas, carver: *carve.Carver, map: *const bake.MapDesc, phase: f32, pieces: []geom.Piece) !void {
    assert(pieces.len == map.pieces.len);
    assert(canvas.vertex_count == 0);
    for (map.brushes, 0..) |*brush, index| try draw(canvas, carver, brush, if (index == 0) .roof else null);
    if (map.look == .skyline and pieces.len == 0) lamps(canvas, -7.2, 7.2);
    for (map.pieces, pieces) |*piece, *out| {
        const first_vertex = canvas.vertex_count;
        const first_index = canvas.index_count;
        for (piece.brushes) |*brush| try draw(canvas, carver, brush, null);
        // Whatever slides sideways is half of the bridge.
        if (piece.shift.x() < 0) lamps(canvas, -7.2, -0.3);
        if (piece.shift.x() > 0) lamps(canvas, 0.3, 7.2);
        for (canvas.vertices[first_vertex..canvas.vertex_count]) |*vertex| vertex.position = vertex.position.add(piece.shift.scale(phase));
        out.* = .{
            .shift = piece.shift,
            .first_vertex = first_vertex,
            .vertex_count = canvas.vertex_count - first_vertex,
            .first_index = first_index,
            .index_count = canvas.index_count - first_index,
        };
    }
}

/// Render-only materials, after the four in `bake.Material`. Everything
/// from `facade` up is `surfaces.SCENERY_MATERIAL`.
const Finish = enum(u8) { roof = 4, facade = 5, trim = 6, sky = 7, glow = 8 };

fn draw(canvas: *surfaces.Canvas, carver: *carve.Carver, brush: *const Brush, top: ?Finish) !void {
    const material: u8 = switch (brush.*) {
        inline else => |shape| @backingInt(shape.material),
    };
    assert(material < surfaces.SCENERY_MATERIAL);
    switch (brush.*) {
        .box => |b| canvas.box(b.min, b.max, material, if (top) |finish_id| @backingInt(finish_id) else material),
        .cylinder => |c| canvas.cylinder(c.center, c.radius, c.height, c.segments, material),
        .arch => |a| for (0..a.segments) |segment| {
            for (a.quads(@intCast(segment))) |quad| canvas.patch(
                .{ quad[0].position, quad[1].position, quad[2].position, quad[3].position },
                .{ quad[0].normal, quad[1].normal, quad[2].normal, quad[3].normal },
                material,
            );
        },
        .carved => |*wall| try canvas.carved(carver, wall),
        .wedge => |w| {
            const solid = geom.wedgeMesh(w.min, w.max, w.rising_axis);
            // Skip the first quad, which rests on the ground.
            for ([_][4]u32{ .{ 4, 5, 6, 7 }, .{ 8, 9, 10, 11 }, .{ 12, 13, 14, 12 }, .{ 15, 16, 17, 15 } }) |face| {
                var corners: [4]Vec3 = undefined;
                for (&corners, face) |*corner, index| corner.* = solid.vertices[index].position;
                canvas.flat(corners, solid.vertices[face[0]].normal, material);
            }
            for (0..limits.MAX_RAMP_ARROWS) |index| {
                const arms = geom.rampArrow(w.min, w.max, w.rising_axis, @intCast(index)) orelse break;
                for (arms) |arm| canvas.flat(
                    .{ arm[0].position, arm[1].position, arm[2].position, arm[3].position },
                    arm[0].normal,
                    @backingInt(bake.Material.runner),
                );
            }
        },
    }
}

/// Light strips recessed between the bridge ribs, too thin to touch.
fn lamps(canvas: *surfaces.Canvas, from_x: f32, to_x: f32) void {
    assert(canvas.vertex_count > 0);
    assert(from_x < to_x);
    block(canvas, v(from_x, 6.55, 3.03), v(to_x, 6.65, 3.06), .glow, 0);
    block(canvas, v(from_x, 8.35, 3.03), v(to_x, 8.45, 3.06), .glow, 0);
}

fn city(canvas: *surfaces.Canvas) void {
    assert(limits.SKYLINE_TOWERS % 2 == 0);
    assert(canvas.index_count > 0);
    for (0..limits.SKYLINE_TOWERS) |index| tower(canvas, @intCast(index));
    // Inward faces keep the sky visible from inside the cube.
    const first = canvas.index_count;
    block(canvas, v(-1, -1, -1), v(1, 1, 1), .sky, 0);
    var triangle = first;
    while (triangle < canvas.index_count) : (triangle += 3) {
        std.mem.swap(u32, &canvas.indices[triangle], &canvas.indices[triangle + 1]);
    }
}

/// Each number picks a footprint, a height and one of four silhouettes.
fn tower(canvas: *surfaces.Canvas, number: u32) void {
    assert(number < limits.SKYLINE_TOWERS);
    var random = rng.init(0x5C1_11E + @as(u64, number));
    const inner = number % 2 == 0;
    const angle = (@as(f32, @floatFromInt(number)) + rng.next_range_f32(&random, -0.3, 0.3)) *
        (2 * std.math.pi / @as(f32, @floatFromInt(limits.SKYLINE_TOWERS)));
    const distance = if (inner) rng.next_range_f32(&random, 58, 76) else rng.next_range_f32(&random, 96, 140);
    const x = distance * @cos(angle);
    const y = distance * @sin(angle);
    const wide = rng.next_range_f32(&random, 3.5, 7.5);
    const deep = rng.next_range_f32(&random, 3.5, 7.5);
    // Mostly low near the roof, so tall towers stand out against the sky.
    const reach = rng.next_f32(&random);
    const height = if (inner) -6 + 34 * reach * reach else 8 + 52 * reach * reach;
    const base = v(x, y, -40);
    assert(height > base.z());
    switch (number % 4) {
        0 => {
            slab(canvas, base, wide, deep, height, number);
            slab(canvas, v(x + wide * 0.2, y, height), wide * 0.62, deep * 0.7, height + 9, number);
            slab(canvas, v(x + wide * 0.3, y, height + 9), wide * 0.3, deep * 0.4, height + 14, number);
        },
        1 => {
            // A round tower, faceted so window columns stay straight.
            const start = canvas.vertex_count;
            canvas.cylinder(base, wide, height + 40, 20, @backingInt(Finish.facade));
            canvas.cylinder(v(x, y, height), wide * 1.05, 0.7, 20, @backingInt(Finish.trim));
            canvas.cylinder(v(x, y, height + 0.7), wide * 0.55, 3, 20, @backingInt(Finish.trim));
            label(canvas, start, number);
        },
        2 => {
            // Twin blades around a recessed core.
            slab(canvas, v(x - wide * 0.55, y, -40), wide * 0.45, deep, height + 5, number);
            slab(canvas, v(x + wide * 0.55, y, -40), wide * 0.45, deep, height, number);
            slab(canvas, base, wide * 0.3, deep * 0.7, height - 3, number);
        },
        else => {
            slab(canvas, base, wide, deep, height, number);
            block(canvas, v(x - 1.8, y - 1.5, height), v(x + 1.8, y + 1.5, height + 2.6), .trim, number);
            block(canvas, v(x - 0.12, y - 0.12, height + 2.6), v(x + 0.12, y + 0.12, height + 11), .trim, number);
        },
    }
}

fn slab(canvas: *surfaces.Canvas, base: Vec3, wide: f32, deep: f32, height: f32, number: u32) void {
    assert(wide > 0);
    assert(height > base.z());
    block(canvas, v(base.x() - wide, base.y() - deep, base.z()), v(base.x() + wide, base.y() + deep, height), .facade, number);
    block(canvas, v(base.x() - wide - 0.2, base.y() - deep - 0.2, height), v(base.x() + wide + 0.2, base.y() + deep + 0.2, height + 0.7), .trim, number);
}

fn block(canvas: *surfaces.Canvas, low: Vec3, high: Vec3, material: Finish, number: u32) void {
    assert(@backingInt(material) >= surfaces.SCENERY_MATERIAL);
    const solid = geom.boxMesh(low, high);
    const start = canvas.vertex_count;
    for (0..6) |face| {
        const corner = solid.vertices[face * 4 ..][0..4];
        canvas.flat(.{ corner[0].position, corner[1].position, corner[2].position, corner[3].position }, corner[0].normal, @backingInt(material));
    }
    label(canvas, start, number);
}

/// Scenery has no baked bounce, so that lane carries the tower's number.
fn label(canvas: *surfaces.Canvas, start: u32, number: u32) void {
    assert(start < canvas.vertex_count);
    assert(number < limits.SKYLINE_TOWERS);
    for (canvas.vertices[start..canvas.vertex_count]) |*vertex| vertex.position.v[3] = @floatFromInt(number);
}

test "Skyline: the visual mesh hides nothing solid and leaves the routes open" {
    // Compare the GPU mesh with collision: every rooftop vertex must sit on
    // or just inside a solid, and no shot may reach the scenery. Then walk
    // the routes a player depends on.
    const testing = std.testing;
    const pool = try testing.allocator.create(bake.MapPool);
    defer testing.allocator.destroy(pool);

    const tree = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(tree);

    const ambient = try testing.allocator.create(occlusion.AoPool);
    defer testing.allocator.destroy(ambient);

    const map = try bake.bake(pool, &desc);
    accel.initInPlace(tree);
    accel.buildFromMesh(tree, map.vertices, map.indices);
    occlusion.initInPlace(ambient);
    const surface = try finish(testing.allocator, &desc, pool, tree, ambient);
    try testing.expectEqual(map.indices.len, tree.tri_count * 3);
    try testing.expectEqual(surface.vertices.len, surface.light.len);
    for (surface.indices) |index| try testing.expect(index < surface.vertices.len);

    // Aim at triangle centres, slightly off the normal: a ray through a
    // shared edge or box corner can miss every side that meets there.
    var missing: u32 = 0;
    for (0..surface.indices.len / 3) |triangle| {
        const corner = surface.indices[triangle * 3 ..][0..3];
        const n = surface.vertices[corner[0]].normal;
        if (n.v[3] >= surfaces.SCENERY_MATERIAL) continue;
        const a = surface.vertices[corner[0]].position;
        const area = surface.vertices[corner[1]].position.sub(a).cross(surface.vertices[corner[2]].position.sub(a));
        // Triangular faces end in slivers with no area to cover.
        if (v(area.x(), area.y(), area.z()).length() < 1e-6) continue;
        const sum = a.add(surface.vertices[corner[1]].position).add(surface.vertices[corner[2]].position);
        const normal = v(n.x(), n.y(), n.z());
        const outside = v(sum.x(), sum.y(), sum.z()).scale(1.0 / 3.0).add(normal.scale(0.2));
        if (!accel.traceRay(tree, math.Ray.init(outside, normal.neg().add(v(0.0011, 0.0017, 0.0007)).normalize()), 0.3).hit) {
            if (missing < 12) std.debug.print("uncovered {d:.3} {d:.3} {d:.3} normal {d:.3} {d:.3} {d:.3}\n", .{ sum.x() / 3, sum.y() / 3, sum.z() / 3, n.x(), n.y(), n.z() });
            missing += 1;
        }
    }
    try testing.expectEqual(0, missing);

    // Open roof sees most of the sky; the floor under the bridge does not.
    var open: f32 = 0;
    var under: f32 = 1;
    for (surface.vertices, surface.light) |vertex, sky| {
        const p = vertex.position;
        if (vertex.normal.v[3] != 4) continue;
        if (@abs(p.x()) < 1 and @abs(p.y() + 8.5) < 0.5) open = @max(open, sky);
        if (@abs(p.x()) < 1 and @abs(p.y() - 7.5) < 0.5) under = @min(under, sky);
    }
    try testing.expect(open > 0.7);
    try testing.expect(under < 0.35);
    try testing.expect(!accel.traceRay(tree, math.Ray.init(v(28, 0, 4), v(1, 0, 0)), 100).hit);

    // Check the spawn sightlines and both levels of the crossing.
    for (desc.spawns, desc.spawn_yaws) |spawn, yaw| {
        const eye = v(spawn.x(), spawn.y(), 1.6);
        const hit = accel.traceRay(tree, math.Ray.init(eye, v(@cos(yaw), @sin(yaw), 0)), 10);
        try testing.expect(!hit.hit);
    }
    for ([_]f32{ 1.6, deck + 1.6 }) |height| {
        try testing.expect(!accel.traceRay(tree, math.Ray.init(v(-9, 7.5, height), v(1, 0, 0)), 18).hit);
    }
    const capsule = @import("../core/capsule.zig");
    const figure = @import("../geom/figure.zig");
    for ([_]f32{ -12.5, 12.5 }) |x| {
        var position = v(x, -6, 0.9);
        for (0..3 * limits.SIM_HZ) |_| {
            if (position.y() >= 7) break;
            const motion = v(0, 6.0 / 128.0, -18.0 / (128.0 * 128.0));
            position = capsule.moveAndSlide(position, motion, figure.PLAYER_HEIGHT, figure.PLAYER_RADIUS, tree).position;
        }
        try testing.expect(position.y() >= 7);
        try testing.expect(position.z() > deck + 0.8);
    }
}
