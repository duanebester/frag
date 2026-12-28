//! Map bake from brush *descriptions*.
//!
//! A `MapDesc` lists brushes as small value types (box, cylinder, wedge
//! plus parameters), not as pre-built vertex slices. The same
//! description feeds two paths:
//!
//!   * `bake` — runs once at engine init, validates the description as
//!     untrusted input (§6.5), and expands it into a `MapPool` that was
//!     heap-allocated before the sentinel allocator arms. This is the
//!     path every future producer (seeded generator, data file,
//!     LLM-emitted brushes) uses.
//!   * `comptimeBake` — expands the same description at comptime into
//!     `.rodata` through `geom/comptime.zig`. The frozen test fixture
//!     and the default `maps.active` keep their zero-setup maps.
//!
//! Both paths call the same per-shape emitters (`boxMesh`, `wedgeMesh`,
//! `primitives.appendCappedCylinder`), so they cannot drift; a test
//! below pins the box arena byte-for-byte across the two.
//!
//! Validation is control plane (CLAUDE rule 8): it runs once, so it
//! checks everything and reports a specific error instead of crashing
//! (CLAUDE rule 17). A rejected map never reaches the GPU or the BVH.

const std = @import("std");
const assert = std.debug.assert;

const additions = @import("addition.zig");
const figure = @import("figure.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const geom = @import("comptime.zig");
const carve = @import("carve.zig");
const primitives = @import("primitives.zig");

const Vertex = geom.Vertex;

/// A brush's surface color class. There are no textures: the bake writes
/// the id into each vertex's `normal.w` (otherwise zero padding), and the
/// opaque shader picks the color from a fixed palette, so a material
/// costs no bytes, no draw calls, and no texture reads. Mirror's Edge
/// style: almost everything is plain white, and color marks meaning.
pub const Material = enum(u8) {
    /// Off-white walls, grey floors, glowing ceiling.
    plain = 0,
    /// Yellow: the path up (arrows on ramps, ledges), like Mirror's Edge runner
    /// vision. Not its red, which here means the other team.
    runner = 1,
    /// Blue: the west team's side, where the player starts offline.
    west = 2,
    /// Red: the east team's side.
    east = 3,
};

comptime {
    // `gfx/shaders.zig` `MATERIAL_ALBEDO` has exactly this many entries.
    assert(@typeInfo(Material).@"enum".field_names.len == 4);
    assert(@backingInt(Material.plain) == 0);
}

/// One brush as data. Every field is a plain value so a description can
/// come from code, a file, or a network message alike.
pub const BrushDesc = union(enum) {
    box: struct { min: math.Vec3, max: math.Vec3, material: Material = .plain },
    /// `center` is the base centre, matching `geom.cylinder`.
    cylinder: struct { center: math.Vec3, radius: f32, height: f32, segments: u32, material: Material = .plain },
    wedge: struct { min: math.Vec3, max: math.Vec3, rising_axis: geom.RisingAxis, material: Material = .plain },
    /// Half an elliptical ring standing on `center.z`, spanning x and
    /// `width` deep in y. The radii measure the opening.
    arch: Arch,
    /// A solid box with tunnels, doorways and windows cut out of it.
    carved: carve.Wall,
};

pub const Arch = struct {
    center: math.Vec3,
    radius_x: f32,
    radius_z: f32,
    thickness: f32,
    width: f32,
    segments: u32,
    material: Material = .plain,

    /// Point on the inner (0) or outer (1) curve at the near or far face.
    fn point(self: *const Arch, segment: u32, outer: f32, far: f32) math.Vec3 {
        assert(segment <= self.segments);
        const angle = std.math.pi * @as(f32, @floatFromInt(segment)) / @as(f32, @floatFromInt(self.segments));
        const grow = outer * self.thickness;
        return self.center.add(math.Vec3.init(
            (self.radius_x + grow) * @cos(angle),
            (far - 0.5) * self.width,
            (self.radius_z + grow) * @sin(angle),
        ));
    }

    /// Unit normal of the ellipse, pointing away from the opening.
    fn outward(self: *const Arch, segment: u32) math.Vec3 {
        assert(segment <= self.segments);
        const angle = std.math.pi * @as(f32, @floatFromInt(segment)) / @as(f32, @floatFromInt(self.segments));
        return math.Vec3.init(@cos(angle) / self.radius_x, 0, @sin(angle) / self.radius_z).normalize();
    }

    /// The four sides of one segment, each wound counter-clockwise from
    /// outside: outer curve, inner curve, near face, far face.
    pub fn quads(self: *const Arch, segment: u32) [4][4]Vertex {
        assert(segment < self.segments);
        const next = segment + 1;
        const a = self.outward(segment);
        const b = self.outward(next);
        const near = math.Vec3.init(0, -1, 0);
        const far = math.Vec3.init(0, 1, 0);
        return .{
            .{
                .{ .position = self.point(segment, 1, 0), .normal = a }, .{ .position = self.point(segment, 1, 1), .normal = a },
                .{ .position = self.point(next, 1, 1), .normal = b },    .{ .position = self.point(next, 1, 0), .normal = b },
            },
            .{
                .{ .position = self.point(segment, 0, 0), .normal = a.neg() }, .{ .position = self.point(next, 0, 0), .normal = b.neg() },
                .{ .position = self.point(next, 0, 1), .normal = b.neg() },    .{ .position = self.point(segment, 0, 1), .normal = a.neg() },
            },
            .{
                .{ .position = self.point(segment, 0, 0), .normal = near }, .{ .position = self.point(segment, 1, 0), .normal = near },
                .{ .position = self.point(next, 1, 0), .normal = near },    .{ .position = self.point(next, 0, 0), .normal = near },
            },
            .{
                .{ .position = self.point(segment, 0, 1), .normal = far }, .{ .position = self.point(next, 0, 1), .normal = far },
                .{ .position = self.point(next, 1, 1), .normal = far },    .{ .position = self.point(segment, 1, 1), .normal = far },
            },
        };
    }
};

/// A whole map as data. Mirrors `geom.BakeConfig` with descriptions in
/// place of pre-built brushes.
pub const MapDesc = struct {
    brushes: []const BrushDesc,
    /// Each one metre above the floor it belongs to, whatever the height of
    /// that floor (`figure.SPAWN_ABOVE_FLOOR_M`).
    spawns: []const math.Vec3,
    sun_dir: math.Vec3,
    zones: []const geom.Zone = &.{},
    /// Optional facing per spawn (radians); empty or one per spawn.
    spawn_yaws: []const f32 = &.{},
    look: Look = .plain,
    /// Columns of air that carry people up (`core/updraft.zig`).
    updrafts: []const math.AABB = &.{},
    /// Whoever's centre sinks below this height dies, on a map that people
    /// can fall off. Null for one that they cannot, where a way off is a
    /// mistake in the map.
    death_below: ?f32 = null,
    /// What the director can change during play.
    parts: []const Part = &.{},
    /// Slots for things added during play (`geom/addition.zig`). The first
    /// brush must be a floor to hide them in, with its top at zero.
    additions: u32 = 0,
};

/// Something on a map that changes during play, such as a bridge that
/// splits or a wall that rises. Each part changes on its own.
pub const Part = struct {
    /// Written like a zone's name, because a language model reads it too.
    name: []const u8,
    /// The first is how the map is built.
    states: []const State,
    pieces: []const Piece,
};

pub const State = struct {
    name: []const u8,
    /// What it means for play, in a few words for a commander.
    note: []const u8,
    /// Zone whose holder this state drives out, if any.
    breaks: ?[]const u8 = null,
    /// Zone this state gives cover or a way into, if any.
    helps: ?[]const u8 = null,
};

/// Brushes that slide together, described where they are as built.
pub const Piece = struct {
    /// Where they stand from there, for each state after the first.
    offsets: []const math.Vec3,
    brushes: []const BrushDesc,
    /// Which way it slides people off its top while it moves: a unit vector
    /// along the floor, or zero for a piece that carries them.
    sheds: math.Vec3 = math.Vec3.zero,
};

pub fn pieceCount(desc: *const MapDesc) u32 {
    assert(desc.parts.len <= limits.MAX_MAP_PARTS);
    var count: u32 = desc.additions;
    for (desc.parts) |part| count += @intCast(part.pieces.len);
    assert(count <= limits.MAX_MAP_PIECES);
    return count;
}

/// How a map is drawn. It never changes what a player can touch.
pub const Look = enum {
    /// The baked mesh as it is, lit without shadows.
    plain,
    /// Bevels, sun shadows and the city around the roof.
    rooftop,
    /// The same, with the lamps and floor markings of that one map.
    skyline,
    /// Flat inks under a low sun, with wheat (`maps/hog_field.zig`).
    field,

    /// Whether the map is drawn as a roof in the city.
    pub fn outdoors(self: Look) bool {
        return switch (self) {
            .plain, .field => false,
            .rooftop, .skyline => true,
        };
    }
};

pub const BakeError = error{
    NoBrushes,
    NoSpawns,
    TooManyBrushes,
    TooManySpawns,
    TooManyZones,
    TooManyVertices,
    TooManyIndices,
    TooManyCuts,
    TooManyPieces,
    TooManyParts,
    TooManyUpdrafts,
    BadPart,
    NonFiniteCoordinate,
    OutOfExtent,
    DegenerateBrush,
    BadSegments,
    BadSunDir,
    BadSpawnYaws,
    BadZoneName,
    DuplicateZoneName,
    SpawnOutsideMap,
    ZoneOutsideMap,
    UpdraftOutsideMap,
    /// Deaths start at a height where people stand when they come to life.
    DeadlySpawn,
};

/// Fixed-capacity output of `bake`. ~25 MiB (16 MiB of vertices), so it
/// is always heap-allocated with `gpa.create` before the sentinel arms
/// (CLAUDE rules 2, 14). `map`'s slices point into the arrays above it,
/// so the pool must outlive every reader of `map`.
pub const MapPool = struct {
    vertices: [limits.MAX_DRAW_VERTICES]Vertex,
    indices: [limits.MAX_DRAW_INDICES]u32,
    spawns: [limits.MAX_MAP_SPAWNS]math.Vec3,
    spawn_yaws: [limits.MAX_MAP_SPAWNS]f32,
    zones: [limits.MAX_MAP_ZONES]geom.Zone,
    zone_names: [limits.MAX_MAP_ZONES][limits.MAX_ZONE_NAME_BYTES]u8,
    pieces: [limits.MAX_MAP_PIECES]geom.Piece,
    updrafts: [limits.MAX_MAP_UPDRAFTS]math.AABB,
    carver: carve.Carver,
    map: geom.BakedMap,
};

const MAX_CYLINDER_SEGMENTS: u32 = 64;
const MIN_CYLINDER_SEGMENTS: u32 = 3;

comptime {
    // Wedge and box counts are the fixed-size mesh array lengths; pin
    // them so `brushCounts` and the emitters cannot disagree.
    assert(@typeInfo(@FieldType(geom.BoxMesh, "vertices")).array.len == 24);
    assert(@typeInfo(@FieldType(geom.WedgeMesh, "vertices")).array.len == 18);
}

/// Vertex and index counts one brush emits. A carved wall's counts are
/// only known once it is carved, so it has none here.
fn brushCounts(brush: BrushDesc) ?carve.Counts {
    const counts: carve.Counts = switch (brush) {
        .carved => return null,
        .box => .{ .vertices = 24, .indices = 36 },
        .wedge => .{ .vertices = 18, .indices = 24 },
        // Both feet stand on another brush, so they stay open.
        .arch => |a| .{ .vertices = a.segments * 16, .indices = a.segments * 24 },
        .cylinder => |c| .{
            .vertices = primitives.cylinderVertexCount(c.segments),
            .indices = primitives.cylinderIndexCount(c.segments),
        },
    };
    assert(counts.vertices > 0);
    assert(counts.indices % 3 == 0);
    return counts;
}

// =============================================================================
// Validation (untrusted input → specific error)
// =============================================================================

fn validatePoint(point: math.Vec3) BakeError!void {
    const coords = [3]f32{ point.x(), point.y(), point.z() };
    for (coords) |coord| {
        if (!std.math.isFinite(coord)) return error.NonFiniteCoordinate;
        if (@abs(coord) > limits.MAX_MAP_EXTENT_M) return error.OutOfExtent;
    }
    assert(std.math.isFinite(point.x()));
    assert(@abs(point.z()) <= limits.MAX_MAP_EXTENT_M);
}

/// Both corners valid and `min < max` on every axis (non-degenerate).
fn validateCorners(min: math.Vec3, max: math.Vec3) BakeError!void {
    try validatePoint(min);
    try validatePoint(max);
    if (min.x() < max.x()) {} else return error.DegenerateBrush;
    if (min.y() < max.y()) {} else return error.DegenerateBrush;
    if (min.z() < max.z()) {} else return error.DegenerateBrush;
    assert(min.x() < max.x());
    assert(min.z() < max.z());
}

pub fn validateBrush(brush: BrushDesc) BakeError!void {
    switch (brush) {
        .box => |b| try validateCorners(b.min, b.max),
        .wedge => |w| try validateCorners(w.min, w.max),
        .arch => |a| {
            if (a.segments < MIN_CYLINDER_SEGMENTS) return error.BadSegments;
            if (a.segments > MAX_CYLINDER_SEGMENTS) return error.BadSegments;
            for ([_]f32{ a.radius_x, a.radius_z, a.thickness, a.width }) |size| {
                if (!std.math.isFinite(size)) return error.NonFiniteCoordinate;
                if (size > 0) {} else return error.DegenerateBrush;
            }
            const reach = math.Vec3.init(a.radius_x + a.thickness, a.width * 0.5, a.radius_z + a.thickness);
            try validatePoint(a.center);
            try validatePoint(a.center.add(reach));
            try validatePoint(a.center.sub(reach));
        },
        .carved => |wall| {
            try validateCorners(wall.min, wall.max);
            if (wall.cuts.len > limits.MAX_WALL_CUTS) return error.TooManyCuts;
            for (wall.cuts) |cut| {
                try validateCorners(cut.min, cut.max);
                if (!std.math.isFinite(cut.rise)) return error.NonFiniteCoordinate;
                if (cut.rise >= 0 and cut.rise <= cut.max.z() - cut.min.z()) {} else return error.DegenerateBrush;
            }
        },
        .cylinder => |c| {
            if (c.segments < MIN_CYLINDER_SEGMENTS) return error.BadSegments;
            if (c.segments > MAX_CYLINDER_SEGMENTS) return error.BadSegments;
            if (!std.math.isFinite(c.radius)) return error.NonFiniteCoordinate;
            if (!std.math.isFinite(c.height)) return error.NonFiniteCoordinate;
            if (c.radius > 0 and c.height > 0) {} else return error.DegenerateBrush;
            const offset = math.Vec3.init(c.radius, c.radius, c.height);
            try validatePoint(c.center);
            try validatePoint(c.center.add(offset));
            try validatePoint(c.center.sub(offset));
        },
    }
}

/// Zone names are short lowercase identifiers (`mid`, `b_ramp`): they
/// appear in bot orders and LLM prompts, so a strict alphabet keeps
/// them unambiguous and prompt-safe.
fn validateZoneName(name: []const u8) BakeError!void {
    if (name.len == 0) return error.BadZoneName;
    if (name.len > limits.MAX_ZONE_NAME_BYTES) return error.BadZoneName;
    for (name) |char| {
        const valid = (char >= 'a' and char <= 'z') or (char >= '0' and char <= '9') or char == '_';
        if (!valid) return error.BadZoneName;
    }
    assert(name.len > 0);
    assert(name.len <= limits.MAX_ZONE_NAME_BYTES);
}

fn validateZones(zones: []const geom.Zone) BakeError!void {
    if (zones.len > limits.MAX_MAP_ZONES) return error.TooManyZones;
    for (zones, 0..) |zone, zone_index| {
        try validateZoneName(zone.name);
        try validateCorners(zone.bounds_min, zone.bounds_max);
        for (zones[0..zone_index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, zone.name)) return error.DuplicateZoneName;
        }
    }
    assert(zones.len <= limits.MAX_MAP_ZONES);
}

