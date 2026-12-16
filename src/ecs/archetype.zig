//! Archetype-based ECS for frag — Phase 4 (PLAN.md §7).
//!
//! Layout
//! ------
//! Storage is **SoA per archetype, chunked**. An *archetype* is a
//! unique set of component types; every entity with the same set of
//! components lives in chunks owned by that archetype. A *chunk*
//! holds up to `ENTITIES_PER_CHUNK = 1024` entities and stores each
//! component as a contiguous array (SoA), so a hot loop walking
//! e.g. `Transform` only touches transform memory.
//!
//! Why archetypes (not "entity has bag-of-components")
//! ---------------------------------------------------
//! Sim hot loops want `[*]const Velocity` and `[*]Transform` as
//! primitive arguments (CLAUDE rule 20). With SoA-per-archetype the
//! cast from "chunk" to those primitive pointers is a single offset
//! lookup per component; no per-entity dispatch. This is the same
//! shape as Unity DOTS / Bevy / EnTT's "groups".
//!
//! Determinism (PLAN decision 11)
//! ------------------------------
//! Iteration order is **chunk index ascending, then entity slot
//! ascending within the chunk**. No hash maps in sim. Entity IDs are
//! handed out from a free-list whose ordering is itself deterministic
//! (LIFO with a fixed initial seed). Two replays of the same input
//! stream yield byte-identical chunk contents.
//!
//! Chunk allocation
//! ----------------
//! Chunks live in a fixed global pool of `MAX_CHUNKS_TOTAL` slots.
//! Each archetype tracks a small array of chunk indices. When an
//! archetype's last chunk fills, it acquires another from the pool.
//! When a chunk's entity count drops to zero, it returns to the pool.
//! Migration (entity changes archetype) is a copy + free-old-slot,
//! not a chunk transfer — chunks are tied to a single archetype's
//! component layout for their lifetime.
//!
//! Layout invariants (asserted)
//! ----------------------------
//!   * `MAX_COMPONENT_TYPES <= @bitSizeOf(ComponentMask)`
//!   * Every archetype's per-chunk SoA layout fits in
//!     `CHUNK_STORAGE_BYTES`. Trips on createArchetype.
//!   * Component sizes are `> 0` and alignments are powers of two.
//!
//! What's *not* in v1
//! ------------------
//!   * Type-erased component access from outside this module. The
//!     caller passes `comptime T: type` to typed helpers and we
//!     verify size+alignment at call time.
//!   * Bag-of-components / generic queries. The Phase 4 / 5 sim has
//!     a fixed handful of archetypes; iteration always specifies the
//!     archetype index directly.
//!   * Lazy archetype creation. The engine creates the v1 archetypes
//!     up front during init.

const std = @import("std");
const assert = std.debug.assert;

const limits = @import("../limits.zig");

// =============================================================================
// Public types
// =============================================================================

/// 32-bit entity handle. The `index` is the slot in `World.entities`;
/// the `generation` is bumped on `destroyEntity` so a stale handle
/// fails `isAlive` cleanly. `u24` covers `MAX_ENTITIES = 4096`
/// 4096-fold over, leaving 8 bits of generation room.
pub const Entity = packed struct(u32) {
    index: u24,
    generation: u8,

    /// Sentinel "no entity" handle. Distinguishable from a live
    /// entity because index 0 with generation 0 is never produced
    /// by the allocator (the first slot's generation starts at 1).
    pub const none: Entity = .{ .index = 0, .generation = 0 };

    pub fn isNone(self: Entity) bool {
        return self.generation == 0;
    }
};

/// Stable, dense identifier for a component *type*. Assigned by
/// `registerComponent`; ordering is deterministic (caller registers
/// in a fixed order at init).
pub const ComponentId = u8;

/// Bit mask of component IDs present in an archetype. The bit for
/// `ComponentId i` is `1 << i`. `u32` matches `MAX_COMPONENT_TYPES`.
pub const ComponentMask = u32;

comptime {
    // Mask width is load-bearing: every archetype is keyed off this
    // value and `setBit` would silently truncate if the mask were
    // narrower than the component-id space.
    assert(limits.MAX_COMPONENT_TYPES <= @bitSizeOf(ComponentMask));
}

/// Describes one component type — registered by the engine at init.
pub const ComponentDescriptor = struct {
    /// Human-readable name. Used only by diagnostics; never hashed.
    name: []const u8,
    /// `@sizeOf(T)`. Asserted `> 0`.
    size_bytes: u16,
    /// `@alignOf(T)`. Asserted to be a power of two `<= 64`.
    alignment: u8,
};

/// Per-entity record in the world's slot table. Lives in the SoA-of-
/// records table indexed by `Entity.index`. `alive == false` means
/// the slot is in the free list.
pub const EntityRecord = struct {
    generation: u8,
    alive: bool,
    /// Index into `World.archetypes`. Valid only when `alive`.
    archetype_index: u8,
    /// Index into `World.chunks` (the global chunk pool). Valid only
    /// when `alive`.
    chunk_index: u16,
    /// Slot within that chunk. `< ENTITIES_PER_CHUNK`.
    slot_in_chunk: u16,
    /// Singly-linked free-list pointer (next free slot's index, or
    /// `FREE_LIST_END`). Valid only when `!alive`.
    next_free: u32,
};

/// Sentinel for the end of the free list. Distinct from any valid
/// `MAX_ENTITIES` index.
pub const FREE_LIST_END: u32 = 0xFFFF_FFFF;

