//! Static-mesh GPU buffers -- Phase 6.1.
//!
//! `StaticMesh` wraps three `MTLBuffer` handles in unified memory:
//!   * `vertex_buffer`: position + normal, 32 B per vertex,
//!                      mirrors `[]const core.mesh.Vertex`.
//!   * `ao_buffer`:     per-vertex AO, 4 B per vertex,
//!                      mirrors `[]const f32` from `geom/ao.zig`.
//!   * `index_buffer`:  triangle indices, 4 B each (uint32),
//!                      mirrors `[]const u32`.
//!
//! Why one mesh, no atlas / batching
//! ---------------------------------
//! Phase 6.1 ships exactly one mesh: the comptime-baked box map.
//! The renderer issues one indexed draw against it. Phase 6.2's
//! render graph keeps this shape -- the mesh is bound, not copied,
//! per pass. Phase 7 will add another `StaticMesh` for first-person
//! weapon viewmodels (a separate buffer set, same shape).
//!
//! Why `StorageModeShared` and not `StorageModeManaged` / `Private`
//! ----------------------------------------------------------------
//! Apple Silicon has unified CPU/GPU memory. `Shared` puts the
//! buffer in a region directly addressable by both CPU and GPU --
//! no synchronisation cost on submit, no copy. `Managed` is for
//! discrete GPUs (Intel / AMD on macOS) where the driver maintains
//! both a CPU- and GPU-side copy. `Private` is GPU-only and would
//! require a staging buffer + blit-encoder upload at init, which is
//! pointless for ~5 KiB of data.
//!
//! Why one upload at init, not zero-copy via `bytesNoCopy`
//! -------------------------------------------------------
//! `newBufferWithBytesNoCopy:length:options:deallocator:` exists and
//! would let us reuse the `.rodata` slices directly -- truly zero
//! copies. It requires page-aligned data (4096 B on macOS), which
//! our 16-aligned `.rodata` slices are not. We could pad the comptime
//! bake to page-align, but the v1 box map's three buffers total
//! ~6 KiB; the one-time init copy is in microseconds. Defer the
//! `bytesNoCopy` optimisation to Phase 7 when maps grow past ~1 MiB.
//!
//! Lifetime
//! --------
//! The `MTLBuffer` handles are +1 retain when produced by
//! `newBufferWithBytes:`. We hold them for the engine's lifetime;
//! the process exit releases them via the runtime's normal teardown.
//! Phase 6 doesn't grow a `StaticMesh.deinit` because Metal cleanup
//! at frame zero (where our resources outlive the device) hasn't
//! been needed yet -- Phase 6.3's hot-reload will revisit.

const std = @import("std");
const assert = std.debug.assert;