fn validateParts(desc: *const MapDesc) BakeError!void {
    if (desc.parts.len > limits.MAX_MAP_PARTS) return error.TooManyParts;
    var brush_total = desc.brushes.len;
    var piece_total: usize = 0;
    for (desc.parts, 0..) |*part, index| {
        try validateZoneName(part.name);
        for (desc.parts[0..index]) |*earlier| if (std.mem.eql(u8, earlier.name, part.name)) return error.BadPart;
        if (part.pieces.len == 0) return error.BadPart;
        try validateStates(desc, part);
        piece_total += part.pieces.len;
        for (part.pieces) |*piece| {
            if (piece.brushes.len == 0) return error.NoBrushes;
            brush_total += piece.brushes.len;
            if (piece.offsets.len + 1 != part.states.len) return error.BadPart;
            for (piece.offsets) |offset| try validatePoint(offset);
            try validatePoint(piece.sheds);
            const sheds = piece.sheds.length();
            if (sheds != 0 and @abs(sheds - 1) > 1e-3) return error.BadPart;
            for (piece.brushes) |brush| try validateBrush(brush);
        }
    }
    if (desc.additions > limits.MAX_ADDITIONS) return error.TooManyPieces;
    if (desc.additions > 0) {
        // They come and go with the stage, which only maps with parts have.
        if (desc.parts.len == 0) return error.BadPart;
        const floor = if (desc.brushes[0] == .box) desc.brushes[0].box else return error.BadPart;
        if (floor.max.z() != 0 or floor.min.z() > -0.2) return error.BadPart;
    }
    if (piece_total + desc.additions > limits.MAX_MAP_PIECES) return error.TooManyPieces;
    if (brush_total > limits.MAX_MAP_BRUSHES) return error.TooManyBrushes;
}