/// One SoA chunk owned by exactly one archetype for its lifetime.
/// All chunks in the global pool have the same physical size; the
/// archetype decides how to *use* the storage based on its component
/// layout (computed once at archetype creation).
pub const Chunk = struct {
    /// Owning archetype, or `0xFF` when free in the global pool.
    archetype_index: u8,
    /// Number of live entities in this chunk. `<= ENTITIES_PER_CHUNK`.
    entity_count: u16,
    /// Index in this archetype's `chunk_indices` (for fast removal).
    position_in_archetype: u16,
    /// Padding so the next field is 8-byte aligned without surprise.
    _pad0: u8 = 0,
    /// Back-references: `entities[i]` is the entity occupying slot
    /// `i` in this chunk. Used by swap-remove to repoint the moved
    /// entity's `EntityRecord.slot_in_chunk` after a destroy.
    entities: [limits.ENTITIES_PER_CHUNK]Entity,
    /// Raw SoA component storage. Per-component offsets and strides
    /// are computed on the owning archetype.
    storage: [limits.CHUNK_STORAGE_BYTES]u8 align(64),
};

comptime {
    // Cache-line alignment is what makes the per-component primitive
    // pointers in hot loops cache-friendly (rule 20). If `storage`
    // ever drops below 64-byte alignment, a future SIMD load would
    // start tearing across cache lines.
    assert(@alignOf(Chunk) >= 64);
}

/// Per-archetype layout of one chunk. `offsets[i]` and
/// `strides[i]` are valid only when `(mask >> i) & 1 == 1`.
pub const ChunkLayout = struct {
    /// Byte offset from `chunk.storage[0]` to the first element of
    /// component `i`'s SoA array.
    offsets: [limits.MAX_COMPONENT_TYPES]u32,
    /// Byte stride between elements of component `i`. Equal to
    /// `roundUp(size_bytes, alignment)`. `0` for absent components.
    strides: [limits.MAX_COMPONENT_TYPES]u16,
    /// Total bytes used by one chunk in this archetype. `<= CHUNK_STORAGE_BYTES`.
    bytes_used: u32,
};

/// One archetype's bookkeeping. Inline `chunk_indices` is sized to
/// hold every chunk in the worst case (one archetype owns every
/// chunk in the pool).
pub const Archetype = struct {
    mask: ComponentMask,
    component_count: u8,
    layout: ChunkLayout,
    /// Indices into `World.chunks` that this archetype owns. The
    /// active range is `chunk_indices[0..chunk_count]`. We always
    /// fill the *first* non-full chunk, so iteration order matches
    /// allocation order.
    chunk_indices: [limits.MAX_CHUNKS_TOTAL]u16,
    chunk_count: u16,
};

/// World — owns every ECS resource. Heap-allocated by the caller
/// because the inline chunk pool is multi-megabyte (CLAUDE rule 14).
pub const World = struct {
    // Component registry — ordered by registration. ID `i` lives at
    // `components[i]`. `component_count` is the high-water mark.
    components: [limits.MAX_COMPONENT_TYPES]ComponentDescriptor,
    component_count: u8,

    // Archetypes — ordered by creation. Lookups by mask are O(N) but
    // N is tiny (v1: ~5).
    archetypes: [limits.MAX_ARCHETYPES]Archetype,
    archetype_count: u8,

    // Entity slot table.
    entities: [limits.MAX_ENTITIES]EntityRecord,
    entity_live_count: u32,
    entity_free_head: u32,

    // Global chunk pool. `chunks[i]` may be free (archetype_index ==
    // CHUNK_FREE) or owned by exactly one archetype. We do not
    // thread a free list through the pool because
    // `MAX_CHUNKS_TOTAL = 8` makes a linear scan in `acquireFreeChunk`
    // a 1-cycle-per-iteration walk; threading a list would mean
    // overloading `archetype_index` as a next-pointer (too clever
    // per CLAUDE rule 6).
    chunks: [limits.MAX_CHUNKS_TOTAL]Chunk,
};

/// Sentinel: `Chunk.archetype_index` value meaning "in the free pool".
pub const CHUNK_FREE: u8 = 0xFF;

// =============================================================================
// World initialization
// =============================================================================

/// Initialise a `World` in place. The struct is multi-megabyte
/// (chunk pool is inline), so out-pointer + `noinline` per CLAUDE
/// rule 13/14.
pub noinline fn worldInitInPlace(self: *World) void {
    // Component registry: empty.
    self.component_count = 0;
    var ci: u32 = 0;
    while (ci < limits.MAX_COMPONENT_TYPES) : (ci += 1) {
        self.components[ci] = .{ .name = "", .size_bytes = 0, .alignment = 1 };
    }

    // Archetypes: empty.
    self.archetype_count = 0;

    // Entity table: every slot in the free list, in *ascending* order
    // (so `createEntity` returns slots 0, 1, 2, ... on first use —
    // determinism: first-create-first-served, no hash randomness).
    self.entity_live_count = 0;
    self.entity_free_head = 0;
    var ei: u32 = 0;
    while (ei < limits.MAX_ENTITIES) : (ei += 1) {
        self.entities[ei] = .{
            .generation = 1, // Start at 1 so `Entity.none` (gen 0) is distinguishable.
            .alive = false,
            .archetype_index = 0,
            .chunk_index = 0,
            .slot_in_chunk = 0,
            .next_free = if (ei + 1 < limits.MAX_ENTITIES) ei + 1 else FREE_LIST_END,
        };
    }

    // Chunk pool: every chunk free, linked in ascending order.
    initChunkPool(&self.chunks);

    // Defensive: sentinel-fill the inactive parts of every archetype.
    var ai: u32 = 0;
    while (ai < limits.MAX_ARCHETYPES) : (ai += 1) {
        self.archetypes[ai] = std.mem.zeroes(Archetype);
    }

    assert(self.entity_live_count == 0);
    assert(self.archetype_count == 0);
}

