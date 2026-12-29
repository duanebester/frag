//! Draws and lights a rooftop map: its bevels, its bounced light and the city
//! around it. Which map that is, is up to the game.

const std = @import("std");
const assert = std.debug.assert;

const accel = @import("../core/bvh.zig");
const additions = @import("../geom/addition.zig");
const bake = @import("../geom/bake.zig");
const carve = @import("../geom/carve.zig");
const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const occlusion = @import("../geom/ao.zig");
const rng = @import("../core/rng.zig");
const surfaces = @import("../geom/canvas.zig");

const Brush = bake.BrushDesc;
const Vec3 = math.Vec3;
const v = Vec3.init;

// The visual mesh lives after the collision mesh in the same pool, so
// neither bullets nor movement ever see the bevels or the city.
pub const Surface = struct {
    vertices: []const geom.Vertex,
    indices: []const u32,
    light: []const f32,
    /// The drawn vertices and indices of each of the map's pieces.
    pieces: [limits.MAX_MAP_PIECES]geom.Piece = undefined,
    piece_count: u32 = 0,
    /// How many of the vertices are the roof, room for additions included.
    /// The city comes after them.
    roof_count: u32 = 0,
};

/// How many of a drawn map's vertices are the map as built. Room for
/// additions comes after them.
fn builtCount(pieces: []const geom.Piece, roof_count: u32) u32 {
    var count = roof_count;
    for (pieces) |*piece| if (piece.slot() != null) {
        count = @min(count, piece.first_vertex);
    };
    assert(count > 0);
    assert(count <= roof_count);
    return count;
}

/// Draw any rooftop `map`. Its first brush is the roof. `canvas` is scratch
/// memory, unless a `Relighter` takes it over.
pub fn finish(canvas: *surfaces.Canvas, map: *const bake.MapDesc, pool: *bake.MapPool, tree: *const accel.Bvh, ambient: *occlusion.AoPool) !Surface {
    assert(tree.tri_count * 3 == pool.map.indices.len);
    assert(map.look.outdoors());
    assert(map.sun_dir.z() < 0);
    const vertices = pool.vertices[pool.map.vertices.len..];
    const indices = pool.indices[pool.map.indices.len..];
    canvas.initInPlace(vertices, indices, &ambient.ao_values);
    var surface: Surface = .{ .vertices = &.{}, .indices = &.{}, .light = &.{} };
    surface.piece_count = try compose(canvas, &pool.carver, map, &surface.pieces);
    surface.roof_count = canvas.vertex_count;
    const built = builtCount(surface.pieces[0..surface.piece_count], surface.roof_count);
    try canvas.bakeLight(tree, .{ .sunlight = map.sun_dir.neg(), .first = 0, .count = built, .workers = limits.LIGHT_WORKERS });
    canvas.finishLight();
    city(canvas);
    ambient.count = canvas.vertex_count;
    surface.vertices = vertices[0..canvas.vertex_count];
    surface.indices = indices[0..canvas.index_count];
    surface.light = ambient.slice();
    return surface;
}

/// Sky light and packed bounce for each drawn vertex, as the shader reads
/// them.
pub fn packLight(canvas: *const surfaces.Canvas, out: [][2]f32) void {
    assert(out.len == canvas.vertex_count);
    assert(out.len <= canvas.light.len);
    for (out, canvas.light[0..out.len], canvas.vertices[0..out.len]) |*pair, open, *vertex| pair.* = .{ open, vertex.position.v[3] };
}

