//! Sim system — moving-collidable integration (PLAN.md §7).
//!
//! Extracted from `sim/tick.zig`: the
//! per-tick physics dispatch that walks every "moving collidable"
//! archetype and integrates motion + AABBs. A true leaf — it takes
//! primitive args (`world`, `ids`, `dt`), not `*SimState`, so it has
//! no upward dependency on the tick driver (CLAUDE rule 20: hot-loop
//! extraction with primitive args).
//!
//! `tickOnce` calls `integrateMovingCollidables` once per tick; the
//! call order against the player / peer / weapon updates is fixed by
//! the orchestrator and is determinism-critical (PLAN decision 11).

const std = @import("std");
const assert = std.debug.assert;

const archetype = @import("../../ecs/archetype.zig");
const components = @import("../components.zig");
const limits = @import("../../limits.zig");
const physics = @import("../physics.zig");

/// Run integrate_motion + integrate_aabbs across every chunk of
/// every archetype that includes the moving-collidable mask.
///
/// We iterate archetypes by linear scan (PLAN §4 — `MAX_ARCHETYPES
/// = 64`, scan is < 100 ns). Pass 3's bench will measure whether
/// this needs to become a kicked job-per-chunk fan-out; today the
/// callback runs serially on the calling thread.
pub fn integrateMovingCollidables(
    world: *archetype.World,
    ids: components.Ids,
    dt_seconds: f32,
) void {
    const required: archetype.ComponentMask =
        components.movingCollidableMask(ids);
    // The moving-collidable mask selects three components, so it is
    // never empty; the scan is bounded by the archetype table's hard
    // cap. CLAUDE rule 3/11: assert both before the loop so a corrupt
    // `archetype_count` fails here rather than walking past the array.
    assert(required != 0);
    assert(world.archetype_count <= limits.MAX_ARCHETYPES);

    var ctx: IntegrateCtx = .{ .ids = ids, .dt_seconds = dt_seconds };

    var ai: u8 = 0;
    while (ai < world.archetype_count) : (ai += 1) {
        const arch_mask = world.archetypes[ai].mask;
        // Inclusion test: archetype mask must contain every bit in
        // `required`. Future archetypes that add components on top
        // of moving-collidable still match.
        if ((arch_mask & required) != required) continue;
        archetype.forEachChunk(world, ai, &ctx, integrateChunk);
    }
}

const IntegrateCtx = struct {
    ids: components.Ids,
    dt_seconds: f32,
};

/// Per-chunk callback. Resolves the SoA component bases and hands
/// the primitive pointers to the hot loops.
fn integrateChunk(ctx_opaque: *anyopaque, view: *const archetype.ChunkView) void {
    const ctx: *IntegrateCtx = @ptrCast(@alignCast(ctx_opaque));
    assert(view.entity_count <= limits.ENTITIES_PER_CHUNK);

    const transforms = archetype.componentArrayT(view, components.Transform, ctx.ids.transform);
    const velocities = archetype.componentArrayT(view, components.Velocity, ctx.ids.velocity);
    const bounds = archetype.componentArrayT(view, components.BoxBounds, ctx.ids.box_bounds);
    // The resolved SoA bases must be live before the hot loops walk
    // them. `componentArrayT` resolves each from this chunk's column
    // table, so a zero address would mean a chunk handed us an
    // unmapped component — pair the read here with the cap asserts
    // inside `physics.integrate_*` (CLAUDE rule 3).
    assert(@intFromPtr(transforms) != 0);
    assert(@intFromPtr(velocities) != 0);
    assert(@intFromPtr(bounds) != 0);

    physics.integrate_motion(transforms, velocities, view.entity_count, ctx.dt_seconds);
    physics.integrate_aabbs(bounds, velocities, view.entity_count, ctx.dt_seconds);
}