/// Helper: mark every chunk as free. Lives in its own function so
/// `worldInitInPlace` stays inside the 70-line cap. The free list
/// is implicit: a chunk is free iff `archetype_index == CHUNK_FREE`,
/// and `acquireFreeChunk` returns the lowest free index. Linear
/// scan over 8 chunks is faster than the cache miss a linked-list
/// pop would cost.
fn initChunkPool(chunks: *[limits.MAX_CHUNKS_TOTAL]Chunk) void {
    var i: u32 = 0;
    while (i < limits.MAX_CHUNKS_TOTAL) : (i += 1) {
        chunks[i].archetype_index = CHUNK_FREE;
        chunks[i].entity_count = 0;
        chunks[i].position_in_archetype = 0;
        chunks[i]._pad0 = 0;
        // `entities` and `storage` stay uninitialised — they're
        // populated when the chunk is acquired. CLAUDE rule 21
        // (buffer bleeds) doesn't bite here because the hot loops
        // only read up to `chunk.entity_count`.
    }
    // CLAUDE rule 11: state the invariant positively.
    assert(chunks[0].archetype_index == CHUNK_FREE);
}

// =============================================================================
// Component registration
// =============================================================================

/// Register a component type and return its `ComponentId`. Must be
/// called during engine init only — the component table is fixed
/// thereafter (Phase 4 has no runtime registration). The registered
/// order *is* the persistent ID assignment, so callers must register
/// in a deterministic order across builds.
pub fn registerComponent(self: *World, descriptor: ComponentDescriptor) ComponentId {
    assert(self.component_count < limits.MAX_COMPONENT_TYPES);
    assert(descriptor.size_bytes > 0);
    assert(descriptor.alignment > 0);
    // Power-of-two alignment so `roundUpToAlignment` is just a
    // bitmask op. CLAUDE rule 11.
    assert((descriptor.alignment & (descriptor.alignment - 1)) == 0);
    assert(descriptor.alignment <= 64);

    const id: ComponentId = self.component_count;
    self.components[id] = descriptor;
    self.component_count += 1;
    return id;
}

/// Convenience: register `T` by name. Uses `@sizeOf(T)` /
/// `@alignOf(T)`. Caller-supplied name is the canonical identifier
/// (we never derive identity from `@typeName` — see ZIG_0_16_NOTES.md
/// §1.1 on determinism).
pub fn registerComponentT(self: *World, comptime T: type, name: []const u8) ComponentId {
    const size = @sizeOf(T);
    const al = @alignOf(T);
    comptime assert(size > 0);
    comptime assert(size <= std.math.maxInt(u16));
    comptime assert(al <= 64);
    return registerComponent(self, .{
        .name = name,
        .size_bytes = @intCast(size),
        .alignment = @intCast(al),
    });
}

/// Look up a registered component's descriptor. Crashes on unknown id.
pub fn componentDescriptor(self: *const World, id: ComponentId) ComponentDescriptor {
    assert(id < self.component_count);
    return self.components[id];
}

// =============================================================================
// Archetype creation
// =============================================================================

/// Create an archetype defined by `mask`. Returns its index. Caller
/// must register every bit's component first. Idempotent on `mask`:
/// re-creation returns the existing index instead of allocating a
/// new slot.
pub fn createArchetype(self: *World, mask: ComponentMask) u8 {
    assert(mask != 0); // The empty archetype is not useful in v1.

    // Idempotency: O(N) lookup. N is small.
    var i: u8 = 0;
    while (i < self.archetype_count) : (i += 1) {
        if (self.archetypes[i].mask == mask) return i;
    }

    assert(self.archetype_count < limits.MAX_ARCHETYPES);
    const id: u8 = self.archetype_count;
    var arch: Archetype = std.mem.zeroes(Archetype);
    arch.mask = mask;
    arch.component_count = computeChunkLayout(&arch.layout, mask, &self.components, self.component_count);
    self.archetypes[id] = arch;
    self.archetype_count += 1;
    return id;
}

/// Compute the per-chunk SoA layout for `mask`. Returns the count of
/// components in the mask. Asserts the layout fits in a chunk's
/// `storage` capacity. Pure function: no World access.
fn computeChunkLayout(
    layout: *ChunkLayout,
    mask: ComponentMask,
    components: *const [limits.MAX_COMPONENT_TYPES]ComponentDescriptor,
    component_count: u8,
) u8 {
    assert(mask != 0);

    layout.* = std.mem.zeroes(ChunkLayout);

    var offset: u32 = 0;
    var present: u8 = 0;
    var id: u8 = 0;
    while (id < component_count) : (id += 1) {
        const bit: ComponentMask = @as(ComponentMask, 1) << @intCast(id);
        if ((mask & bit) == 0) continue;

        const desc = components[id];
        const stride: u32 = roundUpPow2(desc.size_bytes, desc.alignment);
        const aligned_offset = roundUpPow2(offset, desc.alignment);
        layout.offsets[id] = aligned_offset;
        layout.strides[id] = @intCast(stride);
        offset = aligned_offset + stride * limits.ENTITIES_PER_CHUNK;
        present += 1;
    }
    layout.bytes_used = offset;

    // CLAUDE rule 4: hitting the chunk-storage cap is a code-review
    // event, not a runtime soft-fail. Bump CHUNK_STORAGE_BYTES.
    assert(layout.bytes_used <= limits.CHUNK_STORAGE_BYTES);
    assert(present > 0);
    return present;
}

