//! Map bake from brush *descriptions* — docs/MILESTONE_MAPS.md §7 step 4.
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

const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const geom = @import("comptime.zig");
const primitives = @import("primitives.zig");

const Vertex = geom.Vertex;

/// One brush as data. Every field is a plain value so a description can
/// come from code, a file, or a network message alike.
pub const BrushDesc = union(enum) {
    box: struct { min: math.Vec3, max: math.Vec3 },
    /// `center` is the base centre, matching `geom.cylinder`.
    cylinder: struct { center: math.Vec3, radius: f32, height: f32, segments: u32 },
    wedge: struct { min: math.Vec3, max: math.Vec3, rising_axis: geom.RisingAxis },
};

/// A whole map as data. Mirrors `geom.BakeConfig` with descriptions in
/// place of pre-built brushes.
pub const MapDesc = struct {
    brushes: []const BrushDesc,
    spawns: []const math.Vec3,
    sun_dir: math.Vec3,
    zones: []const geom.Zone = &.{},
    /// Optional facing per spawn (radians); empty or one per spawn.
    spawn_yaws: []const f32 = &.{},
};

pub const BakeError = error{
    NoBrushes,
    NoSpawns,
    TooManyBrushes,
    TooManySpawns,
    TooManyZones,
    TooManyVertices,
    TooManyIndices,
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
};

/// Fixed-capacity output of `bake`. ~10 MiB (8 MiB of vertices), so it
/// is always heap-allocated with `gpa.create` before the sentinel arms
/// (CLAUDE rules 2, 14). `map`'s slices point into the arrays above it,
/// so the pool must outlive every reader of `map`.
pub const MapPool = struct {
    vertices: [limits.MAX_VERTICES_TOTAL]Vertex,
    indices: [limits.MAX_INDICES_TOTAL]u32,
    spawns: [limits.MAX_MAP_SPAWNS]math.Vec3,
    spawn_yaws: [limits.MAX_MAP_SPAWNS]f32,
    zones: [limits.MAX_MAP_ZONES]geom.Zone,
    zone_names: [limits.MAX_MAP_ZONES][limits.MAX_ZONE_NAME_BYTES]u8,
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

/// Vertex and index counts one brush emits.
const Counts = struct { vertices: u32, indices: u32 };

fn brushCounts(brush: BrushDesc) Counts {
    const counts: Counts = switch (brush) {
        .box => .{ .vertices = 24, .indices = 36 },
        .wedge => .{ .vertices = 18, .indices = 24 },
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

fn validateBrush(brush: BrushDesc) BakeError!void {
    switch (brush) {
        .box => |b| try validateCorners(b.min, b.max),
        .wedge => |w| try validateCorners(w.min, w.max),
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
        const counts = brushCounts(brush);
        vertex_total += counts.vertices;
        index_total += counts.indices;
    }
    if (vertex_total > limits.MAX_VERTICES_TOTAL) return error.TooManyVertices;
    if (index_total > limits.MAX_INDICES_TOTAL) return error.TooManyIndices;

    for (desc.spawns) |spawn| try validatePoint(spawn);
    if (desc.spawn_yaws.len != 0 and desc.spawn_yaws.len != desc.spawns.len) return error.BadSpawnYaws;
    for (desc.spawn_yaws) |yaw| {
        if (!std.math.isFinite(yaw)) return error.BadSpawnYaws;
    }
    try validateZones(desc.zones);

    assert(vertex_total > 0);
    assert(index_total <= limits.MAX_INDICES_TOTAL);
}

// =============================================================================
// Emission
// =============================================================================

/// Append one brush at the running offsets. Indices are shifted by the
/// brush's first vertex so the merged blob indexes correctly. The caller
/// validated the brush and sized the arrays, so this cannot fail.
fn emitBrush(
    vertices: []Vertex,
    indices: []u32,
    vertex_offset: *u32,
    index_offset: *u32,
    brush: BrushDesc,
) void {
    const counts = brushCounts(brush);
    assert(vertex_offset.* + counts.vertices <= vertices.len);
    assert(index_offset.* + counts.indices <= indices.len);

    const base = vertex_offset.*;
    switch (brush) {
        .box => |b| {
            const brush_mesh = geom.boxMesh(b.min, b.max);
            copyMesh(vertices, indices, vertex_offset, index_offset, &brush_mesh.vertices, &brush_mesh.indices);
        },
        .wedge => |w| {
            const brush_mesh = geom.wedgeMesh(w.min, w.max, w.rising_axis);
            copyMesh(vertices, indices, vertex_offset, index_offset, &brush_mesh.vertices, &brush_mesh.indices);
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
    assert(vertex_offset.* == base + counts.vertices);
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

/// Copy spawns and zones (names included) into the pool so the baked
/// map owns everything it points at; the description may be transient.
fn copyPlacement(pool: *MapPool, desc: *const MapDesc) void {
    assert(desc.spawns.len <= limits.MAX_MAP_SPAWNS);
    assert(desc.zones.len <= limits.MAX_MAP_ZONES);

    @memcpy(pool.spawns[0..desc.spawns.len], desc.spawns);
    @memcpy(pool.spawn_yaws[0..desc.spawn_yaws.len], desc.spawn_yaws);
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

/// Validate `desc`, expand it into `pool`, and return the baked map.
/// Runs once at init; on error the pool contents are unspecified and
/// must not be used. The returned pointer lives as long as `pool`.
pub fn bake(pool: *MapPool, desc: *const MapDesc) BakeError!*const geom.BakedMap {
    try validate(desc);

    var vertex_offset: u32 = 0;
    var index_offset: u32 = 0;
    for (desc.brushes) |brush| {
        emitBrush(&pool.vertices, &pool.indices, &vertex_offset, &index_offset, brush);
    }
    const vertices = pool.vertices[0..vertex_offset];
    const indices = pool.indices[0..index_offset];
    for (indices) |index| assert(index < vertex_offset);

    // Post-bake checks need the geometry's bounds (§6.5).
    const bounds = computeBounds(vertices);
    for (desc.spawns) |spawn| {
        if (!containsPoint(bounds, spawn)) return error.SpawnOutsideMap;
    }
    for (desc.zones) |zone| {
        if (!containsPoint(bounds, zone.bounds_min)) return error.ZoneOutsideMap;
        if (!containsPoint(bounds, zone.bounds_max)) return error.ZoneOutsideMap;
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

    comptime var brushes: [desc.brushes.len]geom.Brush = undefined;
    inline for (desc.brushes, 0..) |brush, i| {
        brushes[i] = switch (brush) {
            .box => |b| geom.box(b.min, b.max),
            .wedge => |w| geom.wedge(w.min, w.max, w.rising_axis),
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
    var empty = test_desc;
    empty.brushes = &.{};
    try testing.expectError(error.NoBrushes, bake(pool, &empty));

    // One yaw for two spawns: must be empty or one per spawn.
    var short_yaws = test_desc;
    short_yaws.spawn_yaws = &.{0.5};
    try testing.expectError(error.BadSpawnYaws, bake(pool, &short_yaws));
}
