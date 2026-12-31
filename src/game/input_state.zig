//! Held-state input snapshot.
//!
//! `platform/input.zig` produces a stream of discrete `Event`s on
//! the AppKit pump. The sim doesn't want events — it wants the
//! *current state* of held keys + the accumulated mouse delta since
//! the last tick. This module bridges the two:
//!
//!   * `InputState`    — held flags + accumulated mouse delta. The
//!                       engine drains the input ring once per
//!                       frame and updates this state.
//!   * `FrameCommand`  — a value snapshot taken once per frame and
//!                       handed to `tick.tickAdvance`. The mouse
//!                       delta inside the snapshot is *moved out* of
//!                       `InputState` (i.e. zeroed there) so the
//!                       next frame starts with a fresh delta.
//!
//! Threading: both live on thread 0 (the AppKit pump's thread,
//! which is also where the sim runs). The per-snapshot SPSC ring is
//! the boundary that crosses the sim → audio thread; this struct
//! stays main-thread-only.
//!
//! Why mouse delta accumulates instead of being read live
//! ------------------------------------------------------
//! Multiple `mouse_move` events can land in a single Cocoa pump
//! (e.g. the user flicked the mouse hard). Treating them as
//! "the latest one wins" would lose all the in-between motion;
//! summing them is what the `[NSEvent deltaX]` documentation
//! recommends for raw motion ("device-resolution motion … sum
//! across events to get total motion").
//!
//! Why `FrameCommand` is `extern struct` with explicit `_pad`
//! ----------------------------------------------------------
//! Phase 8 copies a normalised `FrameCommand` over the wire as
//! the per-tick client-input payload (CS-class snapshot/predict
//! protocol). Pinning the layout now means the wire format is
//! stable from day one. CLAUDE rule 21 (buffer bleeds): the
//! `_pad` field documents the trailing zeros instead of leaving
//! them implicit.
//!
//! Pass 8.7.7 — `view_tick` field
//! ------------------------------
//! The 8-byte trailing pad of the v1 wire format had two `f32`
//! slots (`_pad0`, `_pad1`). Pass 8.7.7 repurposes the first
//! into `view_tick: u32` — the server tick at which the client
//! was drawing the other players (`net/playback.zig`) when the
//! input was produced. The server's lag-comp rewind (Pass 8.7.8)
//! consumes this field to know which tick of its capsule history
//! ring to replay the firer's hitscan against. The wire byte
//! count stays at 32; only the type at offset 24 changes (f32 →
//! u32). The buttons and `weapon` share the last pad slot, at offset 28.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const input = @import("../platform/input.zig");
const limits = @import("../limits.zig");
const settings = @import("settings.zig");
const snapshot = @import("../core/snapshot.zig");

comptime {
    assert(builtin.target.os.tag.isDarwin());
}

// =============================================================================
// macOS virtual-key codes (kVK_ANSI_* from Carbon HIToolbox/Events.h)
// =============================================================================
//
// These are the values `[NSEvent keyCode]` returns on Apple Silicon.
// Stable across macOS releases — the layout-keyed mapping is keyed
// to the physical key position, not the layout's character. We
// remap a small set here; a full keymap belongs to a gameplay-
// bindings module if/when remapping lands.

const KEY_A: u16 = 0x00;
const KEY_S: u16 = 0x01;
const KEY_D: u16 = 0x02;
pub const KEY_F: u16 = 0x03;
pub const KEY_G: u16 = 0x05;
const KEY_X: u16 = 0x07;
const KEY_V: u16 = 0x09;
const KEY_B: u16 = 0x0B;
const KEY_W: u16 = 0x0D;
pub const KEY_R: u16 = 0x0F;
const KEY_Y: u16 = 0x10;
const KEY_T: u16 = 0x11;
const KEY_EQUAL: u16 = 0x18;
const KEY_L: u16 = 0x25;
pub const KEY_N: u16 = 0x2D;
pub const KEY_Q: u16 = 0x0C;
const KEY_MINUS: u16 = 0x1B;
pub const KEY_TAB: u16 = 0x30;
pub const KEY_SPACE: u16 = 0x31;
pub const KEY_ESC: u16 = 0x35;
/// Opens and closes the settings, as in any Mac app (`panel.zig`).
pub const KEY_COMMA: u16 = 0x2B;

// =============================================================================
// Held state
// =============================================================================

/// Changing the map by hand.
pub const Build = enum { add, remove, next_shape };