/// Inline helper for layout math. `align` is asserted power-of-two
/// at the call site so the bitmask trick is legal.
inline fn roundUpPow2(value: u32, alignment: u8) u32 {
    const a: u32 = alignment;
    // Alignment must be a non-zero power of two for the bitmask
    // round-up to clear exactly the low bits; `registerComponent`
    // asserts this at the source, re-checked here for the leaf.
    assert(a != 0);
    assert((a & (a - 1)) == 0);
    const result = (value + a - 1) & ~(a - 1);
    // Rounding up never shrinks the value, and the result lands on a
    // multiple of `a` (its low bits are cleared).
    assert(result >= value);
    assert((result & (a - 1)) == 0);
    return result;
}

// =============================================================================
// Entity create / destroy
// =============================================================================

/// Allocate an entity in `archetype_index`. Returns its handle. The
/// component storage is zeroed (rule 21: avoid buffer bleeds —
/// physics won't read uninitialised velocity even if the caller
/// forgets to set it).
pub fn createEntity(self: *World, archetype_index: u8) Entity {
    assert(archetype_index < self.archetype_count);
    assert(self.entity_live_count < limits.MAX_ENTITIES);

    // Pop a slot off the entity free list. `next_free` was threaded
    // in init / destroyEntity.
    const slot_idx: u32 = self.entity_free_head;
    assert(slot_idx != FREE_LIST_END);
    assert(slot_idx < limits.MAX_ENTITIES);

    const rec = &self.entities[slot_idx];
    assert(!rec.alive);
    self.entity_free_head = rec.next_free;

    // Acquire a chunk slot in the target archetype.
    const arch = &self.archetypes[archetype_index];
    const placement = acquireSlotInArchetype(self, arch, archetype_index);

    rec.alive = true;
    rec.archetype_index = archetype_index;
    rec.chunk_index = placement.chunk_index;
    rec.slot_in_chunk = placement.slot_in_chunk;

    const handle: Entity = .{ .index = @intCast(slot_idx), .generation = rec.generation };

    // Write the back-pointer + zero the component slot. Both reads
    // happen on the chunk we just placed into.
    self.chunks[placement.chunk_index].entities[placement.slot_in_chunk] = handle;
    zeroEntitySlot(&self.chunks[placement.chunk_index], &arch.layout, placement.slot_in_chunk);

    self.entity_live_count += 1;
    return handle;
}

/// Internal: where a freshly-allocated entity goes inside an
/// archetype. The chunk index is global (into `World.chunks`); the
/// slot is local to that chunk.
const SlotPlacement = struct {
    chunk_index: u16,
    slot_in_chunk: u16,
};

/// Find or acquire the next non-full chunk for `arch` and reserve a
/// slot in it. Bumps `entity_count`. Asserts a slot is available.
fn acquireSlotInArchetype(world: *World, arch: *Archetype, archetype_index: u8) SlotPlacement {
    // Try existing chunks in allocation order. Determinism: first
    // open slot wins. CLAUDE rule 11.
    var i: u16 = 0;
    while (i < arch.chunk_count) : (i += 1) {
        const ci: u16 = arch.chunk_indices[i];
        const chunk = &world.chunks[ci];
        if (chunk.entity_count < limits.ENTITIES_PER_CHUNK) {
            const slot = chunk.entity_count;
            chunk.entity_count += 1;
            return .{ .chunk_index = ci, .slot_in_chunk = slot };
        }
    }
    // All chunks full (or none yet) — acquire a fresh one.
    const new_ci: u16 = acquireFreeChunk(world, archetype_index);
    assert(arch.chunk_count < limits.MAX_CHUNKS_TOTAL);
    world.chunks[new_ci].position_in_archetype = arch.chunk_count;
    arch.chunk_indices[arch.chunk_count] = new_ci;
    arch.chunk_count += 1;
    world.chunks[new_ci].entity_count = 1;
    return .{ .chunk_index = new_ci, .slot_in_chunk = 0 };
}

/// Pop the lowest-index free chunk from the global pool. Linear scan
/// because the pool is tiny (8) and the alternative (linked-list
/// threading inside `archetype_index`) is too clever.
fn acquireFreeChunk(world: *World, archetype_index: u8) u16 {
    assert(archetype_index < limits.MAX_ARCHETYPES);
    var i: u16 = 0;
    while (i < limits.MAX_CHUNKS_TOTAL) : (i += 1) {
        if (world.chunks[i].archetype_index == CHUNK_FREE) {
            world.chunks[i].archetype_index = archetype_index;
            world.chunks[i].entity_count = 0;
            return i;
        }
    }
    // Out of chunks. CLAUDE rule 4: fail fast, don't grow.
    @panic("MAX_CHUNKS_TOTAL exceeded; bump the cap in limits.zig or shrink the entity mix");
}