fn validateStates(desc: *const MapDesc, part: *const Part) BakeError!void {
    if (part.states.len < 2 or part.states.len > limits.MAX_PART_STATES) return error.BadPart;
    for (part.states, 0..) |*state, index| {
        try validateZoneName(state.name);
        for (part.states[0..index]) |*earlier| if (std.mem.eql(u8, earlier.name, state.name)) return error.BadPart;
        for ([_]?[]const u8{ state.breaks, state.helps }) |named| {
            const wanted = named orelse continue;
            for (desc.zones) |zone| {
                if (std.mem.eql(u8, zone.name, wanted)) break;
            } else return error.BadPart;
        }
    }
    assert(part.states.len >= 2);
    assert(part.states.len <= limits.MAX_PART_STATES);
}

/// Every check that does not need the baked geometry. `bake` runs this
/// before writing a single vertex, so the pools are never half-written
/// by a map that would be rejected anyway.
pub fn validate(desc: *const MapDesc) BakeError!void {
    if (desc.brushes.len == 0) return error.NoBrushes;
    if (desc.brushes.len > limits.MAX_MAP_BRUSHES) return error.TooManyBrushes;
    if (desc.spawns.len == 0) return error.NoSpawns;
    if (desc.spawns.len > limits.MAX_MAP_SPAWNS) return error.TooManySpawns;

    try validatePoint(desc.sun_dir);
    if (@abs(desc.sun_dir.lengthSquared() - 1.0) < 1e-3) {} else return error.BadSunDir;

    var vertex_total: u64 = 0;
    var index_total: u64 = 0;
    for (desc.brushes) |brush| {
        try validateBrush(brush);
        // `bake` checks a carved wall's size as it carves.
        const counts = brushCounts(brush) orelse continue;
        vertex_total += counts.vertices;
        index_total += counts.indices;
    }
    if (vertex_total > limits.MAX_VERTICES_TOTAL) return error.TooManyVertices;
    if (index_total > limits.MAX_INDICES_TOTAL) return error.TooManyIndices;

    for (desc.spawns) |spawn| try validatePoint(spawn);
    if (desc.death_below) |height| {
        if (!std.math.isFinite(height)) return error.NonFiniteCoordinate;
        if (@abs(height) > limits.MAX_MAP_EXTENT_M) return error.OutOfExtent;
        for (desc.spawns) |spawn| {
            if (figure.standingAt(spawn).z() > height) {} else return error.DeadlySpawn;
        }
    }
    if (desc.spawn_yaws.len != 0 and desc.spawn_yaws.len != desc.spawns.len) return error.BadSpawnYaws;
    for (desc.spawn_yaws) |yaw| {
        if (!std.math.isFinite(yaw)) return error.BadSpawnYaws;
    }
    try validateZones(desc.zones);
    try validateParts(desc);
    if (desc.updrafts.len > limits.MAX_MAP_UPDRAFTS) return error.TooManyUpdrafts;
    for (desc.updrafts) |column| try validateCorners(column.min, column.max);

    assert(vertex_total <= limits.MAX_VERTICES_TOTAL);
    assert(index_total <= limits.MAX_INDICES_TOTAL);
}

