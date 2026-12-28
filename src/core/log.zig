//! Notes for whoever works on frag: frame times, the director's orders,
//! what the network did. Players never see them.
//!
//! Debug builds print them and the others compile them away, unless
//! `-Dlog` says otherwise. Most work here happens in ReleaseFast, where a
//! Debug build is too slow to judge, so `-Dlog` turns them on there.
//!
//! Anything a player has to act on is not a note. A bad flag, a file that
//! cannot be read or a device that fails goes through `std.debug.print`, in
//! every build.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

/// Tests stay quiet: they drive the FAIL lines on purpose, which made a
/// green suite look broken.
pub const enabled: bool = @import("build_options").log and !builtin.is_test;

pub fn note(comptime format: []const u8, args: anytype) void {
    comptime assert(format.len > 0);
    if (!enabled) return;
    std.debug.print(format, args);
}