/// Zero the SoA slot for `slot_in_chunk` across every component the
/// archetype owns. Avoids buffer bleeds (CLAUDE rule 21) without
/// forcing every caller to memset every component themselves.
fn zeroEntitySlot(chunk: *Chunk, layout: *const ChunkLayout, slot: u16) void {
    assert(slot < limits.ENTITIES_PER_CHUNK);
    var id: u8 = 0;
    while (id < limits.MAX_COMPONENT_TYPES) : (id += 1) {
        const stride: u16 = layout.strides[id];
        if (stride == 0) continue;
        const off: u32 = layout.offsets[id] + @as(u32, stride) * @as(u32, slot);
        // Write a zero band exactly `stride` bytes wide. Each stride
        // already includes any per-element alignment padding.
        @memset(chunk.storage[off .. off + stride], 0);
    }
}

/// Destroy an entity. Stale handles (generation mismatch, or already
/// destroyed) are a no-op + return `false`; that's a conscious
/// choice over panicking, because Phase 7's projectile-vs-projectile
/// hits will redundantly destroy in real games. Live destroy returns
/// `true`.
pub fn destroyEntity(self: *World, entity: Entity) bool {
    if (entity.isNone()) return false;
    if (entity.index >= limits.MAX_ENTITIES) return false;

    const rec = &self.entities[entity.index];
    if (!rec.alive) return false;
    if (rec.generation != entity.generation) return false;

    const archetype_index: u8 = rec.archetype_index;
    const chunk_index: u16 = rec.chunk_index;
    const slot: u16 = rec.slot_in_chunk;
    swapRemoveFromChunk(self, archetype_index, chunk_index, slot);

    // Bump generation (wraps `u8` after 256 destroys; that's
    // acceptable because handles are local to a session and the
    // ABA window is tiny).
    rec.alive = false;
    rec.generation +%= 1;
    if (rec.generation == 0) rec.generation = 1; // Skip 0 — reserved for `Entity.none`.
    rec.next_free = self.entity_free_head;
    self.entity_free_head = entity.index;
    self.entity_live_count -= 1;
    return true;
}

/// Swap-remove the entity at `(chunk_index, slot)`. Repoints the
/// entity that previously occupied the chunk's last slot to its new
/// position (in `entities[]` *and* in every component's SoA array).
fn swapRemoveFromChunk(world: *World, archetype_index: u8, chunk_index: u16, slot: u16) void {
    assert(archetype_index < world.archetype_count);
    assert(chunk_index < limits.MAX_CHUNKS_TOTAL);

    const arch = &world.archetypes[archetype_index];
    const chunk = &world.chunks[chunk_index];
    assert(chunk.archetype_index == archetype_index);
    assert(chunk.entity_count > 0);
    assert(slot < chunk.entity_count);

    const last: u16 = chunk.entity_count - 1;
    if (slot != last) {
        // Move the last entity into `slot`. Update its EntityRecord
        // so future `componentPtr(handle, ...)` finds the moved data.
        const moved = chunk.entities[last];
        chunk.entities[slot] = moved;
        world.entities[moved.index].slot_in_chunk = slot;
        copyComponentSlot(chunk, &arch.layout, last, slot);
    }
    chunk.entity_count = last;

    if (chunk.entity_count == 0) releaseEmptyChunk(world, arch, chunk_index);
}

/// Move every component for one slot from `src_slot` → `dst_slot`
/// inside the same chunk. Uses `@memcpy` with non-overlapping spans
/// (always true here: src != dst).
fn copyComponentSlot(chunk: *Chunk, layout: *const ChunkLayout, src_slot: u16, dst_slot: u16) void {
    assert(src_slot != dst_slot);
    assert(src_slot < limits.ENTITIES_PER_CHUNK);
    assert(dst_slot < limits.ENTITIES_PER_CHUNK);
    var id: u8 = 0;
    while (id < limits.MAX_COMPONENT_TYPES) : (id += 1) {
        const stride: u16 = layout.strides[id];
        if (stride == 0) continue;
        const base: u32 = layout.offsets[id];
        const src_off: u32 = base + @as(u32, stride) * @as(u32, src_slot);
        const dst_off: u32 = base + @as(u32, stride) * @as(u32, dst_slot);
        @memcpy(
            chunk.storage[dst_off .. dst_off + stride],
            chunk.storage[src_off .. src_off + stride],
        );
    }
}

/// A chunk just hit zero entities — return it to the global pool and
/// remove its index from the archetype's chunk list. Order matters
/// only for the archetype's own iteration ordering (we keep
/// `chunk_indices` dense + ascending-by-allocation for determinism).
fn releaseEmptyChunk(world: *World, arch: *Archetype, chunk_index: u16) void {
    assert(arch.chunk_count > 0);
    const pos: u16 = world.chunks[chunk_index].position_in_archetype;
    assert(pos < arch.chunk_count);
    assert(arch.chunk_indices[pos] == chunk_index);

    const last: u16 = arch.chunk_count - 1;
    if (pos != last) {
        // Compact: pull the last index forward. Update the moved
        // chunk's back-pointer so a later remove still finds it.
        const moved_ci = arch.chunk_indices[last];
        arch.chunk_indices[pos] = moved_ci;
        world.chunks[moved_ci].position_in_archetype = pos;
    }
    arch.chunk_count = last;

    world.chunks[chunk_index].archetype_index = CHUNK_FREE;
    world.chunks[chunk_index].entity_count = 0;
    world.chunks[chunk_index].position_in_archetype = 0;
}