// =============================================================================
// Emission
// =============================================================================

/// The baked map with its ways up painted on: arrows on ramps, a square under
/// each lift. For drawing only: the paint goes into the pool behind the map,
/// so collision never sees it.
pub fn paintWaysUp(pool: *MapPool, desc: *const MapDesc) BakeError!geom.Brush {
    var vertex_count: u32 = @intCast(pool.map.vertices.len);
    var index_count: u32 = @intCast(pool.map.indices.len);
    assert(vertex_count > 0);
    for (desc.brushes) |brush| {
        if (brush != .wedge) continue;
        const ramp = brush.wedge;
        for (0..limits.MAX_RAMP_ARROWS) |index| {
            const arms = geom.rampArrow(ramp.min, ramp.max, ramp.rising_axis, @intCast(index)) orelse break;
            for (&arms) |*arm| try paint(pool, &vertex_count, &index_count, arm);
        }
    }
    for (desc.updrafts) |*column| try paint(pool, &vertex_count, &index_count, &geom.updraftPad(column));
    assert(index_count % 3 == 0);
    return .{ .vertices = pool.vertices[0..vertex_count], .indices = pool.indices[0..index_count] };
}

fn paint(pool: *MapPool, vertex_count: *u32, index_count: *u32, quad: *const [4]Vertex) BakeError!void {
    assert(vertex_count.* >= pool.map.vertices.len);
    assert(index_count.* >= pool.map.indices.len);
    if (vertex_count.* + quad.len > pool.vertices.len) return error.TooManyVertices;
    if (index_count.* + 6 > pool.indices.len) return error.TooManyIndices;
    var painted = quad.*;
    for (&painted) |*vertex| vertex.normal.v[3] = @floatFromInt(@backingInt(Material.runner));
    copyMesh(&pool.vertices, &pool.indices, vertex_count, index_count, &painted, &.{ 0, 1, 2, 0, 2, 3 });
}

