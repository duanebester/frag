//! A 5×7 font for the HUD.
//!
//! A letter is 35 bits that travel inside its HUD instance, and the
//! fragment shader looks one up per pixel. So text needs no texture, and
//! costs one quad per letter instead of one per dot.

const std = @import("std");
const assert = std.debug.assert;

pub const WIDTH: u32 = 5;
pub const HEIGHT: u32 = 7;
/// Dots from the start of one letter to the start of the next.
pub const ADVANCE: u32 = WIDTH + 1;

/// Symbols the kill feed draws between the names. They sit on characters
/// no message uses.
pub const HEADSHOT = '*';
pub const FIST = '#';
pub const GRENADE = '@';

/// Bit `row * WIDTH + column`, counted from the top left. The shader reads
/// it in the same order.
pub fn bits(character: u8) u35 {
    const index = std.mem.indexOfScalar(u8, order, character) orelse {
        // Every message is written in this file's alphabet.
        unreachable;
    };
    assert(index < font.len);
    assert(font[index] != 0);
    return font[index];
}

/// Width of `text` in dots, without the gap after the last letter.
pub fn widthOf(text: []const u8) u32 {
    assert(text.len > 0);
    assert(text.len <= 64);
    return @as(u32, @intCast(text.len)) * ADVANCE - 1;
}

const order = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789->" ++ [_]u8{ HEADSHOT, FIST, GRENADE };

const font = blk: {
    @setEvalBranchQuota(20_000);
    const rows = [_]*const [HEIGHT * WIDTH + HEIGHT - 1:0]u8{
        ".###. #...# #...# ##### #...# #...# #...#",
        "####. #...# #...# ####. #...# #...# ####.",
        ".#### #.... #.... #.... #.... #.... .####",
        "####. #...# #...# #...# #...# #...# ####.",
        "##### #.... #.... ####. #.... #.... #####",
        "##### #.... #.... ####. #.... #.... #....",
        ".#### #.... #.... #.### #...# #...# .####",
        "#...# #...# #...# ##### #...# #...# #...#",
        "##### ..#.. ..#.. ..#.. ..#.. ..#.. #####",
        "..### ....# ....# ....# ....# #...# .###.",
        "#...# #..#. #.#.. ##... #.#.. #..#. #...#",
        "#.... #.... #.... #.... #.... #.... #####",
        "#...# ##.## #.#.# #.#.# #...# #...# #...#",
        "#...# ##..# ##..# #.#.# #..## #..## #...#",
        ".###. #...# #...# #...# #...# #...# .###.",
        "####. #...# #...# ####. #.... #.... #....",
        ".###. #...# #...# #...# #.#.# #..#. .##.#",
        "####. #...# #...# ####. #.#.. #..#. #...#",
        ".#### #.... #.... .###. ....# ....# ####.",
        "##### ..#.. ..#.. ..#.. ..#.. ..#.. ..#..",
        "#...# #...# #...# #...# #...# #...# .###.",
        "#...# #...# #...# #...# #...# .#.#. ..#..",
        "#...# #...# #...# #.#.# #.#.# ##.## #...#",
        "#...# #...# .#.#. ..#.. .#.#. #...# #...#",
        "#...# #...# .#.#. ..#.. ..#.. ..#.. ..#..",
        "##### ....# ...#. ..#.. .#... #.... #####",
        ".###. #...# #..## #.#.# ##..# #...# .###.",
        "..#.. .##.. ..#.. ..#.. ..#.. ..#.. .###.",
        ".###. #...# ....# ...#. ..#.. .#... #####",
        "####. ....# ....# .###. ....# ....# ####.",
        "...#. ..##. .#.#. #..#. ##### ...#. ...#.",
        "##### #.... ####. ....# ....# #...# .###.",
        ".###. #.... #.... ####. #...# #...# .###.",
        "##### ....# ...#. ..#.. .#... .#... .#...",
        ".###. #...# #...# .###. #...# #...# .###.",
        ".###. #...# #...# .#### ....# ....# .###.",
        "..... ..... ..... ##### ..... ..... .....",
        "#.... .#... ..#.. ...#. ..#.. .#... #....",
        // Headshot: a crosshair.
        "..#.. ..#.. .###. ##.## .###. ..#.. ..#..",
        // Fist, knuckles up.
        "..... .#.#. ##### ##### ##### .###. .###.",
        // Grenade: a ball with its cap.
        "..##. ..#.. .###. ##### ##### ##### .###.",
    };
    assert(rows.len == order.len);
    var masks: [rows.len]u35 = undefined;
    for (rows, &masks) |drawing, *mask| {
        mask.* = 0;
        for (0..HEIGHT) |row| {
            for (0..WIDTH) |column| {
                const dot = drawing[row * (WIDTH + 1) + column];
                assert(dot == '#' or dot == '.');
                if (dot == '#') mask.* |= 1 << (row * WIDTH + column);
            }
        }
    }
    break :blk masks;
};

const testing = std.testing;

test "glyphs: every letter is different, and bits run from the top left" {
    for (font, 0..) |mask, index| {
        for (font[index + 1 ..]) |other| try testing.expect(mask != other);
    }
    // L is a full left column and a full bottom row.
    var expected: u35 = 0;
    for (0..HEIGHT) |row| expected |= @as(u35, 1) << @intCast(row * WIDTH);
    for (0..WIDTH) |column| expected |= @as(u35, 1) << @intCast((HEIGHT - 1) * WIDTH + column);
    try testing.expectEqual(expected, bits('L'));
    try testing.expectEqual(17, widthOf("ABC"));
}