/// Live held-state of the keys + mouse buttons we care about, plus
/// the accumulated mouse delta since the last `takeFrame`. Lives
/// inside the engine; mutated by `applyEvent`, consumed by
/// `takeFrame`.
pub const InputState = struct {
    // Movement keys.
    held_w: bool,
    held_a: bool,
    held_s: bool,
    held_d: bool,
    held_space: bool,
    /// The thumb stick, which adds to the keys.
    stick_right: f32,
    stick_forward: f32,
    /// Like `melee_tapped`, for a quick jump.
    jump_tapped: bool,
    held_melee: bool,
    /// Pressed since the last `takeFrame`. A quick tap can go down and up
    /// between two frames, which `held_melee` alone would miss.
    melee_tapped: bool,
    /// The same for a throw. Holding the button throws once, because running
    /// out of grenades by accident costs more than a second press.
    grenade_tapped: bool,
    /// Held counts too, so that one lost packet does not lose a reload. A
    /// full rifle ignores the key.
    held_reload: bool,
    reload_tapped: bool,
    /// Shows the score and the players. Drawn by `gfx/combat_hud.zig`; the
    /// sim never sees it.
    held_stats: bool,
    /// The player wants the other side. The engine clears it once it has
    /// passed that on; the sim never sees it.
    side_tapped: bool,
    /// The player wants the other look (`gfx/look.zig`). Handled the same way.
    look_tapped: bool,
    /// The player wants the next way of seeing (`hunt/vision.zig`). Handled the
    /// same way.
    vision_tapped: bool,
    /// The player wants their other gun, in a game that gives them two. The
    /// engine then changes `weapon`.
    gun_tapped: bool,
    /// The player wants display sync the other way. Handled the same way.
    sync_tapped: bool,
    /// The last building key pressed. The engine clears it once it has acted
    /// (`engine/builder.zig`); the sim never sees it.
    build_tapped: ?Build,

    // Mouse buttons. `held_mouse_left` drives the fire input:
    // `takeFrame` maps it onto `FrameCommand.fire`, which the weapon
    // sim reads as the trigger-pull each tick.
    held_mouse_left: bool,
    /// Like `melee_tapped`, for a quick shot.
    fire_tapped: bool,
    /// Looking through the scope. A click of the wheel turns it on or off,
    /// and the engine turns it off when the rifle leaves the shoulder. The
    /// sim never sees it, because zooming only changes the view and how far
    /// the mouse turns it.
    zoomed: bool,

    /// Accumulated mouse delta since the last `takeFrame`, in points
    /// (Cocoa's `[NSEvent deltaX/Y]`). Sim integrates `delta * sens`
    /// into yaw/pitch radians.
    mouse_delta_x: f32,
    mouse_delta_y: f32,

    /// What the gun in hand shoots like. The engine sets it once at startup.
    weapon: snapshot.WeaponKind,

    /// The level being played, which the game keeps up to date, and the one the
    /// player wants instead. The game clears that once it has acted. Level 0
    /// is for a game without any.
    level: u32,
    level_wish: ?u32,

    /// How far the mouse turns the view, 1 without zoom. The engine lowers
    /// it with the zoom so a target crosses the screen at the usual speed.
    /// Applied as motion arrives, so the server and the prediction both get
    /// the slowed motion and need not know about aiming.
    look_scale: f32,
    /// The player's own. The sensitivity goes on top of `look_scale` and is
    /// applied in the same place, so nobody else ever hears of it.
    settings: settings.Settings,

    /// Set true by `applyEvent` when Escape is pressed with the mouse
    /// already released; engine reads it to flip `running = false`.
    /// Cmd+Q goes through the AppKit delegate path
    /// (`app_delegate.zig`).
    quit_requested: bool,

    /// Whether the mouse drives look and fire. Escape clears it and a
    /// left click sets it again, so a player can free the cursor to
    /// reach another window (a second instance, for a local server
    /// test) and come back. The engine owns the OS-level capture and
    /// follows this flag after each drain; it sets it true once its
    /// first capture is armed. While false, mouse motion and clicks
    /// never reach the sim.
    look_captured: bool,

    /// When the cursor was last warped to the window centre (ns, mach
    /// scale), until the first mouse move after it arrives; then 0.
    /// macOS adds the warp distance to that move's delta, which would
    /// swing the view toward the floor or sky, so the move is dropped.
    look_warp_ns: u64,
};

/// Initialise `InputState` in place. Out-pointer and field-by-field
/// init (no stack struct literal) so it shares the shape of the
/// larger engine structs (CLAUDE rules 13 and 14).
pub fn initInPlace(self: *InputState) void {
    self.held_w = false;
    self.held_a = false;
    self.held_s = false;
    self.held_d = false;
    self.held_space = false;
    self.stick_right = 0;
    self.stick_forward = 0;
    self.jump_tapped = false;
    self.held_melee = false;
    self.melee_tapped = false;
    self.grenade_tapped = false;
    self.held_reload = false;
    self.reload_tapped = false;
    self.held_stats = false;
    self.side_tapped = false;
    self.look_tapped = false;
    self.vision_tapped = false;
    self.gun_tapped = false;
    self.sync_tapped = false;
    self.build_tapped = null;
    self.held_mouse_left = false;
    self.fire_tapped = false;
    self.zoomed = false;
    self.weapon = .rifle;
    self.level = 0;
    self.level_wish = null;
    self.mouse_delta_x = 0;
    self.mouse_delta_y = 0;
    self.look_scale = 1;
    self.settings = .{};
    self.quit_requested = false;
    self.look_captured = false;
    self.look_warp_ns = 0;

    // Post-init invariant: the snapshot starts fully neutral so the
    // first `takeFrame` reports no held keys and a zero mouse delta.
    assert(self.held_w == false);
    assert(self.held_mouse_left == false);
    assert(self.mouse_delta_x == 0);
    assert(self.mouse_delta_y == 0);
    assert(self.quit_requested == false);
}