/// Append one brush at the running offsets. Indices are shifted by the
/// brush's first vertex so the merged blob indexes correctly. The caller
/// validated the brush; only a map with carved walls can still overflow.
fn emitBrush(
    carver: *carve.Carver,
    vertices: []Vertex,
    indices: []u32,
    vertex_offset: *u32,
    index_offset: *u32,
    brush: BrushDesc,
) BakeError!void {
    const base = vertex_offset.*;
    assert(base <= vertices.len);
    if (brushCounts(brush)) |counts| {
        if (base + counts.vertices > vertices.len) return error.TooManyVertices;
        if (index_offset.* + counts.indices > indices.len) return error.TooManyIndices;
    }
    switch (brush) {
        .box => |b| {
            const brush_mesh = geom.boxMesh(b.min, b.max);
            copyMesh(vertices, indices, vertex_offset, index_offset, &brush_mesh.vertices, &brush_mesh.indices);
        },
        .wedge => |w| {
            const brush_mesh = geom.wedgeMesh(w.min, w.max, w.rising_axis);
            copyMesh(vertices, indices, vertex_offset, index_offset, &brush_mesh.vertices, &brush_mesh.indices);
        },
        .arch => |a| for (0..a.segments) |segment| {
            for (a.quads(@intCast(segment))) |quad| {
                copyMesh(vertices, indices, vertex_offset, index_offset, &quad, &.{ 0, 1, 2, 0, 2, 3 });
            }
        },
        .carved => |*wall| {
            const counts = try carver.carve(wall, vertices[base..], indices[index_offset.*..]);
            for (indices[index_offset.*..][0..counts.indices]) |*index| index.* += base;
            vertex_offset.* += counts.vertices;
            index_offset.* += counts.indices;
        },
        .cylinder => |c| {
            var cos_lon: [MAX_CYLINDER_SEGMENTS + 1]f32 = undefined;
            var sin_lon: [MAX_CYLINDER_SEGMENTS + 1]f32 = undefined;
            const table_len = c.segments + 1;
            primitives.buildLongitudeTable(c.segments, cos_lon[0..table_len], sin_lon[0..table_len]);
            primitives.appendCappedCylinder(
                vertices,
                indices,
                vertex_offset,
                index_offset,
                c.segments,
                cos_lon[0..table_len],
                sin_lon[0..table_len],
                c.center.x(),
                c.center.y(),
                c.radius,
                c.center.z(),
                c.center.z() + c.height,
            );
        },
    }
    if (brushCounts(brush)) |counts| assert(vertex_offset.* == base + counts.vertices);

    const material: Material = switch (brush) {
        inline else => |payload| payload.material,
    };
    stampMaterial(vertices[base..vertex_offset.*], material);
}

/// Write the material id into `normal.w` of a brush's vertices. Every
/// generator leaves that lane 0 (`Vec3.init`), so `.plain` is a no-op
/// in value and the stamp only colors non-plain brushes.
fn stampMaterial(brush_vertices: []Vertex, material: Material) void {
    assert(brush_vertices.len > 0);
    const id: f32 = @floatFromInt(@backingInt(material));
    for (brush_vertices) |*vertex| {
        assert(vertex.normal.v[3] == 0);
        vertex.normal.v[3] = id;
    }
}

/// Copy a brush-local mesh (indices relative to its own first vertex)
/// into the merged arrays, shifting indices by the current vertex
/// offset. Cylinders skip this: `appendCappedCylinder` already writes
/// absolute indices from the running offset.
fn copyMesh(
    vertices: []Vertex,
    indices: []u32,
    vertex_offset: *u32,
    index_offset: *u32,
    source_vertices: []const Vertex,
    source_indices: []const u32,
) void {
    assert(vertex_offset.* + source_vertices.len <= vertices.len);
    assert(index_offset.* + source_indices.len <= indices.len);

    const base = vertex_offset.*;
    @memcpy(vertices[base..][0..source_vertices.len], source_vertices);
    for (source_indices, 0..) |source_index, i| {
        assert(source_index < source_vertices.len);
        indices[index_offset.* + i] = source_index + base;
    }
    vertex_offset.* += @intCast(source_vertices.len);
    index_offset.* += @intCast(source_indices.len);
}

fn computeBounds(vertices: []const Vertex) math.AABB {
    assert(vertices.len > 0);
    var bounds = math.AABB.fromPoint(vertices[0].position);
    for (vertices[1..]) |vertex| bounds = bounds.expand(vertex.position);
    assert(bounds.min.x() <= bounds.max.x());
    assert(bounds.min.z() <= bounds.max.z());
    return bounds;
}

fn containsPoint(bounds: math.AABB, point: math.Vec3) bool {
    assert(bounds.min.x() <= bounds.max.x());
    assert(bounds.min.y() <= bounds.max.y());
    if (point.x() < bounds.min.x() or point.x() > bounds.max.x()) return false;
    if (point.y() < bounds.min.y() or point.y() > bounds.max.y()) return false;
    if (point.z() < bounds.min.z() or point.z() > bounds.max.z()) return false;
    return true;
}

/// Copy spawns, lifts and zones (names included) into the pool so the baked
/// map owns everything it points at; the description may be transient.
fn copyPlacement(pool: *MapPool, desc: *const MapDesc) void {
    assert(desc.spawns.len <= limits.MAX_MAP_SPAWNS);
    assert(desc.zones.len <= limits.MAX_MAP_ZONES);

    @memcpy(pool.spawns[0..desc.spawns.len], desc.spawns);
    @memcpy(pool.spawn_yaws[0..desc.spawn_yaws.len], desc.spawn_yaws);
    @memcpy(pool.updrafts[0..desc.updrafts.len], desc.updrafts);
    for (desc.zones, 0..) |zone, i| {
        const name_buffer = &pool.zone_names[i];
        @memset(name_buffer, 0); // CLAUDE rule 21: no stale bytes after the name.
        @memcpy(name_buffer[0..zone.name.len], zone.name);
        pool.zones[i] = .{
            .name = name_buffer[0..zone.name.len],
            .bounds_min = zone.bounds_min,
            .bounds_max = zone.bounds_max,
        };
    }
}

/// States a part does not have stay as built, so none is left undefined.
pub fn stateOffsets(piece: *const Piece) [limits.MAX_PART_STATES]math.Vec3 {
    assert(piece.offsets.len > 0);
    assert(piece.offsets.len < limits.MAX_PART_STATES);
    var offsets: [limits.MAX_PART_STATES]math.Vec3 = @splat(math.Vec3.zero);
    @memcpy(offsets[1..][0..piece.offsets.len], piece.offsets);
    return offsets;
}