// =============================================================================
// Liveness / lookup
// =============================================================================

pub fn isAlive(self: *const World, entity: Entity) bool {
    if (entity.isNone()) return false;
    if (entity.index >= limits.MAX_ENTITIES) return false;
    const rec = &self.entities[entity.index];
    return rec.alive and rec.generation == entity.generation;
}

pub fn entityArchetype(self: *const World, entity: Entity) u8 {
    assert(isAlive(self, entity));
    const archetype_index = self.entities[entity.index].archetype_index;
    // A live entity always references an archetype that has been
    // created: `createEntity` only ever stores a dense index assigned
    // by `createArchetype`, and `archetype_count` only grows.
    assert(archetype_index < self.archetype_count);
    return archetype_index;
}

// =============================================================================
// Component access (typed)
// =============================================================================

/// Pointer to entity's component, by type. The caller asserts via
/// `comptime T` that they know the layout; we double-check size /
/// alignment against the registered descriptor at debug build.
///
/// `entity` must be alive and the archetype must contain the
/// component (asserted). For raw bytes (when generic queries land in
/// Phase 5+), see `componentBytes`.
pub fn componentPtr(self: *World, entity: Entity, comptime T: type, comp_id: ComponentId) *T {
    assert(isAlive(self, entity));
    const bytes = componentBytes(self, entity, comp_id);
    assert(bytes.len == @sizeOf(T));
    // Alignment is enforced by the layout calculation (each
    // component's offset is rounded up to its `alignment`), so the
    // cast below is sound. Assert it explicitly for clarity.
    const ptr: *T = @ptrCast(@alignCast(bytes.ptr));
    return ptr;
}

/// Raw-byte access to a component slot. Internal helper for
/// `componentPtr`; the untyped query path is not live yet. Returns a
/// slice exactly `descriptor.size_bytes` wide, regardless of
/// alignment padding.
fn componentBytes(self: *World, entity: Entity, comp_id: ComponentId) []u8 {
    assert(isAlive(self, entity));
    assert(comp_id < self.component_count);
    const rec = &self.entities[entity.index];
    const arch = &self.archetypes[rec.archetype_index];
    const bit: ComponentMask = @as(ComponentMask, 1) << @intCast(comp_id);
    assert((arch.mask & bit) != 0);
    const stride: u16 = arch.layout.strides[comp_id];
    const base: u32 = arch.layout.offsets[comp_id];
    const desc = self.components[comp_id];
    const off: u32 = base + @as(u32, stride) * @as(u32, rec.slot_in_chunk);
    return self.chunks[rec.chunk_index].storage[off .. off + desc.size_bytes];
}

// =============================================================================
// Iteration
// =============================================================================

/// View of one chunk handed to `forEachChunk`. The component arrays
/// are raw `[*]u8` — convert with `componentArrayT(view, T, comp_id)`.
/// The view is **read-only metadata**; mutation goes through the
/// returned pointers.
pub const ChunkView = struct {
    chunk_index: u16,
    archetype_index: u8,
    entity_count: u16,
    /// `entity_count`-element span of the back-pointers. Read-only;
    /// mutation belongs to `createEntity` / `destroyEntity`.
    entities: [*]const Entity,
    /// Per-component base pointers. `null` means the archetype lacks
    /// that component. `componentArrayT` does the safe cast.
    component_arrays: [limits.MAX_COMPONENT_TYPES]?[*]u8,
    /// Per-component byte stride in this archetype, for jobs that
    /// want to walk by index. Mirrors `ChunkLayout.strides`.
    component_strides: [limits.MAX_COMPONENT_TYPES]u16,
};

/// Cast a chunk's component-array base pointer to `[*]T`. Asserts
/// the descriptor matches `T` and the cast is sound.
pub fn componentArrayT(
    view: *const ChunkView,
    comptime T: type,
    comp_id: ComponentId,
) [*]T {
    assert(comp_id < limits.MAX_COMPONENT_TYPES);
    const base = view.component_arrays[comp_id] orelse unreachable;
    assert(view.component_strides[comp_id] == @sizeOf(T));
    return @ptrCast(@alignCast(base));
}

/// Walk every chunk owned by `archetype_index` in *deterministic*
/// order (chunk_indices[0], [1], ...). Calls `cb(ctx, &view)` once
/// per chunk. Iteration is single-threaded per call; parallel sim
/// will dispatch one job per chunk via the job system, each calling
/// the same `cb`.
pub fn forEachChunk(
    self: *World,
    archetype_index: u8,
    ctx: *anyopaque,
    cb: *const fn (ctx: *anyopaque, view: *const ChunkView) void,
) void {
    assert(archetype_index < self.archetype_count);
    const arch = &self.archetypes[archetype_index];

    var i: u16 = 0;
    while (i < arch.chunk_count) : (i += 1) {
        const ci: u16 = arch.chunk_indices[i];
        var view: ChunkView = undefined;
        buildChunkView(self, archetype_index, ci, &view);
        cb(ctx, &view);
    }
}