/// Start steering the view after the engine captured the mouse and warped
/// the cursor at `warp_ns`. See `InputState.look_warp_ns`.
pub fn beginLook(self: *InputState, warp_ns: u64) void {
    assert(warp_ns > 0);
    self.look_captured = true;
    self.look_warp_ns = warp_ns;
    assert(self.look_captured);
}

/// Apply one input event to the held state. Mouse motion accumulates
/// into `mouse_delta_*`; key down/up flips the matching bit. The
/// caller drains the input ring in a tight loop and feeds every
/// event through here.
///
/// Repeats are deliberately ignored for held-state purposes: a key
/// is "held" between its first non-repeat down and the next up,
/// regardless of how many `is_repeat` events arrive in between.
pub fn applyEvent(self: *InputState, ev: input.Event) void {
    // The tag indexes the dispatch below; assert it is inside the
    // `EventTag` domain before we switch on it, so a corrupt or
    // uninitialised event aborts here rather than landing in an
    // unhandled branch. The tags are contiguous from 0 (`key_down`), so
    // an out-of-range value can only exceed the top member (`stick`).
    assert(@backingInt(ev.tag) <= @backingInt(input.EventTag.stick));
    switch (ev.tag) {
        .key_down => applyKeyDown(self, ev.data.key),
        .key_up => applyKeyUp(self, ev.data.key),
        .mouse_move => {
            if (self.look_warp_ns != 0) {
                // Moves queued before the warp don't carry its distance,
                // so keep waiting for the first one stamped after it.
                if (ev.timestamp_ns >= self.look_warp_ns) self.look_warp_ns = 0;
                return;
            }
            // A free cursor moving toward another window is not aim.
            if (self.look_captured) {
                assert(self.look_scale > 0);
                assert(self.look_scale <= 1);
                assert(self.settings.sensitivity >= settings.SENSITIVITY_MIN);
                const scale = self.look_scale * self.settings.sensitivity;
                self.mouse_delta_x += scale * @as(f32, @floatCast(ev.data.mouse_move.delta_x));
                self.mouse_delta_y += scale * @as(f32, @floatCast(ev.data.mouse_move.delta_y));
            }
        },
        .mouse_button_down => switch (ev.data.mouse_button.button) {
            // The click that recaptures the mouse is not a shot.
            .left => if (self.look_captured) {
                self.held_mouse_left = true;
                self.fire_tapped = true;
            } else {
                self.look_captured = true;
            },
            .right => if (self.look_captured) {
                self.grenade_tapped = true;
            },
            .middle => if (self.look_captured) {
                self.zoomed = !self.zoomed;
            },
            else => {},
        },
        .mouse_button_up => switch (ev.data.mouse_button.button) {
            .left => self.held_mouse_left = false,
            else => {},
        },
        // Scroll is unused for FPS movement.
        .scroll => {},
        .stick => {
            assert(@abs(ev.data.stick.right) <= 1);
            assert(@abs(ev.data.stick.forward) <= 1);
            self.stick_right = ev.data.stick.right;
            self.stick_forward = ev.data.stick.forward;
        },
    }
}

/// Leaf of the `applyEvent` dispatch for `key_down` (split out to
/// keep the parent a pure switch — CLAUDE rules 5 and 6).
fn applyKeyDown(self: *InputState, ke: input.KeyEvent) void {
    // These step on while held.
    if (ke.key_code == KEY_MINUS) self.settings.sensitivity = settings.nudged(self.settings.sensitivity, .down);
    if (ke.key_code == KEY_EQUAL) self.settings.sensitivity = settings.nudged(self.settings.sensitivity, .up);
    // Repeats don't change held-state (the key was already down).
    if (ke.is_repeat) return;
    // Past the guard every event is a fresh press edge, and the
    // keycode is a hardware key index in the Carbon kVK_* range
    // (`[NSEvent keyCode]` never reports above 0x7F).
    assert(ke.is_repeat == false);
    assert(ke.key_code <= 0x7F);
    switch (ke.key_code) {
        KEY_W => self.held_w = true,
        KEY_A => self.held_a = true,
        KEY_S => self.held_s = true,
        KEY_D => self.held_d = true,
        KEY_SPACE => {
            self.held_space = true;
            self.jump_tapped = true;
        },
        KEY_F => {
            self.held_melee = true;
            self.melee_tapped = true;
        },
        KEY_G => self.grenade_tapped = true,
        KEY_R => {
            self.held_reload = true;
            self.reload_tapped = true;
        },
        KEY_T => self.side_tapped = true,
        KEY_L => self.look_tapped = true,
        KEY_N => self.vision_tapped = true,
        KEY_Q => self.gun_tapped = true,
        KEY_Y => self.sync_tapped = true,
        KEY_B => self.build_tapped = .add,
        KEY_X => self.build_tapped = .remove,
        KEY_V => self.build_tapped = .next_shape,
        KEY_TAB => self.held_stats = true,
        KEY_ESC => applyEscape(self),
        else => {},
    }
    // A recognised movement key must now read as held.
    if (ke.key_code == KEY_W) assert(self.held_w == true);
    if (ke.key_code == KEY_SPACE) assert(self.held_space == true);
}