/// Lay out the empty slots for additions behind the pieces of the parts.
/// Returns how many there are.
fn bakeSlots(pool: *MapPool, desc: *const MapDesc, first_piece: u32, vertex_offset: *u32, index_offset: *u32) BakeError!u32 {
    assert(first_piece + desc.additions <= pool.pieces.len);
    for (0..desc.additions) |slot| {
        const floor = desc.brushes[0].box;
        const first_vertex = vertex_offset.*;
        const first_index = index_offset.*;
        for (0..limits.MAX_ADDITION_BLOCKS) |block| {
            const brush = additions.parked(.{ .min = floor.min, .max = floor.max }, @intCast(slot), @intCast(block));
            try emitBrush(&pool.carver, &pool.vertices, pool.indices[0..limits.MAX_INDICES_TOTAL], vertex_offset, index_offset, brush);
        }
        assert(vertex_offset.* - first_vertex == additions.SLOT_VERTICES);
        pool.pieces[first_piece + slot] = .{
            .part = @intCast(limits.MAX_MAP_PARTS + slot),
            .offsets = @splat(math.Vec3.zero),
            .first_vertex = first_vertex,
            .vertex_count = vertex_offset.* - first_vertex,
            .first_index = first_index,
            .index_count = index_offset.* - first_index,
        };
    }
    return desc.additions;
}

/// Validate `desc`, expand it into `pool`, and return the baked map.
/// Runs once at init; on error the pool contents are unspecified and
/// must not be used. The returned pointer lives as long as `pool`.
pub fn bake(pool: *MapPool, desc: *const MapDesc) BakeError!*const geom.BakedMap {
    try validate(desc);

    var vertex_offset: u32 = 0;
    var index_offset: u32 = 0;
    for (desc.brushes) |brush| {
        try emitBrush(&pool.carver, &pool.vertices, pool.indices[0..limits.MAX_INDICES_TOTAL], &vertex_offset, &index_offset, brush);
    }
    const fixed_vertices = vertex_offset;
    var piece_count: u32 = 0;
    for (desc.parts, 0..) |*part, part_index| for (part.pieces) |*piece| {
        const first_vertex = vertex_offset;
        const first_index = index_offset;
        for (piece.brushes) |brush| {
            try emitBrush(&pool.carver, &pool.vertices, pool.indices[0..limits.MAX_INDICES_TOTAL], &vertex_offset, &index_offset, brush);
        }
        pool.pieces[piece_count] = .{
            .part = @intCast(part_index),
            .offsets = stateOffsets(piece),
            .sheds = piece.sheds,
            .first_vertex = first_vertex,
            .vertex_count = vertex_offset - first_vertex,
            .first_index = first_index,
            .index_count = index_offset - first_index,
        };
        piece_count += 1;
    };
    piece_count += try bakeSlots(pool, desc, piece_count, &vertex_offset, &index_offset);
    if (vertex_offset - fixed_vertices > limits.MAX_PIECE_VERTICES) return error.TooManyVertices;
    const vertices = pool.vertices[0..vertex_offset];
    const indices = pool.indices[0..index_offset];
    for (indices) |index| assert(index < vertex_offset);

    // Post-bake checks need the geometry's bounds (§6.5).
    var bounds = computeBounds(vertices);
    for (pool.pieces[0..piece_count]) |piece| {
        const built = computeBounds(vertices[piece.first_vertex..][0..piece.vertex_count]);
        for (piece.offsets) |offset| bounds = bounds.expand(built.min.add(offset)).expand(built.max.add(offset));
    }
    for (desc.spawns) |spawn| {
        if (!containsPoint(bounds, spawn)) return error.SpawnOutsideMap;
    }
    for (desc.zones) |zone| {
        if (!containsPoint(bounds, zone.bounds_min)) return error.ZoneOutsideMap;
        if (!containsPoint(bounds, zone.bounds_max)) return error.ZoneOutsideMap;
    }
    for (desc.updrafts) |column| {
        if (!containsPoint(bounds, column.min)) return error.UpdraftOutsideMap;
        if (!containsPoint(bounds, column.max)) return error.UpdraftOutsideMap;
    }

    copyPlacement(pool, desc);
    pool.map = .{
        .vertices = vertices,
        .indices = indices,
        .spawns = pool.spawns[0..desc.spawns.len],
        .sun_dir = desc.sun_dir,
        .bounds_min = bounds.min,
        .bounds_max = bounds.max,
        .zones = pool.zones[0..desc.zones.len],
        .spawn_yaws = pool.spawn_yaws[0..desc.spawn_yaws.len],
        .pieces = pool.pieces[0..piece_count],
        .updrafts = pool.updrafts[0..desc.updrafts.len],
        .death_below = desc.death_below,
    };
    assert(pool.map.vertices.len == vertex_offset);
    return &pool.map;
}