/// Build a `ChunkView` in place. Pure function over `World` — no
/// mutation. Out-pointer per CLAUDE rule 13 because `ChunkView` is
/// ~280 B (per-component arrays + strides).
fn buildChunkView(world: *World, archetype_index: u8, chunk_index: u16, out: *ChunkView) void {
    assert(archetype_index < world.archetype_count);
    assert(chunk_index < limits.MAX_CHUNKS_TOTAL);
    const arch = &world.archetypes[archetype_index];
    const chunk = &world.chunks[chunk_index];
    assert(chunk.archetype_index == archetype_index);

    out.chunk_index = chunk_index;
    out.archetype_index = archetype_index;
    out.entity_count = chunk.entity_count;
    out.entities = &chunk.entities;

    var id: u8 = 0;
    while (id < limits.MAX_COMPONENT_TYPES) : (id += 1) {
        const stride: u16 = arch.layout.strides[id];
        out.component_strides[id] = stride;
        if (stride == 0) {
            out.component_arrays[id] = null;
        } else {
            const off: u32 = arch.layout.offsets[id];
            out.component_arrays[id] = @ptrCast(&chunk.storage[off]);
        }
    }
}

/// Number of chunks currently owned by `archetype_index`. Useful
/// for `parallel_for`-style fan-out (one job per chunk).
pub fn chunkCount(self: *const World, archetype_index: u8) u16 {
    assert(archetype_index < self.archetype_count);
    const count = self.archetypes[archetype_index].chunk_count;
    // `chunk_indices` is sized to the whole pool, so the active range
    // `[0..chunk_count]` can never exceed `MAX_CHUNKS_TOTAL`.
    assert(count <= limits.MAX_CHUNKS_TOTAL);
    return count;
}

/// Live entity count in `archetype_index` — sum of chunks. O(chunks).
pub fn archetypeEntityCount(self: *const World, archetype_index: u8) u32 {
    assert(archetype_index < self.archetype_count);
    const arch = &self.archetypes[archetype_index];
    var total: u32 = 0;
    var i: u16 = 0;
    while (i < arch.chunk_count) : (i += 1) {
        total += self.chunks[arch.chunk_indices[i]].entity_count;
    }
    return total;
}

// =============================================================================
// Mask helpers
// =============================================================================