/// Lights the roof again for another layout. Light reaches far beyond the
/// parts that move, so every vertex of the roof is done.
pub const Relighter = struct {
    /// The canvas `finish` drew on, and what it drew.
    canvas: *surfaces.Canvas,
    pieces: [limits.MAX_MAP_PIECES]geom.Piece,
    piece_count: u32,
    roof_count: u32,
    /// The first surface of the first slot.
    slot_patch: u32,
    sunlight: Vec3,
    /// The pieces' vertices as built, one run after another.
    built: []Vec3,

    pub fn init(gpa: std.mem.Allocator, canvas: *surfaces.Canvas, surface: *const Surface, map: *const bake.MapDesc) !Relighter {
        assert(surface.piece_count > 0);
        assert(surface.vertices.ptr == canvas.vertices.ptr);
        const first = surface.pieces[0].first_vertex;
        const built = try gpa.alloc(Vec3, surface.roof_count - first);
        var slots: u32 = 0;
        for (surface.pieces[0..surface.piece_count]) |*piece| slots += @intFromBool(piece.slot() != null);
        for (built, canvas.vertices[first..surface.roof_count]) |*position, *vertex| position.* = vertex.position;
        return .{
            .canvas = canvas,
            .pieces = surface.pieces,
            .piece_count = surface.piece_count,
            .roof_count = surface.roof_count,
            .slot_patch = canvas.patch_count - slots * limits.MAX_ADDITION_PATCHES,
            .sunlight = map.sun_dir.neg(),
            .built = built,
        };
    }

    pub fn deinit(self: *Relighter, gpa: std.mem.Allocator) void {
        assert(self.built.len > 0);
        gpa.free(self.built);
        self.* = undefined;
    }

    pub const Options = struct {
        layout: *const geom.Layout,
        /// What the layout has that was never drawn before, if anything.
        added: ?*const additions.Filling,
        out: [][2]f32,
        cancelled: *const std.atomic.Value(bool),
    };

    /// `tree` must hold the map in that layout. Starts no threads, so it
    /// takes a second or two; run it away from the game.
    pub fn run(self: *Relighter, tree: *const accel.Bvh, options: *const Options) void {
        const out = options.out;
        const cancelled = options.cancelled;
        assert(self.piece_count > 0);
        assert(out.len == self.canvas.vertex_count);
        if (options.added) |new| self.redraw(new);
        self.stand(options.layout);
        // The game takes new pieces from the canvas and moves them itself.
        defer self.stand(&geom.AS_BUILT);
        self.light(tree, 0, builtCount(self.pieces[0..self.piece_count], self.roof_count), cancelled);
        for (self.pieces[0..self.piece_count]) |*piece| {
            if (piece.slot() != null) self.light(tree, piece.first_vertex, piece.vertex_count, cancelled);
        }
        if (cancelled.load(.acquire)) return;
        self.canvas.finishLight();
        packLight(self.canvas, out);
    }

    /// Put every piece where it stands in `layout`.
    fn stand(self: *Relighter, layout: *const geom.Layout) void {
        const first = self.pieces[0].first_vertex;
        assert(first + self.built.len == self.roof_count);
        assert(self.piece_count > 0);
        for (self.pieces[0..self.piece_count]) |*piece| {
            const at = piece.offsets[layout[piece.part]];
            for (self.canvas.vertices[piece.first_vertex..][0..piece.vertex_count], self.built[piece.first_vertex - first ..][0..piece.vertex_count]) |*vertex, built| {
                vertex.position = built.add(at);
            }
        }
    }

    fn light(self: *Relighter, tree: *const accel.Bvh, first: u32, count: u32, cancelled: *const std.atomic.Value(bool)) void {
        assert(first + count <= self.roof_count);
        assert(tree.tri_count > 0);
        if (count == 0) return;
        self.canvas.bakeLight(tree, .{ .sunlight = self.sunlight, .first = first, .count = count, .workers = 1, .cancelled = cancelled }) catch unreachable; // Only starting a thread can fail.
    }

    /// The drawn vertices and indices of a slot.
    pub fn slotPiece(self: *Relighter, slot: u32) *geom.Piece {
        for (self.pieces[0..self.piece_count]) |*piece| {
            if (piece.slot()) |own| if (own == slot) return piece;
        }
        unreachable; // The architect only fills slots the map has.
    }

    /// Draw an addition into its slot's room, under the floor.
    fn redraw(self: *Relighter, new: *const additions.Filling) void {
        const canvas = self.canvas;
        const piece = self.slotPiece(new.slot);
        const patch = self.slot_patch + new.slot * limits.MAX_ADDITION_PATCHES;
        canvas.clearPatches(patch);
        const before = canvas.enter(.{ .vertex = piece.first_vertex, .index = piece.first_index, .patch = patch });
        for (new.what.blocks[0..new.what.count]) |*brush| switch (brush.*) {
            .box => |b| canvas.box(b.min, b.max, @backingInt(b.material), @backingInt(b.material)),
            .wedge => |w| drawRamp(canvas, w.min, w.max, w.rising_axis, @backingInt(w.material)),
            else => unreachable, // `Addition.misfit` lets nothing else through.
        };
        const after = canvas.enter(before);
        piece.vertex_count = after.vertex - piece.first_vertex;
        piece.index_count = after.index - piece.first_index;
        assert(piece.vertex_count <= limits.MAX_ADDITION_VERTICES);
        assert(piece.index_count <= limits.MAX_ADDITION_INDICES);
        assert(after.patch - patch <= limits.MAX_ADDITION_PATCHES);
        piece.offsets = @splat(Vec3.zero);
        piece.offsets[1] = v(0, 0, new.what.rise());
        const first = self.pieces[0].first_vertex;
        for (self.built[piece.first_vertex - first ..][0..piece.vertex_count], canvas.vertices[piece.first_vertex..][0..piece.vertex_count]) |*built, *vertex| {
            built.* = vertex.position.sub(piece.offsets[1]);
        }
    }
};