/// Let go of everything that is held, because the player turns to something
/// else on the screen.
pub fn letGo(self: *InputState) void {
    self.held_w = false;
    self.held_a = false;
    self.held_s = false;
    self.held_d = false;
    self.held_space = false;
    self.jump_tapped = false;
    self.held_melee = false;
    self.held_reload = false;
    self.held_stats = false;
    self.held_mouse_left = false;
    self.fire_tapped = false;
    self.zoomed = false;
    self.stick_right = 0;
    self.stick_forward = 0;
    self.mouse_delta_x = 0;
    self.mouse_delta_y = 0;
    assert(!self.held_mouse_left);
    assert(self.stick_forward == 0);
}

/// Escape frees a captured mouse, and quits once it is already free.
/// Releasing also lifts the trigger and lowers the sight, so neither
/// stays held while the player is in another window.
fn applyEscape(self: *InputState) void {
    assert(!self.quit_requested or !self.look_captured);
    if (self.look_captured) {
        self.look_captured = false;
        self.held_mouse_left = false;
        self.fire_tapped = false;
        self.zoomed = false;
    } else {
        self.quit_requested = true;
    }
    assert(!self.look_captured);
}

fn applyKeyUp(self: *InputState, ke: input.KeyEvent) void {
    // Same hardware-index domain as key-down; a value outside it
    // means a corrupt event reached the held-state path.
    assert(ke.key_code <= 0x7F);
    switch (ke.key_code) {
        KEY_W => self.held_w = false,
        KEY_A => self.held_a = false,
        KEY_S => self.held_s = false,
        KEY_D => self.held_d = false,
        KEY_SPACE => self.held_space = false,
        KEY_F => self.held_melee = false,
        KEY_R => self.held_reload = false,
        KEY_TAB => self.held_stats = false,
        else => {},
    }
    // A recognised movement key must now read as released.
    if (ke.key_code == KEY_W) assert(self.held_w == false);
    if (ke.key_code == KEY_SPACE) assert(self.held_space == false);
}

// =============================================================================
// Per-frame command snapshot
// =============================================================================

/// What the player does with the gun besides firing it. One byte, because the
/// command has no other left.
pub const Handling = packed struct(u8) {
    /// The reload button. Read by `sim/weapons.zig`.
    reload: bool = false,
    /// Whether the gun wears a suppressor. It rides in every command like
    /// `weapon`, and the game's rules say whether there are any.
    suppressor: bool = false,
    _pad: u6 = 0,
};

/// One frame's worth of input handed to the sim. Lives one step
/// downstream of `InputState`: the engine snapshots `InputState`
/// into `FrameCommand` once per frame, then `tickAdvance` divides
/// the accumulated mouse delta evenly across however many substeps
/// it ends up running.
///
/// `extern struct` with explicit `_pad`: pinned for Phase 8's wire
/// format. Total 32 B = 6 × f32 + u32 + 4 × u8. The
/// alignment is 4 (every field is 4-aligned); a future SIMD
/// broadcast that wanted to consume `move_*` and `mouse_*` as
/// two `@Vector(4, f32)` lanes still works because the first 24
/// bytes are unchanged.
pub const FrameCommand = extern struct {
    /// Forward axis: +1 W, -1 S, 0 idle. Always in [-1, +1].
    move_forward: f32,
    /// Right axis: +1 D, -1 A, 0 idle. Always in [-1, +1].
    move_right: f32,
    /// Jump bit: 0 or 1. Sim treats it as a one-shot impulse on
    /// the rising edge of `on_ground` & jump.
    jump: f32,
    /// Fire bit: 0 or 1. `takeFrame` sets it from `held_mouse_left`;
    /// the weapon sim reads it as the per-tick trigger-pull.
    fire: f32,

    /// Mouse delta accumulated since the last frame, in points.
    /// Sim multiplies by `MOUSE_SENSITIVITY_RAD_PER_POINT` to get
    /// the per-frame yaw/pitch increment.
    mouse_delta_x: f32,
    mouse_delta_y: f32,

    /// Pass 8.7.7 — the server tick at which the client was drawing
    /// the other players (`net/playback.zig`) when this command was
    /// produced. The client stamps this in
    /// `net/client.zig:clientSendRecentInputs`; sim never reads
    /// it on the local player path (the value rides along
    /// through `takeFrame` → `tickAdvance` → `input_history`
    /// without affecting any integration step). The server
    /// reads it via the per-peer input ring to drive lag-
    /// compensated hitscan rewind (Pass 8.7.8). Value 0 is the
    /// "no snapshot decoded yet" sentinel — the server
    /// interprets this as "no rewind requested" and runs the
    /// shot against the current-tick BVH and capsule positions.
    ///
    /// `u32` (not `f32`) so `0` is the sentinel without
    /// risking a `-0.0` collision and so the field admits no
    /// non-finite values. The wire codec writes it as little-
    /// endian u32 at offset 24; `melee` follows at offset 28.
    view_tick: u32 = 0,

    /// Melee button: 0 or 1. `game/player.zig` starts a swing with it.
    melee: u8 = 0,
    /// The weapon this player brought. It rides in every command, so a lost
    /// packet cannot lose it. `sim/weapons.zig` decides when it counts.
    weapon: snapshot.WeaponKind = .rifle,
    /// Throw button: 0 or 1. Read by `sim/systems/grenade.zig`.
    grenade: u8 = 0,
    handling: Handling = .{},
};

