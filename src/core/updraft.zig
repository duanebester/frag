//! Lifts: columns of air that carry whoever steps in up to a high floor.
//!
//! A map lists them as boxes (`bake.MapDesc.updrafts`), and the collision
//! tree holds that list, because everything that moves a body has the tree
//! already: the server, each client's own prediction, bots, the map explorer
//! and grenades. They all apply this one rule, so a ride needs no word on
//! the network and nothing to keep in step.
//!
//! The air only pushes up. Riders steer as they do in any jump, so a column
//! needs walls on the sides where nobody should drift out.
//!
//! A rider leaves the top at `SPEED_MAX_M_S` and flies on for 3.4 m. A box
//! that ends 1.5 m below the high floor puts their feet 1 m above it.

const std = @import("std");
const assert = std.debug.assert;

const math = @import("math.zig");

/// Top speed on the way up. Seven metres take about a second, where a ramp
/// takes nearly four.
pub const SPEED_MAX_M_S: f32 = 9;
const ACCEL_M_S2: f32 = 40;
/// Room it takes to reach that speed, and a little more. Closer to the top
/// than this the air lets a falling body fall. Caught there, it would be
/// nudged out of the top, sink back and hover for good.
const RUN_UP_M: f32 = 1.1;

comptime {
    assert(SPEED_MAX_M_S * SPEED_MAX_M_S / (2 * ACCEL_M_S2) < RUN_UP_M);
}

/// Whether `position` is in one of the columns. For a player that is the
/// middle of the body, so nobody rides by a toe.
pub fn holds(updrafts: []const math.AABB, position: math.Vec3) bool {
    return columnAt(updrafts, position) != null;
}

/// Whether the air carries a body there that moves at `vertical_speed`.
pub fn carries(updrafts: []const math.AABB, position: math.Vec3, vertical_speed: f32) bool {
    assert(std.math.isFinite(vertical_speed));
    const column = columnAt(updrafts, position) orelse return false;
    assert(position.z() <= column.max.z());
    return vertical_speed >= 0 or position.z() < column.max.z() - RUN_UP_M;
}

fn columnAt(updrafts: []const math.AABB, position: math.Vec3) ?*const math.AABB {
    assert(position.isFinite());
    for (updrafts) |*column| {
        assert(column.min.z() < column.max.z());
        if (position.x() < column.min.x() or position.x() > column.max.x()) continue;
        if (position.y() < column.min.y() or position.y() > column.max.y()) continue;
        if (position.z() >= column.min.z() and position.z() <= column.max.z()) return column;
    }
    return null;
}

/// Vertical speed after `dt_seconds` of being carried. A fall ends at once.
pub fn rise(vertical_speed: f32, dt_seconds: f32) f32 {
    assert(std.math.isFinite(vertical_speed));
    assert(dt_seconds > 0);
    return @min(@max(vertical_speed, 0) + ACCEL_M_S2 * dt_seconds, SPEED_MAX_M_S);
}