/// Draw the roof as built. Returns how many pieces it has.
fn compose(canvas: *surfaces.Canvas, carver: *carve.Carver, map: *const bake.MapDesc, pieces: *[limits.MAX_MAP_PIECES]geom.Piece) !u32 {
    assert(canvas.vertex_count == 0);
    assert(map.brushes.len > 0);
    for (map.brushes, 0..) |*brush, index| try draw(canvas, carver, brush, if (index == 0) .roof else null);
    if (map.look == .skyline and map.parts.len == 0) lamps(canvas, -7.2, 7.2);
    for (map.updrafts) |*column| {
        const pad = geom.updraftPad(column);
        canvas.flat(.{ pad[0].position, pad[1].position, pad[2].position, pad[3].position }, pad[0].normal, @backingInt(bake.Material.runner));
    }
    var count: u32 = 0;
    for (map.parts, 0..) |*part, part_index| for (part.pieces) |*piece| {
        const first_vertex = canvas.vertex_count;
        const first_index = canvas.index_count;
        for (piece.brushes) |*brush| try draw(canvas, carver, brush, null);
        const offsets = bake.stateOffsets(piece);
        // Whatever slides sideways is half of the bridge.
        if (offsets[1].x() < 0) lamps(canvas, -7.2, -0.3);
        if (offsets[1].x() > 0) lamps(canvas, 0.3, 7.2);
        pieces[count] = .{
            .part = @intCast(part_index),
            .offsets = offsets,
            .first_vertex = first_vertex,
            .vertex_count = canvas.vertex_count - first_vertex,
            .first_index = first_index,
            .index_count = canvas.index_count - first_index,
        };
        count += 1;
    };
    for (0..map.additions) |slot| {
        pieces[count] = .{
            .part = @intCast(limits.MAX_MAP_PARTS + slot),
            .offsets = @splat(Vec3.zero),
            .first_vertex = canvas.vertex_count,
            .vertex_count = 0,
            .first_index = canvas.index_count,
            .index_count = 0,
        };
        canvas.reserve();
        count += 1;
    }
    return count;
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
        .wedge => |w| drawRamp(canvas, w.min, w.max, w.rising_axis, material),
    }
}

fn drawRamp(canvas: *surfaces.Canvas, low: Vec3, high: Vec3, rising_axis: geom.RisingAxis, material: u8) void {
    assert(material < surfaces.SCENERY_MATERIAL);
    assert(low.z() < high.z());
    const solid = geom.wedgeMesh(low, high, rising_axis);
    // Skip the first quad, which rests on the ground.
    for ([_][4]u32{ .{ 4, 5, 6, 7 }, .{ 8, 9, 10, 11 }, .{ 12, 13, 14, 12 }, .{ 15, 16, 17, 15 } }) |face| {
        var corners: [4]Vec3 = undefined;
        for (&corners, face) |*corner, index| corner.* = solid.vertices[index].position;
        canvas.flat(corners, solid.vertices[face[0]].normal, material);
    }
    // Arrows mark a way up. Steeper than this is not one.
    const run = if (rising_axis == .x or rising_axis == .minus_x) high.x() - low.x() else high.y() - low.y();
    if (high.z() - low.z() < run) for (0..limits.MAX_RAMP_ARROWS) |index| {
        const arms = geom.rampArrow(low, high, rising_axis, @intCast(index)) orelse break;
        for (arms) |arm| canvas.flat(
            .{ arm[0].position, arm[1].position, arm[2].position, arm[3].position },
            arm[0].normal,
            @backingInt(bake.Material.runner),
        );
    };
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