/// Expand a description at comptime into a `.rodata` map, through the
/// same per-shape emitters `bake` uses. An invalid description is a
/// build error here, since the data is part of the source.
pub fn comptimeBake(comptime desc: MapDesc) geom.BakedMap {
    @setEvalBranchQuota(1_000_000);
    comptime validate(&desc) catch |err| @compileError("invalid map: " ++ @errorName(err));
    comptime if (desc.parts.len > 0) @compileError("moving pieces bake at startup only");
    comptime if (desc.updrafts.len > 0) @compileError("lifts bake at startup only");
    comptime if (desc.death_below != null) @compileError("maps to fall off bake at startup only");

    comptime var brushes: [desc.brushes.len]geom.Brush = undefined;
    inline for (desc.brushes, 0..) |brush, i| {
        brushes[i] = switch (brush) {
            .box => |b| geom.box(b.min, b.max),
            .wedge => |w| geom.wedge(w.min, w.max, w.rising_axis),
            .arch => @compileError("arches bake at startup only"),
            .carved => @compileError("carved walls bake at startup only"),
            .cylinder => |c| geom.cylinder(c.center, c.radius, c.height, c.segments),
        };
    }
    const brushes_const = brushes;
    return geom.bake(.{
        .brushes = &brushes_const,
        .spawns = desc.spawns,
        .sun_dir = desc.sun_dir,
        .zones = desc.zones,
        .spawn_yaws = desc.spawn_yaws,
    });
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

const test_desc: MapDesc = .{
    .brushes = &.{
        .{ .box = .{ .min = math.Vec3.init(-8, -6, -0.5), .max = math.Vec3.init(8, 6, 0) } },
        .{ .wedge = .{ .min = math.Vec3.init(-4, -2, 0), .max = math.Vec3.init(-1, 2, 1), .rising_axis = .x } },
        .{ .wedge = .{ .min = math.Vec3.init(1, -2, 0), .max = math.Vec3.init(3, 1, 2), .rising_axis = .y } },
        .{ .cylinder = .{ .center = math.Vec3.init(5, 3, 0), .radius = 0.75, .height = 3, .segments = 12 } },
    },
    .spawns = &.{ math.Vec3.init(-6, 0, 1), math.Vec3.init(6, -4, 1) },
    .sun_dir = math.Vec3.init(0.3, 0.4, -0.866),
    .zones = &.{
        .{ .name = "west", .bounds_min = math.Vec3.init(-8, -6, 0), .bounds_max = math.Vec3.init(0, 6, 3) },
        .{ .name = "b_ramp", .bounds_min = math.Vec3.init(1, -2, 0), .bounds_max = math.Vec3.init(3, 1, 2) },
    },
};

test "bake: startup bake matches the comptime bake of the same description" {
    // Goal: the two paths share emitters, so a map baked at init must be
    // indistinguishable from the `.rodata` map. Method: bake one mixed
    // description both ways and compare every vertex, index, spawn and
    // zone; boxes and wedges must match bit-for-bit, cylinder trig to
    // within float rounding between comptime and runtime `@cos`.
    const expected = comptime comptimeBake(test_desc);
    const pool = try testing.allocator.create(MapPool);
    defer testing.allocator.destroy(pool);
    const actual = try bake(pool, &test_desc);

    try testing.expectEqualSlices(u32, expected.indices, actual.indices);
    try testing.expectEqual(expected.vertices.len, actual.vertices.len);
    for (expected.vertices, actual.vertices) |e, a| {
        for (0..3) |axis| {
            try testing.expectApproxEqAbs(e.position.v[axis], a.position.v[axis], 1e-5);
            try testing.expectApproxEqAbs(e.normal.v[axis], a.normal.v[axis], 1e-5);
        }
    }
    // The non-cylinder prefix (24 + 18 + 18 vertices) is exact.
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected.vertices[0..60]), std.mem.sliceAsBytes(actual.vertices[0..60]));
    try testing.expectEqual(expected.spawns.len, actual.spawns.len);
    try testing.expectEqual(@as(usize, 2), actual.zones.len);
    try testing.expectEqualStrings("b_ramp", actual.zones[1].name);
    try testing.expectEqual(expected.bounds_max.x(), actual.bounds_max.x());
}

test "bake: zone names are copied, so the description may be transient" {
    // A data-file or LLM producer frees its buffer after bake; the map
    // must not point into it.
    var name_buffer = "mid".*;
    const zones = [_]geom.Zone{.{ .name = &name_buffer, .bounds_min = math.Vec3.init(-1, -1, 0), .bounds_max = math.Vec3.init(1, 1, 0.5) }};
    var desc = test_desc;
    desc.zones = &zones;

    const pool = try testing.allocator.create(MapPool);
    defer testing.allocator.destroy(pool);
    const map = try bake(pool, &desc);
    name_buffer = "xxx".*;
    try testing.expectEqualStrings("mid", map.zones[0].name);
}

test "bake: each brush's material lands in its own vertices' normal.w" {
    // The shader colors a surface by `normal.w`, so a material that
    // misses its range, or bleeds into the next brush, paints the wrong
    // geometry. Three brushes with distinct materials, each of a
    // different kind (the cylinder takes a separate emit path), must
    // each read back exactly their own id over exactly their vertices.
    var desc = test_desc;
    desc.brushes = &.{
        .{ .box = .{ .min = math.Vec3.init(-8, -6, -0.5), .max = math.Vec3.init(8, 6, 0) } },
        .{ .wedge = .{ .min = math.Vec3.init(-4, -2, 0), .max = math.Vec3.init(-1, 2, 1), .rising_axis = .x, .material = .runner } },
        .{ .cylinder = .{ .center = math.Vec3.init(5, 3, 0), .radius = 0.75, .height = 3, .segments = 12, .material = .east } },
    };
    const pool = try testing.allocator.create(MapPool);
    defer testing.allocator.destroy(pool);
    const map = try bake(pool, &desc);

    const expected = [_]Material{ .plain, .runner, .east };
    var start: u32 = 0;
    for (desc.brushes, expected) |brush, material| {
        const count = brushCounts(brush).?.vertices;
        for (map.vertices[start..][0..count]) |vertex| {
            try testing.expectEqual(@as(f32, @floatFromInt(@backingInt(material))), vertex.normal.v[3]);
        }
        start += count;
    }
    try testing.expectEqual(map.vertices.len, start);
}