const geom = @import("../geom/comptime.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const mesh = @import("../core/mesh.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");

// =============================================================================
// StaticMesh
// =============================================================================

/// Three `MTLBuffer` handles + per-mesh metadata. Sized in bytes
/// because the renderer never reaches back to the source slices --
/// once uploaded, the GPU is the source of truth.
pub const StaticMesh = struct {
    /// `MTLBuffer` of `[Vertex]` -- bind at MSL `[[buffer(0)]]`.
    vertex_buffer: objc.Id,
    /// `MTLBuffer` of `[f32]` -- bind at MSL `[[buffer(1)]]`.
    ao_buffer: objc.Id,
    /// `MTLBuffer` of `[u32]` -- pass to `drawIndexedPrimitives:`.
    index_buffer: objc.Id,
    /// Number of indices in `index_buffer`. Matches the source
    /// `indices.len`. Bound by `MAX_DRAW_INDICES`.
    index_count: u32,
    /// Number of vertices in `vertex_buffer`. Matches both
    /// `vertices.len` and `ao_values.len` -- they're parallel arrays.
    vertex_count: u32,
    /// `MTLBuffer` of `[2]f32` -- each vertex's sky and bounce light with
    /// the pieces slid out. Null for meshes whose shader has no pieces.
    moved_buffer: objc.Id = null,
    pieces: [limits.MAX_MAP_PIECES]geom.Piece = undefined,
    piece_count: u32 = 0,
};

/// Mirrors `motion` in `skyline.metal`: offset in xyz, phase in w.
const Motion = math.Vec4;
const MOTION_SLOT: c_ulong = 5;

comptime {
    // Pinned size keeps the engine struct's growth predictable.
    assert(@alignOf(StaticMesh) >= 8);
}

// =============================================================================
// Public API
// =============================================================================

/// Upload the three source buffers to GPU memory. Out-pointer per
/// CLAUDE rule 13. `noinline` per CLAUDE rule 14: the function pulls
/// in `objc_msgSend` glue from three different selectors and the
/// inlined version would bloat the caller's frame.
///
/// `device` is the `MTLDevice` from `platform/metal.zig`. The three
/// slices come from `maps.active.vertices`, `maps.active.indices`,
/// and `engine.ao.slice()` respectively; this function does not
/// retain pointers into them, so the source buffers can be freed
/// or moved after `initInPlace` returns (in our codebase they are
/// `.rodata` slices that never move).
pub noinline fn initInPlace(
    self: *StaticMesh,
    device: objc.Id,
    vertices: []const mesh.Vertex,
    indices: []const u32,
    ao_values: []const f32,
) void {
    // CLAUDE rule 3 -- assert each precondition separately.
    assert(device != null);
    assert(vertices.len > 0);
    assert(indices.len > 0);
    assert(indices.len % 3 == 0); // Triangles only.
    assert(ao_values.len == vertices.len);
    assert(vertices.len <= limits.MAX_DRAW_VERTICES);
    assert(indices.len <= limits.MAX_DRAW_INDICES);

    const new_buffer_with_bytes = objc.sel("newBufferWithBytes:length:options:");
    const shared: c_ulong = @backingInt(metal_api.MTLResourceOptions.storage_mode_shared);

    const vertex_bytes: c_ulong = @intCast(vertices.len * @sizeOf(mesh.Vertex));
    self.vertex_buffer = objc.msg(objc.Id, device, new_buffer_with_bytes, .{
        @as(?*const anyopaque, @ptrCast(vertices.ptr)),
        vertex_bytes,
        shared,
    });
    assert(self.vertex_buffer != null);

    const index_bytes: c_ulong = @intCast(indices.len * @sizeOf(u32));
    self.index_buffer = objc.msg(objc.Id, device, new_buffer_with_bytes, .{
        @as(?*const anyopaque, @ptrCast(indices.ptr)),
        index_bytes,
        shared,
    });
    assert(self.index_buffer != null);

    const ao_bytes: c_ulong = @intCast(ao_values.len * @sizeOf(f32));
    self.ao_buffer = objc.msg(objc.Id, device, new_buffer_with_bytes, .{
        @as(?*const anyopaque, @ptrCast(ao_values.ptr)),
        ao_bytes,
        shared,
    });
    assert(self.ao_buffer != null);

    self.vertex_count = @intCast(vertices.len);
    self.index_count = @intCast(indices.len);
    self.moved_buffer = null;
    self.piece_count = 0;
}

/// Tell the mesh which of its parts slide, and how it is lit once they
/// have. With no pieces `moved` is empty and never read.
pub fn attachPieces(self: *StaticMesh, device: objc.Id, pieces: []const geom.Piece, moved: []const [2]f32) void {
    assert(device != null);
    assert(pieces.len <= self.pieces.len);
    @memcpy(self.pieces[0..pieces.len], pieces);
    self.piece_count = @intCast(pieces.len);
    if (pieces.len == 0) {
        // Metal wants something bound even where the shader never looks.
        self.moved_buffer = self.ao_buffer;
        return;
    }
    assert(moved.len == self.vertex_count);
    self.moved_buffer = objc.msg(objc.Id, device, objc.sel("newBufferWithBytes:length:options:"), .{
        @as(?*const anyopaque, @ptrCast(moved.ptr)),
        @as(c_ulong, moved.len * @sizeOf([2]f32)),
        @as(c_ulong, @backingInt(metal_api.MTLResourceOptions.storage_mode_shared)),
    });
    assert(self.moved_buffer != null);
}

/// Draw a mesh with pieces: the fixed parts, then each piece where it is
/// at `phase` of its way out.
pub fn drawPieces(self: *const StaticMesh, encoder: objc.Id, phase: f32) void {
    assert(encoder != null);
    assert(phase >= 0);
    assert(phase <= 1);
    var from: u32 = 0;
    for (self.pieces[0..self.piece_count]) |piece| {
        assert(piece.first_index >= from);
        drawRange(self, encoder, from, piece.first_index - from, math.Vec4.init(0, 0, 0, phase));
        drawRange(self, encoder, piece.first_index, piece.index_count, math.Vec4.fromVec3(piece.shift.scale(phase), phase));
        from = piece.first_index + piece.index_count;
    }
    drawRange(self, encoder, from, self.index_count - from, math.Vec4.init(0, 0, 0, phase));
}

fn drawRange(self: *const StaticMesh, encoder: objc.Id, first_index: u32, index_count: u32, motion: Motion) void {
    assert(first_index + index_count <= self.index_count);
    assert(index_count % 3 == 0);
    if (index_count == 0) return;
    objc.msg(void, encoder, objc.sel("setVertexBytes:length:atIndex:"), .{ @as(?*const anyopaque, @ptrCast(&motion)), @as(c_ulong, @sizeOf(Motion)), MOTION_SLOT });
    objc.msg(void, encoder, objc.sel("drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLPrimitiveType.triangle)),
        @as(c_ulong, index_count),
        @as(c_ulong, @backingInt(metal_api.MTLIndexType.uint32)),
        self.index_buffer,
        @as(c_ulong, first_index * @sizeOf(u32)),
    });
}

/// Total bytes uploaded for diagnostics. Cheap (just adds three
/// `@sizeOf` products) but keeps the call site of the startup banner
/// from re-deriving the math.
pub fn bytesUploaded(self: *const StaticMesh) u32 {
    const v: u32 = self.vertex_count * @as(u32, @sizeOf(mesh.Vertex));
    const i: u32 = self.index_count * @as(u32, @sizeOf(u32));
    const a: u32 = self.vertex_count * @as(u32, @sizeOf(f32));
    return v + i + a;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "bytesUploaded sums vertex + index + ao byte counts" {
    // Pure arithmetic test -- no Metal device required. The buffer
    // fields are left undefined (we never inspect them).
    var m: StaticMesh = undefined;
    m.vertex_count = 144;
    m.index_count = 216;
    // 144 * 32 (vertex) + 216 * 4 (index) + 144 * 4 (ao)
    //   = 4608 + 864 + 576 = 6048 B
    try testing.expectEqual(@as(u32, 6048), bytesUploaded(&m));
}