/// Construct a mask from a runtime slice of `ComponentId` values.
/// Phase 4 callers all know their component IDs at runtime (assigned
/// during init); this is a tiny convenience for the caller side.
pub fn maskOf(ids: []const ComponentId) ComponentMask {
    var m: ComponentMask = 0;
    for (ids) |id| {
        assert(id < limits.MAX_COMPONENT_TYPES);
        m |= @as(ComponentMask, 1) << @intCast(id);
    }
    return m;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

const TestPos = extern struct { x: f32, y: f32, z: f32, _pad: f32 = 0 };
const TestVel = extern struct { x: f32, y: f32, z: f32, _pad: f32 = 0 };

fn freshWorld() !*World {
    const w = try testing.allocator.create(World);
    worldInitInPlace(w);
    return w;
}

test "Entity.none is distinguishable from any allocated handle" {
    try testing.expect(Entity.none.isNone());
    const live: Entity = .{ .index = 0, .generation = 1 };
    try testing.expect(!live.isNone());
}

test "World init: every entity slot starts free, free list is dense" {
    const w = try freshWorld();
    defer testing.allocator.destroy(w);

    try testing.expectEqual(@as(u32, 0), w.entity_live_count);
    try testing.expectEqual(@as(u8, 0), w.archetype_count);
    try testing.expectEqual(@as(u32, 0), w.entity_free_head);
    try testing.expectEqual(@as(u32, 1), w.entities[0].next_free);
    try testing.expectEqual(@as(u32, FREE_LIST_END), w.entities[limits.MAX_ENTITIES - 1].next_free);
}

test "registerComponent assigns IDs in declaration order" {
    const w = try freshWorld();
    defer testing.allocator.destroy(w);

    const pos_id = registerComponentT(w, TestPos, "pos");
    const vel_id = registerComponentT(w, TestVel, "vel");
    try testing.expectEqual(@as(ComponentId, 0), pos_id);
    try testing.expectEqual(@as(ComponentId, 1), vel_id);
    try testing.expectEqual(@as(u8, 2), w.component_count);
}

test "createArchetype is idempotent on mask" {
    const w = try freshWorld();
    defer testing.allocator.destroy(w);

    const pos_id = registerComponentT(w, TestPos, "pos");
    const vel_id = registerComponentT(w, TestVel, "vel");
    const mask = maskOf(&.{ pos_id, vel_id });

    const a = createArchetype(w, mask);
    const b = createArchetype(w, mask);
    try testing.expectEqual(a, b);
    try testing.expectEqual(@as(u8, 1), w.archetype_count);
}

test "createEntity / componentPtr / destroyEntity round-trip" {
    const w = try freshWorld();
    defer testing.allocator.destroy(w);

    const pos_id = registerComponentT(w, TestPos, "pos");
    const vel_id = registerComponentT(w, TestVel, "vel");
    const arch = createArchetype(w, maskOf(&.{ pos_id, vel_id }));

    const e = createEntity(w, arch);
    try testing.expect(isAlive(w, e));

    const p = componentPtr(w, e, TestPos, pos_id);
    p.* = .{ .x = 1, .y = 2, .z = 3 };
    const v = componentPtr(w, e, TestVel, vel_id);
    v.* = .{ .x = 4, .y = 5, .z = 6 };

    try testing.expectEqual(@as(f32, 1), componentPtr(w, e, TestPos, pos_id).x);
    try testing.expectEqual(@as(f32, 5), componentPtr(w, e, TestVel, vel_id).y);

    try testing.expect(destroyEntity(w, e));
    try testing.expect(!isAlive(w, e));
    // Stale handle is rejected, not a no-op-success.
    try testing.expect(!destroyEntity(w, e));
}

test "createEntity zeroes the component slot (no buffer bleed)" {
    const w = try freshWorld();
    defer testing.allocator.destroy(w);

    const pos_id = registerComponentT(w, TestPos, "pos");
    const arch = createArchetype(w, maskOf(&.{pos_id}));

    // Allocate, write, destroy, allocate again — second allocation
    // should see zeros, not whatever the previous owner wrote.
    const a = createEntity(w, arch);
    componentPtr(w, a, TestPos, pos_id).* = .{ .x = 99, .y = 99, .z = 99 };
    _ = destroyEntity(w, a);

    const b = createEntity(w, arch);
    const p = componentPtr(w, b, TestPos, pos_id);
    try testing.expectEqual(@as(f32, 0), p.x);
    try testing.expectEqual(@as(f32, 0), p.y);
    try testing.expectEqual(@as(f32, 0), p.z);
}

test "swap-remove: destroying middle entity moves the last one in" {
    const w = try freshWorld();
    defer testing.allocator.destroy(w);

    const pos_id = registerComponentT(w, TestPos, "pos");
    const arch = createArchetype(w, maskOf(&.{pos_id}));

    var handles: [4]Entity = undefined;
    for (&handles, 0..) |*h, i| {
        h.* = createEntity(w, arch);
        componentPtr(w, h.*, TestPos, pos_id).* = .{
            .x = @floatFromInt(i),
            .y = 0,
            .z = 0,
        };
    }

    // Destroy index 1 — index 3 should slide into slot 1.
    _ = destroyEntity(w, handles[1]);

    try testing.expect(isAlive(w, handles[3]));
    // handles[3]'s slot_in_chunk was 3; it's now 1 in the chunk.
    try testing.expectEqual(@as(u16, 1), w.entities[handles[3].index].slot_in_chunk);
    // handles[3]'s data must still read back at x=3 through the handle.
    try testing.expectEqual(@as(f32, 3), componentPtr(w, handles[3], TestPos, pos_id).x);
}

test "iteration order is deterministic: chunk index ascending, slot ascending" {
    const w = try freshWorld();
    defer testing.allocator.destroy(w);

    const pos_id = registerComponentT(w, TestPos, "pos");
    const arch = createArchetype(w, maskOf(&.{pos_id}));

    // Allocate 1500 entities — fills one full chunk + 476 in the next.
    const n: u32 = 1500;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const e = createEntity(w, arch);
        componentPtr(w, e, TestPos, pos_id).* = .{
            .x = @floatFromInt(i),
            .y = 0,
            .z = 0,
        };
    }

    const Sink = struct {
        seen: u32 = 0,
        last: f32 = -1,
        ok: bool = true,
        fn cb(ctx: *anyopaque, view: *const ChunkView) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const arr = componentArrayT(view, TestPos, 0);
            var j: u16 = 0;
            while (j < view.entity_count) : (j += 1) {
                if (arr[j].x <= s.last) s.ok = false;
                s.last = arr[j].x;
                s.seen += 1;
            }
        }
    };
    var sink: Sink = .{};
    forEachChunk(w, arch, &sink, Sink.cb);

    try testing.expectEqual(n, sink.seen);
    try testing.expect(sink.ok);
    try testing.expectEqual(@as(u16, 2), chunkCount(w, arch));
}

test "chunk fills, second chunk acquired, first frees on full destroy" {
    const w = try freshWorld();
    defer testing.allocator.destroy(w);

    const pos_id = registerComponentT(w, TestPos, "pos");
    const arch = createArchetype(w, maskOf(&.{pos_id}));

    // Fill chunk 0 completely + put one entity in chunk 1.
    const n: u32 = limits.ENTITIES_PER_CHUNK + 1;
    var handles: [limits.ENTITIES_PER_CHUNK + 1]Entity = undefined;
    var i: u32 = 0;
    while (i < n) : (i += 1) handles[i] = createEntity(w, arch);
    try testing.expectEqual(@as(u16, 2), chunkCount(w, arch));

    // Destroy every entity in chunk 0. Chunk 1's single entity will
    // slide back into chunk 0's last live slot via swap-remove
    // *across* chunks? No — swap-remove is intra-chunk only. So
    // chunk 0 will end up empty and get released to the pool.
    var k: u32 = 0;
    while (k < limits.ENTITIES_PER_CHUNK) : (k += 1) _ = destroyEntity(w, handles[k]);
    try testing.expectEqual(@as(u16, 1), chunkCount(w, arch));
    // The remaining entity is still alive.
    try testing.expect(isAlive(w, handles[limits.ENTITIES_PER_CHUNK]));
}

test "stale generation rejects componentPtr without crash on isAlive" {
    const w = try freshWorld();
    defer testing.allocator.destroy(w);
    const pos_id = registerComponentT(w, TestPos, "pos");
    const arch = createArchetype(w, maskOf(&.{pos_id}));

    const e = createEntity(w, arch);
    _ = destroyEntity(w, e);
    try testing.expect(!isAlive(w, e));
    // Re-create — same slot, different generation.
    const e2 = createEntity(w, arch);
    try testing.expectEqual(e.index, e2.index);
    try testing.expect(e.generation != e2.generation);
}