test "bake: invalid descriptions are rejected with a specific error" {
    // Each case breaks exactly one rule of an otherwise valid map, so a
    // validator that checks the wrong thing returns the wrong error.
    const pool = try testing.allocator.create(MapPool);
    defer testing.allocator.destroy(pool);
    const nan = std.math.nan(f32);
    const Case = struct { brush: ?BrushDesc = null, spawn: ?math.Vec3 = null, zone: ?geom.Zone = null, sun: ?math.Vec3 = null, expected: BakeError };
    const cases = [_]Case{
        .{ .brush = .{ .box = .{ .min = math.Vec3.init(1, 0, 0), .max = math.Vec3.init(1, 1, 1) } }, .expected = error.DegenerateBrush },
        .{ .brush = .{ .box = .{ .min = math.Vec3.init(nan, 0, 0), .max = math.Vec3.init(1, 1, 1) } }, .expected = error.NonFiniteCoordinate },
        .{ .brush = .{ .box = .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 5000) } }, .expected = error.OutOfExtent },
        .{ .brush = .{ .cylinder = .{ .center = math.Vec3.init(0, 0, 0), .radius = 1, .height = 1, .segments = 2 } }, .expected = error.BadSegments },
        .{ .brush = .{ .cylinder = .{ .center = math.Vec3.init(0, 0, 0), .radius = 0, .height = 1, .segments = 8 } }, .expected = error.DegenerateBrush },
        .{ .brush = .{ .carved = .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1), .cuts = &@as([limits.MAX_WALL_CUTS + 1]carve.Cut, @splat(.{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1) })) } }, .expected = error.TooManyCuts },
        .{ .brush = .{ .carved = .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 1), .cuts = &.{.{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 0.5), .rise = 0.6 }} } }, .expected = error.DegenerateBrush },
        .{ .spawn = math.Vec3.init(100, 0, 1), .expected = error.SpawnOutsideMap },
        .{ .zone = .{ .name = "west", .bounds_min = math.Vec3.init(0, 0, 0), .bounds_max = math.Vec3.init(1, 1, 1) }, .expected = error.DuplicateZoneName },
        .{ .zone = .{ .name = "Mid", .bounds_min = math.Vec3.init(0, 0, 0), .bounds_max = math.Vec3.init(1, 1, 1) }, .expected = error.BadZoneName },
        .{ .zone = .{ .name = "far", .bounds_min = math.Vec3.init(0, 0, 0), .bounds_max = math.Vec3.init(50, 1, 1) }, .expected = error.ZoneOutsideMap },
        .{ .sun = math.Vec3.init(0, 0, -2), .expected = error.BadSunDir },
    };
    for (cases) |case| {
        var brushes: [5]BrushDesc = undefined;
        @memcpy(brushes[0..4], test_desc.brushes);
        var spawns = [_]math.Vec3{ test_desc.spawns[0], test_desc.spawns[1] };
        var zones: [3]geom.Zone = undefined;
        @memcpy(zones[0..2], test_desc.zones);
        var desc = test_desc;
        if (case.brush) |b| {
            brushes[4] = b;
            desc.brushes = &brushes;
        }
        if (case.spawn) |s| {
            spawns[1] = s;
            desc.spawns = &spawns;
        }
        if (case.zone) |z| {
            zones[2] = z;
            desc.zones = &zones;
        }
        if (case.sun) |s| desc.sun_dir = s;
        try testing.expectError(case.expected, bake(pool, &desc));
    }
    const Lift = struct { column: math.AABB, expected: BakeError };
    for ([_]Lift{
        .{ .column = .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 0) }, .expected = error.DegenerateBrush },
        .{ .column = .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, nan, 1) }, .expected = error.NonFiniteCoordinate },
        .{ .column = .{ .min = math.Vec3.init(0, 0, 0), .max = math.Vec3.init(1, 1, 9) }, .expected = error.UpdraftOutsideMap },
    }) |case| {
        var desc = test_desc;
        desc.updrafts = &.{case.column};
        try testing.expectError(case.expected, bake(pool, &desc));
    }
    var windy = test_desc;
    windy.updrafts = &@as([limits.MAX_MAP_UPDRAFTS + 1]math.AABB, @splat(.{ .min = math.Vec3.zero, .max = math.Vec3.init(1, 1, 1) }));
    try testing.expectError(error.TooManyUpdrafts, bake(pool, &windy));

    var empty = test_desc;
    empty.brushes = &.{};
    try testing.expectError(error.NoBrushes, bake(pool, &empty));

    // One yaw for two spawns: must be empty or one per spawn.
    var short_yaws = test_desc;
    short_yaws.spawn_yaws = &.{0.5};
    try testing.expectError(error.BadSpawnYaws, bake(pool, &short_yaws));
}

test "bake: an arch stops shots at its ring and lets them through its opening" {
    // Trace the baked triangles, so a wrong radius or an inside-out side
    // shows up as a shot that hits the wrong thing. The radii differ so
    // swapped axes fail too.
    const accel = @import("../core/bvh.zig");
    const v = math.Vec3.init;
    const pool = try testing.allocator.create(MapPool);
    defer testing.allocator.destroy(pool);

    const tree = try testing.allocator.create(accel.Bvh);
    defer testing.allocator.destroy(tree);

    const map = try bake(pool, &.{
        .brushes = &.{.{ .arch = .{ .center = v(0, 0, 0), .radius_x = 6, .radius_z = 3, .thickness = 0.5, .width = 1, .segments = 48 } }},
        .spawns = &.{v(0, 0, 1)},
        .sun_dir = v(0, 0, -1),
    });
    accel.initInPlace(tree);
    accel.buildFromMesh(tree, map.vertices, map.indices);
    for (0..map.indices.len / 3) |triangle| {
        const a = map.vertices[map.indices[triangle * 3]];
        const b = map.vertices[map.indices[triangle * 3 + 1]];
        const c = map.vertices[map.indices[triangle * 3 + 2]];
        const area = b.position.sub(a.position).cross(c.position.sub(a.position));
        try testing.expect(area.dot(a.normal) > 0);
    }
    const down = accel.traceRay(tree, math.Ray.init(v(0.1, 0, 9), v(0, 0, -1)), 20);
    try testing.expectApproxEqAbs(@as(f32, 5.5), down.t, 0.02);
    try testing.expect(accel.traceRay(tree, math.Ray.init(v(0.1, -5, 3.2), v(0, 1, 0)), 20).hit);
    try testing.expect(!accel.traceRay(tree, math.Ray.init(v(0.1, -5, 2.9), v(0, 1, 0)), 20).hit);
    try testing.expect(!accel.traceRay(tree, math.Ray.init(v(5.5, -5, 0.9), v(0, 1, 0)), 20).hit);
}
