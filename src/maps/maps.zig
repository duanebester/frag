//! The map indirection point (docs/MILESTONE_MAPS.md §6.1).
//!
//! Every one of the ~15 sites that used to `@import("maps/box_map.zig")`
//! directly should instead `@import("maps/maps.zig")` and read
//! `maps.active.*`. That single indirection is what makes every later
//! producer (frozen test fixture, seeded generator, data file,
//! LLM-emitted brushes — see the doc's §6 table) a small diff instead
//! of a repeat of this file's own migration.
//!
//! `active` is a `*const Map` set once, here, at comptime today.
//! docs/MILESTONE_MAPS.md §3 ("the hard line"): the level bakes once
//! and is immutable for the lifetime of the match — nothing downstream
//! may reassign `active` mid-match. When a later step (§7 step 4+)
//! makes the live map init-time-selected (CLI seed, embedded data, a
//! network handshake), this is the only file that changes; every
//! consumer already reads through the pointer.

const geom = @import("../geom/comptime.zig");
const box_map = @import("box_map.zig");

/// The shape every map producer feeds into. An alias today
/// (`geom.BakedMap`); kept as its own name so future producers can
/// grow map-level fields (e.g. a generator seed for §6.6's wire
/// identity) without every call site importing `geom` directly.
pub const Map = geom.BakedMap;

/// The live map for this process.
pub const active: *const Map = &box_map.map;