comptime {
    assert(@sizeOf(FrameCommand) == 32);
    assert(@alignOf(FrameCommand) == 4);
    // Pass 8.7.7 — pin `view_tick` at offset 24 so a future
    // field reorder that breaks the wire format lights up here
    // before the codec's offset arithmetic silently scrambles
    // the byte stream.
    assert(@offsetOf(FrameCommand, "view_tick") == 24);
    assert(@offsetOf(FrameCommand, "melee") == 28);
    assert(@offsetOf(FrameCommand, "weapon") == 29);
    assert(@offsetOf(FrameCommand, "grenade") == 30);
    assert(@offsetOf(FrameCommand, "handling") == 31);
}

/// All-zero frame command. Used by tests + the replay determinism
/// harness, which drives sim with no player input. `view_tick`
/// and `melee` default to 0 via the struct field defaults — the
/// "no snapshot decoded yet" sentinel for `view_tick` is exactly
/// what every offline / pre-connection / replay caller wants.
pub const zero_command: FrameCommand = .{
    .move_forward = 0,
    .move_right = 0,
    .jump = 0,
    .fire = 0,
    .mouse_delta_x = 0,
    .mouse_delta_y = 0,
};

/// Take a per-frame snapshot of the held-state. The mouse delta is
/// *moved out* — after this returns, `mouse_delta_x` and
/// `mouse_delta_y` on `self` are zero, ready to start re-accumulating
/// for the next frame. Held-key bits are not cleared; held means held.
pub fn takeFrame(self: *InputState) FrameCommand {
    // `view_tick` defaults to 0 here — the engine's client path
    // overwrites it with the tick it was drawing before calling
    // `clientSendInput` (see `net/client.zig:clientSendRecentInputs`).
    // Server / offline modes leave it at 0 (the "no rewind
    // requested" sentinel). CLAUDE rule 10: the stamp lives at
    // the smallest scope that knows the answer, not here.
    const cmd: FrameCommand = .{
        .move_forward = std.math.clamp(signedHeld(self.held_w, self.held_s) + self.stick_forward, -1, 1),
        .move_right = std.math.clamp(signedHeld(self.held_d, self.held_a) + self.stick_right, -1, 1),
        .jump = oneIfHeld(self.held_space or self.jump_tapped),
        .fire = oneIfHeld(self.held_mouse_left or self.fire_tapped),
        .mouse_delta_x = std.math.clamp(self.mouse_delta_x, -limits.MAX_LOOK_POINTS_PER_TICK, limits.MAX_LOOK_POINTS_PER_TICK),
        .mouse_delta_y = std.math.clamp(self.mouse_delta_y, -limits.MAX_LOOK_POINTS_PER_TICK, limits.MAX_LOOK_POINTS_PER_TICK),
        .melee = @intFromBool(self.held_melee or self.melee_tapped),
        .weapon = self.weapon,
        .grenade = @intFromBool(self.grenade_tapped),
        .handling = .{ .reload = self.held_reload or self.reload_tapped, .suppressor = self.settings.suppressor },
    };
    self.melee_tapped = false;
    self.fire_tapped = false;
    self.grenade_tapped = false;
    self.reload_tapped = false;
    self.jump_tapped = false;
    self.mouse_delta_x = 0;
    self.mouse_delta_y = 0;
    assert(cmd.move_forward >= -1.0);
    assert(cmd.move_forward <= 1.0);
    assert(cmd.move_right >= -1.0);
    assert(cmd.move_right <= 1.0);
    return cmd;
}

inline fn oneIfHeld(b: bool) f32 {
    return if (b) 1.0 else 0.0;
}

/// `+1` if `pos` is held and `neg` is not, `-1` if vice versa, else 0.
/// Used so simultaneous W+S or A+D cancels (no movement) instead of
/// preferring one — players who hold both keys typically intend to
/// strafe-cancel.
inline fn signedHeld(pos: bool, neg: bool) f32 {
    return oneIfHeld(pos) - oneIfHeld(neg);
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

fn keyDown(code: u16) input.Event {
    return .{
        .tag = .key_down,
        .data = .{ .key = .{ .key_code = code, .is_repeat = false, .modifiers = 0 } },
    };
}

fn keyUp(code: u16) input.Event {
    return .{
        .tag = .key_up,
        .data = .{ .key = .{ .key_code = code, .is_repeat = false, .modifiers = 0 } },
    };
}

fn leftButton(tag: input.EventTag) input.Event {
    return mouseButton(.left, tag);
}

fn mouseButton(button: input.MouseButton, tag: input.EventTag) input.Event {
    assert(tag == .mouse_button_down or tag == .mouse_button_up);
    const click_count: u32 = if (tag == .mouse_button_down) 1 else 0;
    return .{
        .tag = tag,
        .data = .{ .mouse_button = .{ .button = button, .x = 0, .y = 0, .click_count = click_count } },
    };
}

fn mouseMove(dx: f64, dy: f64) input.Event {
    return .{
        .tag = .mouse_move,
        .data = .{ .mouse_move = .{
            .x = 0,
            .y = 0,
            .delta_x = dx,
            .delta_y = dy,
        } },
    };
}

test "initInPlace zeroes every field" {
    var s: InputState = undefined;
    initInPlace(&s);
    try testing.expect(!s.held_w);
    try testing.expect(!s.held_a);
    try testing.expect(!s.held_s);
    try testing.expect(!s.held_d);
    try testing.expect(!s.held_space);
    try testing.expect(!s.held_mouse_left);
    try testing.expect(!s.quit_requested);
    try testing.expectEqual(@as(f32, 0), s.mouse_delta_x);
    try testing.expectEqual(@as(f32, 0), s.mouse_delta_y);
}

test "key_down + key_up flip held bits" {
    var s: InputState = undefined;
    initInPlace(&s);
    applyEvent(&s, keyDown(KEY_W));
    try testing.expect(s.held_w);
    applyEvent(&s, keyDown(KEY_A));
    try testing.expect(s.held_a);
    applyEvent(&s, keyUp(KEY_W));
    try testing.expect(!s.held_w);
    try testing.expect(s.held_a);
}

test "key_down with is_repeat is a no-op for held state" {
    // Auto-repeat events arrive while a key is already held; they
    // must not flip the held state. Without this the held bit
    // would oscillate when `is_repeat` events interleave with
    // synthetic up/down events from a debugger.
    var s: InputState = undefined;
    initInPlace(&s);
    applyEvent(&s, keyDown(KEY_W));
    try testing.expect(s.held_w);
    const repeat_w: input.Event = .{
        .tag = .key_down,
        .data = .{ .key = .{ .key_code = KEY_W, .is_repeat = true, .modifiers = 0 } },
    };
    applyEvent(&s, repeat_w);
    try testing.expect(s.held_w);
}

test "Escape frees the mouse first and quits on the second press" {
    var s: InputState = undefined;
    initInPlace(&s);
    s.look_captured = true;
    s.held_mouse_left = true;
    applyEvent(&s, keyDown(KEY_ESC));
    try testing.expect(!s.look_captured);
    try testing.expect(!s.held_mouse_left);
    try testing.expect(!s.quit_requested);
    applyEvent(&s, keyUp(KEY_ESC));
    applyEvent(&s, keyDown(KEY_ESC));
    try testing.expect(s.quit_requested);
}

test "a freed mouse neither aims nor fires, and a click recaptures without firing" {
    var s: InputState = undefined;
    initInPlace(&s);
    try testing.expect(!s.look_captured);
    applyEvent(&s, mouseMove(40.0, -12.0));
    try testing.expectEqual(@as(f32, 0), s.mouse_delta_x);
    applyEvent(&s, leftButton(.mouse_button_down));
    try testing.expect(s.look_captured);
    try testing.expect(!s.held_mouse_left);
    applyEvent(&s, leftButton(.mouse_button_up));
    applyEvent(&s, leftButton(.mouse_button_down));
    try testing.expect(s.held_mouse_left);
    applyEvent(&s, mouseMove(3.0, 0.0));
    try testing.expectEqual(@as(f32, 3.0), s.mouse_delta_x);
}

test "the wheel toggles the zoom and the right button throws, never on a free mouse" {
    var s: InputState = undefined;
    initInPlace(&s);
    applyEvent(&s, mouseButton(.middle, .mouse_button_down));
    applyEvent(&s, mouseButton(.right, .mouse_button_down));
    try testing.expect(!s.zoomed);
    try testing.expect(!s.look_captured);
    try testing.expectEqual(0, takeFrame(&s).grenade);
    s.look_captured = true;
    // Letting go changes nothing: only the next click zooms out.
    for ([_]bool{ true, false, true }) |zoomed| {
        applyEvent(&s, mouseButton(.middle, .mouse_button_down));
        try testing.expectEqual(zoomed, s.zoomed);
        applyEvent(&s, mouseButton(.middle, .mouse_button_up));
        try testing.expectEqual(zoomed, s.zoomed);
    }
    applyEvent(&s, mouseButton(.right, .mouse_button_down));
    try testing.expectEqual(1, takeFrame(&s).grenade);
    try testing.expectEqual(0, takeFrame(&s).grenade);
    try testing.expect(s.zoomed);
    applyEvent(&s, keyDown(KEY_ESC));
    try testing.expect(!s.zoomed);
}

test "sensitivity scales the mouse, with the zoom, and steps on while the key is held" {
    var s: InputState = undefined;
    initInPlace(&s);
    s.look_captured = true;
    var held = keyDown(KEY_EQUAL);
    applyEvent(&s, held);
    held.data.key.is_repeat = true;
    for (0..19) |_| applyEvent(&s, held);
    try testing.expectEqual(@as(f32, 2), s.settings.sensitivity);
    s.look_scale = 0.5;
    applyEvent(&s, mouseMove(6, -3));
    try testing.expectEqual(@as(f32, 6), takeFrame(&s).mouse_delta_x);
    s.look_scale = 1;
    applyEvent(&s, mouseMove(6, -3));
    try testing.expectEqual(@as(f32, -6), takeFrame(&s).mouse_delta_y);
    applyEvent(&s, keyDown(KEY_MINUS));
    try testing.expectApproxEqAbs(@as(f32, 1.95), s.settings.sensitivity, 1e-6);
}

test "zoom slows only motion that arrives during it, and only once" {
    // Methodology: motion before and after the zoom starts, then the hand
    // back of a frame that ran no tick (`frame_loop.runSimPhase`). Scaling
    // in `takeFrame` instead would shrink the returned motion twice.
    var s: InputState = undefined;
    initInPlace(&s);
    s.look_captured = true;
    applyEvent(&s, mouseMove(10, -4));
    s.look_scale = 0.5;
    applyEvent(&s, mouseMove(6, 2));
    const cmd = takeFrame(&s);
    try testing.expectEqual(@as(f32, 13), cmd.mouse_delta_x);
    try testing.expectEqual(@as(f32, -3), cmd.mouse_delta_y);
    s.mouse_delta_x += cmd.mouse_delta_x;
    try testing.expectEqual(@as(f32, 13), takeFrame(&s).mouse_delta_x);
}

test "the cursor warp at capture does not turn the view" {
    // Goal: only motion after the warp's own delta may reach the sim.
    // Methodology: deliver a move queued before the warp, the move that
    // carries the warp distance, then a real one.
    var s: InputState = undefined;
    initInPlace(&s);
    beginLook(&s, 1_000);
    var queued = mouseMove(3, 2);
    queued.timestamp_ns = 900;
    var warped = mouseMove(1705, -451);
    warped.timestamp_ns = 1_100;
    var real = mouseMove(4, -1);
    real.timestamp_ns = 1_200;
    for ([_]input.Event{ queued, warped, real }) |event| applyEvent(&s, event);
    try testing.expectEqual(@as(f32, 4), s.mouse_delta_x);
    try testing.expectEqual(@as(f32, -1), s.mouse_delta_y);
}

test "mouse_move events accumulate mouse_delta" {
    var s: InputState = undefined;
    initInPlace(&s);
    s.look_captured = true;
    applyEvent(&s, mouseMove(3.0, -2.0));
    applyEvent(&s, mouseMove(1.5, 0.5));
    try testing.expectEqual(@as(f32, 4.5), s.mouse_delta_x);
    try testing.expectEqual(@as(f32, -1.5), s.mouse_delta_y);
}

test "takeFrame zeroes mouse delta but preserves held bits" {
    var s: InputState = undefined;
    initInPlace(&s);
    s.look_captured = true;
    applyEvent(&s, keyDown(KEY_W));
    applyEvent(&s, mouseMove(10.0, 5.0));
    const cmd = takeFrame(&s);
    try testing.expectEqual(@as(f32, 1.0), cmd.move_forward);
    try testing.expectEqual(@as(f32, 10.0), cmd.mouse_delta_x);
    try testing.expectEqual(@as(f32, 5.0), cmd.mouse_delta_y);
    // Mouse delta drained; W still held.
    try testing.expectEqual(@as(f32, 0.0), s.mouse_delta_x);
    try testing.expectEqual(@as(f32, 0.0), s.mouse_delta_y);
    try testing.expect(s.held_w);
    // Second takeFrame produces fresh-zero mouse delta.
    const cmd2 = takeFrame(&s);
    try testing.expectEqual(@as(f32, 0.0), cmd2.mouse_delta_x);
}

test "W+S held simultaneously cancels (move_forward = 0)" {
    var s: InputState = undefined;
    initInPlace(&s);
    applyEvent(&s, keyDown(KEY_W));
    applyEvent(&s, keyDown(KEY_S));
    const cmd = takeFrame(&s);
    try testing.expectEqual(@as(f32, 0.0), cmd.move_forward);
}

test "A+D held simultaneously cancels (move_right = 0)" {
    var s: InputState = undefined;
    initInPlace(&s);
    applyEvent(&s, keyDown(KEY_A));
    applyEvent(&s, keyDown(KEY_D));
    const cmd = takeFrame(&s);
    try testing.expectEqual(@as(f32, 0.0), cmd.move_right);
}

test "left mouse button down/up flips held_mouse_left" {
    var s: InputState = undefined;
    initInPlace(&s);
    s.look_captured = true;
    const down: input.Event = .{
        .tag = .mouse_button_down,
        .data = .{ .mouse_button = .{
            .button = .left,
            .x = 0,
            .y = 0,
            .click_count = 1,
        } },
    };
    const up: input.Event = .{
        .tag = .mouse_button_up,
        .data = .{ .mouse_button = .{
            .button = .left,
            .x = 0,
            .y = 0,
            .click_count = 0,
        } },
    };
    applyEvent(&s, down);
    try testing.expect(s.held_mouse_left);
    const cmd_a = takeFrame(&s);
    try testing.expectEqual(@as(f32, 1.0), cmd_a.fire);
    applyEvent(&s, up);
    try testing.expect(!s.held_mouse_left);
    const cmd_b = takeFrame(&s);
    try testing.expectEqual(@as(f32, 0.0), cmd_b.fire);
}

test "a shot, melee or jump tapped between two frames is sent once" {
    var s: InputState = undefined;
    initInPlace(&s);
    applyEvent(&s, keyDown(KEY_F));
    applyEvent(&s, keyUp(KEY_F));
    try testing.expectEqual(1, takeFrame(&s).melee);
    try testing.expectEqual(0, takeFrame(&s).melee);
    applyEvent(&s, keyDown(KEY_SPACE));
    applyEvent(&s, keyUp(KEY_SPACE));
    try testing.expectEqual(1, takeFrame(&s).jump);
    try testing.expectEqual(0, takeFrame(&s).jump);
    s.look_captured = true;
    for ([_]input.EventTag{ .mouse_button_down, .mouse_button_up }) |tag| {
        applyEvent(&s, .{ .tag = tag, .timestamp_ns = 0, .data = .{ .mouse_button = .{ .button = .left, .x = 0, .y = 0, .click_count = 1 } } });
    }
    try testing.expectEqual(1, takeFrame(&s).fire);
    try testing.expectEqual(0, takeFrame(&s).fire);
}

test "holding the grenade key throws once" {
    var s: InputState = undefined;
    initInPlace(&s);
    applyEvent(&s, keyDown(KEY_G));
    try testing.expectEqual(1, takeFrame(&s).grenade);
    try testing.expectEqual(0, takeFrame(&s).grenade);
}

test "a reload tap is sent once, and holding the key keeps asking" {
    var s: InputState = undefined;
    initInPlace(&s);
    applyEvent(&s, keyDown(KEY_R));
    try testing.expect(takeFrame(&s).handling.reload);
    try testing.expect(takeFrame(&s).handling.reload);
    applyEvent(&s, keyUp(KEY_R));
    try testing.expect(!takeFrame(&s).handling.reload);
    applyEvent(&s, keyDown(KEY_R));
    applyEvent(&s, keyUp(KEY_R));
    try testing.expect(takeFrame(&s).handling.reload);
    try testing.expect(!takeFrame(&s).handling.reload);
}

test "FrameCommand size and alignment are wire-format-stable" {
    try testing.expectEqual(@as(usize, 32), @sizeOf(FrameCommand));
    // 4-byte alignment is enough — every field is 4-aligned
    // (6 × f32 + 1 × u32 + 1 × u32 trailing pad after Pass 8.7.7).
    try testing.expectEqual(@as(usize, 4), @alignOf(FrameCommand));
}

test "zero_command equals an explicitly-zeroed FrameCommand" {
    // `view_tick` and `melee` default to 0 via the struct
    // field defaults; omitting them here exercises the
    // "defaults match the sentinel" contract that the codec
    // and lag-comp rewind rely on. CLAUDE rule 11 (positive
    // form): the test reads as "every undeclared field is
    // zero", which is the property under test.
    const z: FrameCommand = .{
        .move_forward = 0,
        .move_right = 0,
        .jump = 0,
        .fire = 0,
        .mouse_delta_x = 0,
        .mouse_delta_y = 0,
    };
    try testing.expectEqual(z, zero_command);
}

test "FrameCommand: view_tick offset and default value (Pass 8.7.7)" {
    // The wire codec writes `view_tick` at byte offset 24; a
    // future field reorder that breaks this would silently
    // scramble every input packet. The comptime assert in
    // the struct definition is the primary gate; this test
    // is the runtime witness.
    try testing.expectEqual(@as(usize, 24), @offsetOf(FrameCommand, "view_tick"));
    try testing.expectEqual(@as(usize, 28), @offsetOf(FrameCommand, "melee"));
    // The default value of `view_tick` is the sentinel `0`,
    // matching `zero_command.view_tick`. The lag-comp rewind
    // path treats 0 as "no rewind requested".
    try testing.expectEqual(@as(u32, 0), zero_command.view_tick);
    try testing.expectEqual(@as(u32, 0), zero_command.melee);
}

test "takeFrame: view_tick defaults to 0 (engine stamps client-side later)" {
    // `takeFrame` doesn't have access to the network state, so
    // it can't stamp `view_tick` itself. The contract is that
    // the engine's client path overwrites the field with
    // `ns.counters.latest_decoded_tick` between `takeFrame`
    // and `clientSendInput`. Server / offline paths leave it
    // at 0 — the rewind path's "no view tick reported"
    // sentinel. This test pins the pre-stamp default.
    var s: InputState = undefined;
    initInPlace(&s);
    const cmd = takeFrame(&s);
    try testing.expectEqual(@as(u32, 0), cmd.view_tick);
    try testing.expectEqual(@as(u32, 0), cmd.melee);
}

test "FrameCommand: view_tick survives a struct copy bit-for-bit" {
    // The engine stamps `view_tick` on a copy of the
    // `takeFrame` return value before sending. Verify the
    // copy preserves the new field — a future codegen quirk
    // that dropped trailing u32 fields would break the wire
    // path silently.
    const original: FrameCommand = .{
        .move_forward = 0.25,
        .move_right = -0.75,
        .jump = 0,
        .fire = 1,
        .mouse_delta_x = 4.0,
        .mouse_delta_y = -2.0,
        .view_tick = 1234567,
        .melee = 0,
    };
    var copy = original;
    try testing.expectEqual(original.view_tick, copy.view_tick);
    // Mutate the copy; the original must be untouched.
    copy.view_tick = 9999;
    try testing.expectEqual(@as(u32, 1234567), original.view_tick);
    try testing.expectEqual(@as(u32, 9999), copy.view_tick);
}
