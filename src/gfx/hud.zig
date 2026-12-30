//! HUD pass producer.
//!
//! Builds a fixed list of `HudInstance` quads for the HUD pass: a
//! translucent panel with a frame-time histogram (read from the
//! `FrameStats` work ring, coloured against the display budget),
//! a crosshair, a four-square hit-marker, a fullscreen muzzle-flash
//! overlay, and a death dim + respawn bar. A value type with the
//! instance array inline; no allocator is touched per frame.
//!
//! Layout
//! ------
//! Pixel space, top-left origin (matches the HUD vertex shader's
//! coordinate system in `gfx/shaders.zig`):
//!
//!     +---+- HUD_PADDING_X
//!     |
//!  HUD_PADDING_Y
//!     |   +- panel_x = HUD_PADDING_X
//!     +---+--------------------------+
//!     |   | translucent black panel  |
//!     |   |  +-+ +-+   +-+           |
//!     |   |  | | | |...| | <- bars   |
//!     |   |  +-+-+-+---+-+ <- floor  |
//!     |   |  +- HUD_BUDGET_LINE_Y    |
//!     +---+--------------------------+
//!
//! Bars grow upward from the panel floor. A bar's height is proportional
//! to `dt_ns / HUD_FRAME_TIME_FULL_SCALE_NS`, capped at the panel
//! height. Color thresholds:
//!
//!   * green if dt < 0.8 * budget
//!   * yellow if 0.8 * budget <= dt < budget
//!   * red if dt >= budget
//!
//! `budget = 1 / display_refresh_hz`. We pass it in from the engine
//! at frame time so a 60 Hz monitor uses 16.67 ms and a 120 Hz one
//! uses 8.33 ms without code changes.
//!
//! Instance count
//! --------------
//! `setVertexBytes:` takes at most 4 KiB, so `gfx/frame.zig` uploads and
//! draws the list in chunks of that size. That avoids the bookkeeping a
//! triple-buffered `MTLBuffer` would need for a few kilobytes a frame.
//!
//! Score, health, kill feed and hit direction are appended afterwards by
//! `gfx/combat_hud.zig`, through `appendRect`, `appendShape` and `appendText`.
//!
//! Allocation discipline
//! ---------------------
//! `HudFrame` is a value type. The instance array lives inline. No
//! allocator touched per frame.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const frame_stats = @import("../telemetry/frame_stats.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const shaders = @import("shaders.zig");
const glyphs = @import("glyphs.zig");

// =============================================================================
// Public caps + tunables
// =============================================================================

/// Total HUD instance cap: this file's own elements plus the room
/// `gfx/combat_hud.zig` needs for its worst frame.
pub const HUD_INSTANCE_CAPACITY: u32 = 1 + HUD_BAR_CAPACITY + HUD_FLASH_INSTANCES +
    HUD_DEATH_INSTANCES + HUD_CROSSHAIR_INSTANCES + HUD_HITMARKER_INSTANCES + HUD_COMBAT_INSTANCES + HUD_TOUCH_INSTANCES + HUD_PANEL_INSTANCES;

/// Room for a phone's buttons and stick (`touch_hud.zig`).
pub const HUD_TOUCH_INSTANCES: u32 = 48;
/// The settings panel (`panel_hud.zig`), mostly one for each letter.
pub const HUD_PANEL_INSTANCES: u32 = 192;

/// Room for the health bar, radar, hit direction and stats, nearly all of
/// it letters. `combat_hud.zig` proves its worst frame fits.
pub const HUD_COMBAT_INSTANCES: u32 = 448;

/// Muzzle-flash instance budget (Pass 7.4). Exactly one fullscreen
/// rect blended on top of the world + FX output.
pub const HUD_FLASH_INSTANCES: u32 = 1;

/// Crosshair instance budget (Pass 7.3). 4 small rectangles arranged
/// in a CS-style hollow plus: top, bottom, left, right tick, each on
/// a dark edge of its own. There is no centre dot, so nothing covers
/// the point being aimed at.
pub const HUD_CROSSHAIR_INSTANCES: u32 = 8;

/// Hit-marker instance budget (hit-feedback #1). Four small squares
/// in the diagonal quadrants (NE/NW/SE/SW) — a screen-space "hit
/// confirmed" mark that lands on a connecting *local-player* shot.
/// Four squares nestled in the *gaps* of the N/S/E/W hollow-plus
/// crosshair give the hit-marker its own shape, not just a colour, so
/// the connect never blends into the firing flash. Each has a dark edge.
pub const HUD_HITMARKER_INSTANCES: u32 = 8;

/// Death overlay: the fullscreen dim, the respawn-bar track and the
/// draining fill, emitted only while the local player is dead.
pub const HUD_DEATH_INSTANCES: u32 = 3;

/// One bar per recent frame.
pub const HUD_BAR_CAPACITY: u32 = 70;

comptime {
    assert(HUD_BAR_CAPACITY <= frame_stats.CAPACITY);
    assert(HUD_INSTANCE_CAPACITY <= limits.MAX_INSTANCES_PER_DRAW);
}

// Layout (pixel-space) constants. All values are in *drawable pixels*
// (i.e. logical points × backingScaleFactor): the HUD vertex shader
// divides by `viewport_size_px` to get NDC. The HUD anchors top-left
// with `HUD_PADDING_*` insets, so it scales naturally to any drawable
// size — only the *relative* footprint shrinks at higher resolutions.
//
// At our 2560×1440 default on a 2× Retina panel (5120×2880 drawable
// pixels), a 2 px bar is ~0.04% of width: physically small but still
// crisp. If we ever need DPI-aware sizing we'll multiply these by
// `scale_factor` at update time — deferred until it actually hurts.

/// Padding from the drawable edges to the HUD panel, pixels.
pub const HUD_PADDING_X: f32 = 16.0;
pub const HUD_PADDING_Y: f32 = 16.0;

/// Width of one bar, pixels. With 128 bars at 2 px each we get a
/// 256 px-wide histogram; the +1 px gap between bars adds another
/// 127 px of inter-bar spacing for a total of 383 px wide. The panel
/// hugs the top-left so this fits comfortably at any drawable width
/// ≥ 1024 px (and the default is now 2560×1440 logical / 5120×2880
/// drawable on a 2× Retina panel).
pub const HUD_BAR_WIDTH: f32 = 2.0;
pub const HUD_BAR_GAP: f32 = 1.0;

/// Panel height, pixels. The bars grow upward inside this box; a
/// frame at exactly the budget reaches the top.
pub const HUD_PANEL_HEIGHT: f32 = 64.0;

/// CPU work time at which a bar reaches the panel top. The bars
/// now graph **CPU work per frame** (vsync wait subtracted), not
/// wall-clock cadence — see `frame_stats.zig` doc-comment. Full
/// scale = 16.67 ms (60 Hz worth of work) so:
///   - on a 120 Hz panel a frame at exactly the budget reaches half
///     the panel; an overshoot up to 60 Hz worth of work is still
///     visible above the budget line.
///   - on a 60 Hz panel a frame at exactly the budget pegs the
///     ceiling.
/// In practice this engine sits well under 1 ms of CPU work per
/// frame, so most bars are tiny green slivers — the height grows
/// only when something starts to pressure the budget, which is the
/// behaviour we want.
pub const HUD_FRAME_TIME_FULL_SCALE_NS: u64 = 16_666_667;

/// Color of the translucent panel background. Linear-space premul
/// alpha: rgb is the *opaque* color scaled by `a`.
pub const HUD_PANEL_COLOR: math.Vec4 = math.Vec4.init(0.0, 0.0, 0.0, 0.55);

/// Color of a bar in the green band (frame time well under budget).
pub const HUD_BAR_COLOR_GOOD: math.Vec4 = math.Vec4.init(0.30, 0.85, 0.30, 0.95);

/// Color in the yellow band: 80%..100% of budget.
pub const HUD_BAR_COLOR_WARN: math.Vec4 = math.Vec4.init(0.95, 0.85, 0.20, 0.95);

/// Color in the red band: >= budget.
pub const HUD_BAR_COLOR_BAD: math.Vec4 = math.Vec4.init(0.90, 0.25, 0.25, 0.98);

/// Threshold from green to yellow as a fraction of budget.
pub const HUD_THRESHOLD_WARN: f32 = 0.80;

// Crosshair tunables (Pass 7.3). Sizes are pixels on a 1080-line
// screen; `centreScale` grows them with the drawable, or a 5K screen
// would show the crosshair at a third of its size.

/// Distance from the screen centre to the inner edge of each tick.
pub const HUD_CROSSHAIR_GAP_PX: f32 = 6.0;

/// Length of each crosshair tick (the long axis).
pub const HUD_CROSSHAIR_LENGTH_PX: f32 = 8.0;

/// Thickness of each crosshair tick (the short axis).
pub const HUD_CROSSHAIR_THICKNESS_PX: f32 = 2.0;

/// Width of the dark edge around each tick and hit mark. White alone
/// vanishes on Skyline's walls and dark alone vanishes on the bots, so
/// they carry both.
const HUD_CROSSHAIR_EDGE_PX: f32 = 1.0;
const HUD_CROSSHAIR_EDGE_ALPHA: f32 = 0.75;

/// Crosshair colour when the player is *not* firing. Opaque, so the
/// edge behind it does not turn it grey.
pub const HUD_CROSSHAIR_COLOR_IDLE: math.Vec4 = math.Vec4.init(1.0, 1.0, 1.0, 1.0);

/// Crosshair colour on the firing tick. Bright red — the same
/// signal as the bar `BAD` colour so it visually rhymes with a
/// budget breach. The single-tick flash decays to `IDLE` by the
/// next render frame because `PLAYER_FLAG_FIRING` is set for one
/// sim tick only (Pass 7.3 `weapons.update` clears it next tick).
pub const HUD_CROSSHAIR_COLOR_FIRING: math.Vec4 = math.Vec4.init(1.0, 0.30, 0.25, 1.0);

/// The ring of an open sight. Twice the size of a real one, whose 68 minutes
/// of arc would be as small as the crosshair.
const HUD_RING_RADIUS_PX: f32 = 25.0;
const HUD_RING_THICKNESS_PX: f32 = 2.5;
const HUD_RING_TICK_PX: f32 = 7.0;
const HUD_RING_DOT_PX: f32 = 2.75;
const HUD_RING_COLOR: math.Vec4 = math.Vec4.init(1.0, 0.045, 0.02, 1.0);

// Muzzle flash tunables (Pass 7.4). The flash is a single fullscreen
// rect drawn first in the HUD pass, so it sits between the FX output
// (decals + tracers) and the HUD's panel/crosshair. Source-over
// premultiplied blend means a peak-alpha=0.55 tint washes the scene
// toward the chosen colour without fully obscuring it; the crosshair
// stays on top so the player can keep aiming.

/// Linear RGB tint of the muzzle flash at peak intensity. Warm
/// white (slightly orange) to read as "hot light" rather than
/// "camera bloom". The fragment shader receives this premultiplied
/// by the current alpha so source-over reproduces the correct
/// tint-vs-scene mix. The choice is empirical — cooler hues read
/// as a UI overlay, hotter hues read as fire; this sits at the
/// hot-white / fire boundary.
pub const HUD_FLASH_RGB: math.Vec4 = math.Vec4.init(1.0, 0.95, 0.85, 0.0);

/// Peak alpha of the flash on the firing frame, before any decay.
/// The flash you look at is on the rifle's barrel (`viewmodel.metal`).
/// This is only the light it throws over everything else, kept faint so a
/// burst does not strobe the screen or bury the target.
pub const HUD_FLASH_PEAK_ALPHA: f32 = 0.05;

/// Total linear decay duration in nanoseconds. 80 ms = ~10 render
/// frames at 120 Hz, comfortably short of the rifle's 100 ms
/// fire interval so sustained fire feels like a strobing pulse
/// rather than a continuous wash. Linear (not exponential) decay
/// because the user asked for "bang/fast fade" — linear has the
/// punchiest perceptual fall-off and the simplest arithmetic.
pub const HUD_FLASH_DURATION_NS: u64 = 80_000_000;

// Hit-marker tunables (hit-feedback #1). A screen-space "you
// connected" confirm: four small squares in the diagonal quadrants
// of the crosshair, faded in linearly from the connect instant.
// Driven by the *local* player's own connecting `.capsule` shot
// (sim's `host_capsule_hits_landed` counter), never by an incoming
// hit — so a bot shooting the host can't raise the host's marker.
//
// Sized like the crosshair, on a 1080-line screen. Headshot vs body is carried in
// SHAPE/SIZE first and colour second (the score and team
// colours are taken): a headshot pulls the four marks
// into a tighter, fatter cluster and tints them gold; a body hit
// sits wider and thinner in near-white. Neither uses red — red is
// reserved across the HUD for "terminal" states (firing flash,
// death bar, budget breach), so the routine connect reads in a
// non-red accent and a future kill confirm (#5) can claim red.

/// Linear decay window for the hit-marker, nanoseconds. 150 ms is a
/// touch longer than the 80 ms muzzle flash so the confirm reads as
/// its own beat after the shot rather than blending into the firing
/// pulse — in line with the ~120–200 ms hit-markers in CoD/Overwatch.
/// Still well under the rifle's ~100 ms fire interval × 2, so rapid
/// connects re-arm cleanly (each new hit restarts the decay).
pub const HUD_HITMARKER_DURATION_NS: u64 = 150_000_000;

/// Peak alpha of the marks on the connect frame, before decay. The
/// marks are small, so a high alpha keeps them legible against a
/// bright scene without the fullscreen wash a muzzle flash risks.
pub const HUD_HITMARKER_PEAK_ALPHA: f32 = 0.95;

/// Body-hit geometry, pixels. `GAP` is the diagonal offset from the
/// screen centre to the inner corner of each square; `SIZE` is the
/// square's side. Wider gap + thinner mark than a headshot so the
/// two read apart at a glance.
pub const HUD_HITMARKER_BODY_GAP_PX: f32 = 7.0;
pub const HUD_HITMARKER_BODY_SIZE_PX: f32 = 3.0;

/// Headshot geometry, pixels. Tighter cluster + fatter square than a
/// body hit — a headshot reads as a harder, more compact "crunch".
pub const HUD_HITMARKER_HEAD_GAP_PX: f32 = 5.0;
pub const HUD_HITMARKER_HEAD_SIZE_PX: f32 = 4.0;

/// Body-hit tint (opaque linear RGB; the append helper premultiplies
/// by the decaying alpha). Near-white with a faint cool cast so it
/// reads as a clean UI confirm distinct from the warm muzzle flash.
pub const HUD_HITMARKER_BODY_RGB: math.Vec4 = math.Vec4.init(0.90, 0.95, 1.0, 0.0);

/// Headshot tint (opaque linear RGB). Gold — the classic "special
/// hit" accent, clearly non-red and distinct from the cool body
/// tint so the region reads in colour as a second channel after
/// the shape/size difference.
pub const HUD_HITMARKER_HEAD_RGB: math.Vec4 = math.Vec4.init(1.0, 0.82, 0.30, 0.0);

/// Kill marker: red, bigger and longer than a hit, so it is the one mark
/// you can read without looking at it.
pub const HUD_KILL_MARKER_DURATION_NS: u64 = 450_000_000;
const HUD_KILL_MARKER_GAP_PX: f32 = 9.0;
const HUD_KILL_MARKER_SIZE_PX: f32 = 7.0;
const HUD_KILL_MARKER_RGB: math.Vec4 = math.Vec4.init(1.0, 0.10, 0.08, 0.0);

// Death overlay + respawn-bar tunables (death-freeze follow-up).
// Drawn last in the HUD pass (topmost in source-over order) when
// the local player is dead: a fullscreen dim to read as "you're
// out", plus a draining horizontal bar that empties over the
// respawn window. All colours are premultiplied straight RGB * a,
// matching the flash/panel convention the HUD PSO blends with.

/// Fullscreen dim while dead. Premultiplied black at 0.6 alpha --
/// enough to clearly read as a death state without fully hiding
/// the arena (the world + respawn bar stay legible underneath).
/// Black premultiplied is `(0, 0, 0, a)`.
pub const HUD_DEATH_OVERLAY_COLOR: math.Vec4 = math.Vec4.init(0.0, 0.0, 0.0, 0.6);

/// Respawn-bar width as a fraction of the drawable width. 0.35
/// reads as a deliberate UI element at any resolution without
/// spanning the whole screen.
pub const HUD_DEATH_BAR_WIDTH_FRAC: f32 = 0.35;

/// Respawn-bar height, pixels.
pub const HUD_DEATH_BAR_HEIGHT_PX: f32 = 16.0;

/// Vertical centre of the respawn bar as a fraction of drawable
/// height. 0.6 sits just below the screen centre -- clear of the
/// crosshair's eyeline but still central enough to draw the eye.
pub const HUD_DEATH_BAR_CENTER_Y_FRAC: f32 = 0.6;

/// Inset (pixels) of the draining fill inside the track, so the
/// track reads as a thin frame around the fill on all four sides.
pub const HUD_DEATH_BAR_INSET_PX: f32 = 2.0;

/// Respawn-bar track (backing) colour. Premultiplied black at
/// 0.7 alpha -- a fixed-length reference the fill drains against.
pub const HUD_DEATH_BAR_TRACK_COLOR: math.Vec4 = math.Vec4.init(0.0, 0.0, 0.0, 0.7);

/// Respawn-bar fill colour. Premultiplied warm red (opaque
/// `(0.90, 0.22, 0.20)` * 0.95) so death rhymes with the firing
/// crosshair and budget-breach bar -- one shared "red = bad"
/// language across the HUD.
pub const HUD_DEATH_BAR_FILL_COLOR: math.Vec4 = math.Vec4.init(
    0.90 * 0.95,
    0.22 * 0.95,
    0.20 * 0.95,
    0.95,
);

// =============================================================================
// HudFrame
// =============================================================================

/// One frame's worth of HUD instance data. Owned inline by `Engine`. The renderer reads
/// `instances[0..instance_count]`; the rest of the array is
/// undefined.
pub const HudFrame = struct {
    instances: [HUD_INSTANCE_CAPACITY]shaders.HudInstance,
    instance_count: u32,
    /// The drawable size at the time `update()` was called, used by
    /// the HUD vertex shader's pixel-to-NDC conversion. Stored on
    /// the producer side so the encoder doesn't have to re-derive it.
    viewport_size_px: math.Vec4,
};

/// Initialise an empty HUD frame. Out-pointer per CLAUDE rule 13.
pub fn initInPlace(self: *HudFrame) void {
    self.instance_count = 0;
    self.viewport_size_px = math.Vec4.init(1.0, 1.0, 0.0, 0.0);
    // `instances` left undefined -- `update` overwrites every slot
    // it uses before bumping the count.
}

/// Inputs to `update`, one frame's worth of HUD state. Bundled into
/// an options struct (CLAUDE rule 9) because the flat parameter list
/// carried two adjacent `bool`s (`firing`/`hitmarker_headshot`) and
/// two adjacent `f32`s (`flash_intensity`/`hitmarker_intensity`) that
/// a caller could trivially scramble. Cf. `fx.ProduceInputs`.
pub const UpdateInputs = struct {
    /// Recent frame durations. `update` reads the work ring and
    /// converts it to histogram bars coloured by the current budget.
    stats: *const frame_stats.FrameStats,
    /// Display refresh from the renderer; on ProMotion this is 120,
    /// on a vanilla panel 60. The budget is `1 / refresh_hz`,
    /// converted to nanoseconds.
    display_refresh_hz: f64,
    /// Drawable pixel-space width. Needed for panel placement (the
    /// panel hugs the top-left corner with `HUD_PADDING_*` insets)
    /// and for the `viewport_size_px` handed to the HUD vertex shader.
    drawable_width_px: f32,
    /// Drawable pixel-space height (see `drawable_width_px`).
    drawable_height_px: f32,
    /// Flips the crosshair colour from the idle near-white to
    /// firing-red for this frame. Engine reads the latest snapshot's
    /// `PLAYER_FLAG_FIRING` bit; it is set for exactly one sim tick on
    /// each shot, so the crosshair flashes red for the render frame(s)
    /// within that tick (typically one frame at 120 Hz vs 128 Hz).
    firing: bool,
    /// Draw the red ring of an open sight in the crosshair's place.
    ring: bool = false,
    /// Per-frame muzzle-flash alpha in `[0, 1]`. `0` skips the
    /// fullscreen rect entirely (the idle case); a positive value
    /// emits one rect covering the drawable with premultiplied colour
    /// `HUD_FLASH_RGB * HUD_FLASH_PEAK_ALPHA * flash_intensity`. The
    /// engine drives the decay through `computeFlashIntensity`.
    flash_intensity: f32,
    /// Per-frame hit-confirm alpha in `[0, 1]`. `0` skips the four
    /// diagonal marks entirely (the common idle case); a positive
    /// value emits them in the crosshair's diagonal gaps,
    /// premultiplied by `HUD_HITMARKER_PEAK_ALPHA * hitmarker_intensity`.
    /// The engine drives the decay through `computeHitmarkerIntensity`
    /// off the local player's connect counter.
    hitmarker_intensity: f32,
    /// Selects the tighter/fatter gold hit-marker variant over the
    /// wider/thinner near-white body variant; ignored when
    /// `hitmarker_intensity` is zero.
    hitmarker_headshot: bool,
    /// Selects the red kill marker over either hit variant.
    hitmarker_kill: bool = false,
    /// Draw the frame-time histogram. The engine shows it with the stats.
    histogram: bool = true,
    /// Gates the death overlay: when true, a fullscreen dim + a
    /// draining respawn bar are appended last (topmost). The engine
    /// derives it from sim's health table.
    dead: bool,
    /// Fraction of the respawn window still left, in `[0, 1]` -- 1.0
    /// the instant the player dies, draining to 0.0 at respawn-ready.
    /// Ignored when `dead` is false.
    respawn_remaining: f32,
};

/// Rebuild the instance list for the current frame: muzzle-flash →
/// histogram panel + bars → crosshair → hit-marker →
/// death overlay, in submission order (HUD blends source-over, so
/// later instances draw on top). Each feature is its own appender
/// leaf; this parent is the orchestration skeleton (CLAUDE rule 5).
pub fn update(self: *HudFrame, inputs: UpdateInputs) void {
    assert(inputs.drawable_width_px > 0);
    assert(inputs.drawable_height_px > 0);
    assert(inputs.display_refresh_hz > 0);
    assert(inputs.flash_intensity >= 0.0);
    assert(inputs.flash_intensity <= 1.0);
    assert(inputs.hitmarker_intensity >= 0.0);
    assert(inputs.hitmarker_intensity <= 1.0);
    assert(inputs.respawn_remaining >= 0.0);
    assert(inputs.respawn_remaining <= 1.0);

    self.viewport_size_px = math.Vec4.init(
        inputs.drawable_width_px,
        inputs.drawable_height_px,
        0.0,
        0.0,
    );
    self.instance_count = 0;
    // Late-bound assertion: the slot accounting only holds if the
    // count starts at zero (CLAUDE rule 3 — distinct from the comptime
    // size block, which catches header-size drift instead).
    assert(self.instance_count == 0);

    // Fullscreen muzzle-flash rect first so it lives below the
    // panel + bars + crosshair in submission order (HUD blends
    // source-over; later instances draw on top). Skip the slot
    // entirely when intensity is zero — the common idle case, and a
    // zero-alpha instance still costs a vertex shader invocation and
    // a fragment per pixel.
    if (inputs.flash_intensity > 0.0) {
        appendFlash(self, inputs.flash_intensity, inputs.drawable_width_px, inputs.drawable_height_px);
    }

    // Frame-time histogram: the translucent panel (instance 0) plus
    // one coloured bar per recent frame sample.
    if (inputs.histogram) appendHistogram(self, inputs.stats, inputs.display_refresh_hz);

    // Crosshair after the panel + bars so it sits on top of them in
    // submission order. Metal honours submission order for
    // overlapping primitives within the same draw call --
    // `instances[i+1]` blends over `instances[i]` because both emit
    // at depth 0 and the HUD pass disables depth testing.
    if (inputs.ring) {
        appendRing(self, inputs.drawable_width_px, inputs.drawable_height_px);
    } else {
        appendCrosshair(self, inputs.drawable_width_px, inputs.drawable_height_px, inputs.firing);
    }

    // Hit-marker on top of the crosshair so a connect reads *over*
    // the firing flash rather than under it (the whole point of #1:
    // a positive "you hit" signal the firing-red crosshair doesn't
    // already provide). Skip the slots entirely when the decay
    // has elapsed — the common case, same rationale as the flash
    // slot. CLAUDE rule 11: positive form ("a live hit draws marks").
    if (inputs.hitmarker_intensity > 0.0) {
        appendHitmarker(
            self,
            inputs.drawable_width_px,
            inputs.drawable_height_px,
            inputs.hitmarker_intensity,
            if (inputs.hitmarker_kill) .kill else if (inputs.hitmarker_headshot) .head else .body,
        );
    }

    // Death overlay last here so the dim + respawn bar sit on top of
    // everything above, including the crosshair (a dead player
    // can't aim, so dimming the reticle reinforces the state). Emits
    // nothing when alive. CLAUDE rule 11: positive form ("dead draws
    // the overlay").
    if (inputs.dead) {
        appendDeathOverlay(self, inputs.drawable_width_px, inputs.drawable_height_px, inputs.respawn_remaining);
    }
}

// =============================================================================
// Histogram
// =============================================================================

/// Append the frame-time histogram: the translucent background panel
/// (instance 0) plus one coloured bar per recent frame sample. Folds
/// the panel-rect computation and the `appendBars` hot-loop call into
/// one helper so `update` stays the feature-orchestration skeleton
/// (CLAUDE rule 5).
///
/// Bars are coloured against the display budget (`1 / refresh_hz`):
/// green below 0.8×budget, yellow up to budget, red past it. We read
/// the **work** ring (CPU time per frame, vsync wait subtracted)
/// rather than the wall-clock cadence ring — with display-sync on the
/// cadence ring is pinned to 1/refresh and every bar would be red;
/// the work ring shows real headroom against the budget.
fn appendHistogram(
    self: *HudFrame,
    stats: *const frame_stats.FrameStats,
    display_refresh_hz: f64,
) void {
    assert(display_refresh_hz > 0);
    assert(self.instance_count < HUD_INSTANCE_CAPACITY);

    // Budget in nanoseconds. 1 / refresh_hz seconds → ns.
    const budget_ns: u64 = budgetNanoseconds(display_refresh_hz);

    // Panel rectangle. We compute it once and reuse for the bar
    // baseline.
    const panel_x: f32 = HUD_PADDING_X;
    const panel_y: f32 = HUD_PADDING_Y;
    const panel_w: f32 = HUD_BAR_CAPACITY * (HUD_BAR_WIDTH + HUD_BAR_GAP) - HUD_BAR_GAP +
        2.0 * 4.0; // 4 px inner padding on each side
    const panel_h: f32 = HUD_PANEL_HEIGHT;
    const bar_floor_y: f32 = panel_y + panel_h - 4.0;

    // Background panel as instance 0.
    appendInstance(self, .{
        .rect = math.Vec4.init(panel_x, panel_y, panel_w, panel_h),
        .color = HUD_PANEL_COLOR,
    });

    // Bars: read the ring oldest-to-newest. The ring is
    // `samples_ns[(write_index + i) % CAPACITY]` for `i = 0 ..
    // samples_len`. We render at most HUD_BAR_CAPACITY bars; if the
    // ring has fewer samples than that, we render only as many as
    // exist (no padding). An empty ring emits no bars but still draws
    // the panel — the crosshair (added by the caller) must render
    // even on the very first frame, before any sample is recorded.
    const bar_count: u32 = @min(stats.samples_len, HUD_BAR_CAPACITY);
    if (bar_count > 0) {
        appendBars(
            self,
            &stats.work_samples_ns,
            stats.write_index,
            stats.samples_len,
            bar_count,
            budget_ns,
            panel_x + 4.0, // bars start 4 px inside the panel
            bar_floor_y,
            panel_h - 8.0, // bar max height = panel - top/bottom 4 px padding
        );
    }
}

// =============================================================================
// Crosshair
// =============================================================================

/// How much larger than on a 1080-line screen to draw the crosshair and
/// hit marks. Never smaller: below 1080 lines they are as thin as they
/// can get and still be seen.
fn centreScale(viewport_h: f32) f32 {
    assert(viewport_h > 0);
    const scale = limits.HUD_SCALE * @max(1.0, viewport_h / 1080.0);
    assert(std.math.isFinite(scale));
    return scale;
}

/// Append the 4-tick crosshair to the current HUD frame: the four dark
/// edges, then the four ticks on top of them.
///
/// Layout (4 ticks, hollow plus, no centre dot), in the order top,
/// bottom, left, right:
///
///   .  ^  .       (top tick: thin, gap+length tall, centred horizontally)
///   <  +  >       (left/right ticks: gap+length wide, thin)
///   .  v  .       (bottom tick: mirror of top)
///
/// Sizes are whole pixels, and the thickness an even number of them, so
/// that all four ticks come out sharp and equally thick.
fn appendCrosshair(self: *HudFrame, viewport_w: f32, viewport_h: f32, firing: bool) void {
    assert(self.instance_count + HUD_CROSSHAIR_INSTANCES <= HUD_INSTANCE_CAPACITY);
    const scale = centreScale(viewport_h);
    const cx = viewport_w * 0.5;
    const cy = viewport_h * 0.5;
    const gap = @round(HUD_CROSSHAIR_GAP_PX * scale);
    const length = @round(HUD_CROSSHAIR_LENGTH_PX * scale);
    const half = @round(HUD_CROSSHAIR_THICKNESS_PX * 0.5 * scale);
    const edge = @round(HUD_CROSSHAIR_EDGE_PX * scale);
    assert(gap > half + edge); // the four edges must not meet in the middle

    const ticks = [4]Box{
        .{ .x = cx - half, .y = cy - gap - length, .width = half * 2, .height = length },
        .{ .x = cx - half, .y = cy + gap, .width = half * 2, .height = length },
        .{ .x = cx - gap - length, .y = cy - half, .width = length, .height = half * 2 },
        .{ .x = cx + gap, .y = cy - half, .width = length, .height = half * 2 },
    };
    appendEdges(self, &ticks, edge, 1.0);
    const color = if (firing) HUD_CROSSHAIR_COLOR_FIRING else HUD_CROSSHAIR_COLOR_IDLE;
    for (ticks) |tick| appendRect(self, tick, color);
}

/// The reticle of a holographic sight: a ring with a tick at each quarter and
/// a dot in the middle. The dot is where the shot goes, so unlike the window
/// around it, it never moves.
fn appendRing(self: *HudFrame, viewport_w: f32, viewport_h: f32) void {
    comptime assert(1 + 1 + 4 + 1 <= HUD_CROSSHAIR_INSTANCES);
    assert(self.instance_count + HUD_CROSSHAIR_INSTANCES <= HUD_INSTANCE_CAPACITY);
    const scale = centreScale(viewport_h);
    const cx = viewport_w * 0.5;
    const cy = viewport_h * 0.5;
    const radius = HUD_RING_RADIUS_PX * scale;
    const thickness = HUD_RING_THICKNESS_PX * scale;
    const circle = struct {
        fn around(x: f32, y: f32, r: f32) Box {
            assert(r > 0);
            return .{ .x = x - r, .y = y - r, .width = r * 2, .height = r * 2 };
        }
    }.around;
    // The light bleeds a little, which also lifts it off a red evening sky.
    const glow = radius + 1.5 * thickness;
    appendShape(self, circle(cx, cy, glow), HUD_RING_COLOR.scale(0.22), .{ .kind = .ring, .angle = 4 * thickness / glow });
    appendShape(self, circle(cx, cy, radius), HUD_RING_COLOR, .{ .kind = .ring, .angle = thickness / radius });
    const length = HUD_RING_TICK_PX * scale;
    const half = thickness * 0.5;
    for ([_]Box{
        .{ .x = cx - half, .y = cy - radius - length, .width = thickness, .height = length },
        .{ .x = cx - half, .y = cy + radius, .width = thickness, .height = length },
        .{ .x = cx - radius - length, .y = cy - half, .width = length, .height = thickness },
        .{ .x = cx + radius, .y = cy - half, .width = length, .height = thickness },
    }) |tick| appendRect(self, tick, HUD_RING_COLOR);
    appendShape(self, circle(cx, cy, HUD_RING_DOT_PX * scale), HUD_RING_COLOR, .{ .kind = .disc });
}

// =============================================================================
// Hit-marker
// =============================================================================

/// Append the four diagonal hit-confirm squares to the current HUD
/// frame, their dark edges first. Called from `update` only when
/// `intensity > 0`. Always emits exactly `HUD_HITMARKER_INSTANCES`
/// instances so the slot reservation is fixed.
///
/// Layout (four squares in the crosshair's diagonal gaps, so they
/// never overlap the N/S/E/W hollow-plus ticks):
///
///   x   x        (NW, NE: above-left / above-right of centre)
///     +          (the hollow-plus crosshair sits between them)
///   x   x        (SW, SE: below-left / below-right of centre)
///
/// `headshot` picks the geometry + tint: a tighter, fatter, gold
/// cluster for a head connect; a wider, thinner, near-white cluster
/// for a body connect (shape/size first, colour second — see the
/// tunable block). Colour is premultiplied by the decaying alpha
/// here, matching the HUD PSO's source-over-premul blend exactly as
/// `appendFlash` does.
fn appendHitmarker(
    self: *HudFrame,
    viewport_w: f32,
    viewport_h: f32,
    intensity: f32,
    kind: enum { body, head, kill },
) void {
    assert(self.instance_count + HUD_HITMARKER_INSTANCES <= HUD_INSTANCE_CAPACITY);
    assert(intensity > 0.0);
    assert(intensity <= 1.0);
    assert(viewport_w > 0);
    assert(viewport_h > 0);

    const cx = viewport_w * 0.5;
    const cy = viewport_h * 0.5;
    // Resolve geometry + tint from the region in one place so the
    // two never fall out of sync (CLAUDE rule 10), mirroring
    // `weapons.pushHitSpark`'s single region→FX table.
    const gap_px: f32, const size_px: f32, const rgb: math.Vec4 = switch (kind) {
        .body => .{ HUD_HITMARKER_BODY_GAP_PX, HUD_HITMARKER_BODY_SIZE_PX, HUD_HITMARKER_BODY_RGB },
        .head => .{ HUD_HITMARKER_HEAD_GAP_PX, HUD_HITMARKER_HEAD_SIZE_PX, HUD_HITMARKER_HEAD_RGB },
        .kill => .{ HUD_KILL_MARKER_GAP_PX, HUD_KILL_MARKER_SIZE_PX, HUD_KILL_MARKER_RGB },
    };
    const scale = centreScale(viewport_h);
    const gap = @round(gap_px * scale);
    const size = @round(size_px * scale);
    assert(gap > 0);
    assert(size > 0);

    const a: f32 = HUD_HITMARKER_PEAK_ALPHA * intensity;
    // Premultiplied straight RGB * alpha (same convention as the
    // flash + death rects): final.rgb = rgb*a + dst*(1-a).
    const color = math.Vec4.init(rgb.x() * a, rgb.y() * a, rgb.z() * a, a);

    // Each square's *inner* corner sits `gap` px diagonally from the
    // centre; the square then grows outward by `size`. So the
    // left-column squares start at `cx - gap - size` and the
    // top-row squares at `cy - gap - size`; the right/bottom ones
    // start at `cx + gap` / `cy + gap`. The centre stays clear for
    // the crosshair underneath.
    const left_x = cx - gap - size;
    const right_x = cx + gap;
    const top_y = cy - gap - size;
    const bottom_y = cy + gap;

    const marks = [4]Box{
        .{ .x = left_x, .y = top_y, .width = size, .height = size },
        .{ .x = right_x, .y = top_y, .width = size, .height = size },
        .{ .x = left_x, .y = bottom_y, .width = size, .height = size },
        .{ .x = right_x, .y = bottom_y, .width = size, .height = size },
    };
    // The edges fade with the marks.
    appendEdges(self, &marks, @round(HUD_CROSSHAIR_EDGE_PX * scale), intensity);
    for (marks) |mark| appendRect(self, mark, color);
}

/// Draw a dark rectangle `edge` pixels larger on every side behind each box.
fn appendEdges(self: *HudFrame, boxes: *const [4]Box, edge: f32, strength: f32) void {
    assert(edge >= 1);
    assert(strength > 0);
    assert(strength <= 1);
    // Black, so only its alpha needs scaling to stay premultiplied.
    const color = math.Vec4.init(0, 0, 0, HUD_CROSSHAIR_EDGE_ALPHA * strength);
    for (boxes) |box| appendRect(self, .{
        .x = box.x - edge,
        .y = box.y - edge,
        .width = box.width + edge * 2,
        .height = box.height + edge * 2,
    }, color);
}

// =============================================================================
// Flash
// =============================================================================

/// Compute the per-frame fullscreen flash intensity for the
/// muzzle-flash overlay. Linear decay from 1.0 at `last_fire_ns`
/// to 0.0 at `last_fire_ns + HUD_FLASH_DURATION_NS`, clamped to
/// `[0, 1]`. Returns 0 when `last_fire_ns == 0` (the
/// never-fired sentinel) so the engine doesn't need a separate
/// "has the player ever fired?" flag.
///
/// Pure of `Engine` state — takes only the two timestamps the
/// engine already tracks. CLAUDE rule 20: primitive-args helpers
/// keep the call site obvious and let the compiler avoid struct-
/// pointer chasing through `self` inside the formula.
pub fn computeFlashIntensity(last_fire_ns: u64, now_ns: u64) f32 {
    return linearFadeIntensity(last_fire_ns, now_ns, HUD_FLASH_DURATION_NS);
}

/// Compute the per-frame hit-marker intensity. Identical linear-
/// decay shape to `computeFlashIntensity` but over
/// `HUD_HITMARKER_DURATION_NS`, driven off the local player's
/// most-recent-connect timestamp (`Engine.last_hit_ns`). Returns 0
/// when `last_hit_ns == 0` (never connected) so the engine needs no
/// separate "has the player ever hit?" flag. CLAUDE rule 20:
/// primitive args, no `Engine` chasing.
pub fn computeHitmarkerIntensity(last_hit_ns: u64, now_ns: u64) f32 {
    return linearFadeIntensity(last_hit_ns, now_ns, HUD_HITMARKER_DURATION_NS);
}

pub fn computeKillMarkerIntensity(last_hit_ns: u64, now_ns: u64) f32 {
    return linearFadeIntensity(last_hit_ns, now_ns, HUD_KILL_MARKER_DURATION_NS);
}

/// Shared linear fade-out from 1.0 at `start_ns` to 0.0 at
/// `start_ns + duration_ns`, clamped to `[0, 1]`. Returns 0 when
/// `start_ns == 0` (the never-armed sentinel both the muzzle flash
/// and the hit-marker use) or when `now_ns` precedes `start_ns`.
/// Factored out of `computeFlashIntensity` so the two decays can't
/// drift apart (CLAUDE rule 10: one source of truth).
fn linearFadeIntensity(start_ns: u64, now_ns: u64, duration_ns: u64) f32 {
    assert(duration_ns > 0);
    if (start_ns == 0) return 0.0;
    // Strict `<` (not `<=`): `now == start` is the peak instant of
    // the event — it produces `elapsed = 0` and intensity = 1.0.
    // Only a render frame whose clock genuinely precedes the event
    // should yield zero (defensive: a non-monotonic clock or an
    // arithmetic re-order).
    if (now_ns < start_ns) return 0.0;
    const elapsed_ns: u64 = now_ns - start_ns;
    if (elapsed_ns >= duration_ns) return 0.0;
    // Linear ramp: t=0 at the event, t=1 at end. Intensity = 1 - t.
    const elapsed_f: f32 = @floatFromInt(elapsed_ns);
    const total_f: f32 = @floatFromInt(duration_ns);
    const t: f32 = elapsed_f / total_f;
    return 1.0 - t;
}

/// Append the fullscreen muzzle-flash overlay as a single HUD
/// instance covering the entire drawable. Called from `update`
/// only when `flash_intensity > 0`. The colour is premultiplied
/// here (rather than in the shader) so it matches the HUD
/// fragment shader's existing "emit color directly" convention
/// — the HUD PSO already configures source-over blend with the
/// premul source factor.
fn appendFlash(
    self: *HudFrame,
    flash_intensity: f32,
    viewport_w: f32,
    viewport_h: f32,
) void {
    assert(flash_intensity > 0.0);
    assert(flash_intensity <= 1.0);
    assert(viewport_w > 0);
    assert(viewport_h > 0);
    const a: f32 = HUD_FLASH_PEAK_ALPHA * flash_intensity;
    // Premultiplied straight RGB * alpha. The HUD PSO's blend is
    // src=ONE, dst=ONE_MINUS_SRC_ALPHA over premul, so:
    //   final.rgb = (rgb * a) + dst.rgb * (1 - a)
    //   final.a   = a + dst.a * (1 - a)
    const color = math.Vec4.init(
        HUD_FLASH_RGB.x() * a,
        HUD_FLASH_RGB.y() * a,
        HUD_FLASH_RGB.z() * a,
        a,
    );
    appendInstance(self, .{
        .rect = math.Vec4.init(0.0, 0.0, viewport_w, viewport_h),
        .color = color,
    });
}

// =============================================================================
// Death overlay
// =============================================================================

/// Append the death overlay: a fullscreen dim plus a draining
/// horizontal respawn bar. Called from `update` only when the
/// local player is dead. Always emits exactly `HUD_DEATH_INSTANCES`
/// (3) instances so the slot budget is a fixed reservation; the
/// fill rect degenerates to zero width at `respawn_remaining == 0`
/// (no fragments, but the slot is still consumed).
///
/// `respawn_remaining` is the fraction of the respawn window left,
/// in `[0, 1]`: the fill spans the full track at 1.0 (just died)
/// and drains to nothing at 0.0 (about to respawn).
fn appendDeathOverlay(
    self: *HudFrame,
    viewport_w: f32,
    viewport_h: f32,
    respawn_remaining: f32,
) void {
    assert(viewport_w > 0);
    assert(viewport_h > 0);
    assert(respawn_remaining >= 0.0);
    assert(respawn_remaining <= 1.0);
    // Reservation invariant (CLAUDE rule 3): the three rects must
    // fit the slots `HUD_BAR_CAPACITY` was shrunk to make room for.
    assert(self.instance_count + HUD_DEATH_INSTANCES <= HUD_INSTANCE_CAPACITY);

    // 1. Fullscreen dim, covering the whole drawable.
    appendInstance(self, .{
        .rect = math.Vec4.init(0.0, 0.0, viewport_w, viewport_h),
        .color = HUD_DEATH_OVERLAY_COLOR,
    });

    // 2. Respawn bar geometry: centred horizontally, sat just
    //    below screen centre. `bar_x`/`bar_y` are the top-left of
    //    the track; the shader treats `rect = (x, y, w, h)` in
    //    pixels.
    const bar_full_w: f32 = viewport_w * HUD_DEATH_BAR_WIDTH_FRAC;
    const bar_h: f32 = HUD_DEATH_BAR_HEIGHT_PX;
    const bar_x: f32 = (viewport_w - bar_full_w) * 0.5;
    const bar_y: f32 = viewport_h * HUD_DEATH_BAR_CENTER_Y_FRAC - bar_h * 0.5;

    // 2a. Track: fixed-length backing so the drain reads against a
    //     stable reference.
    appendInstance(self, .{
        .rect = math.Vec4.init(bar_x, bar_y, bar_full_w, bar_h),
        .color = HUD_DEATH_BAR_TRACK_COLOR,
    });

    // 2b. Fill: inset on all sides so the track frames it, width
    //     scaled by the remaining fraction. At `respawn_remaining
    //     == 0` the width is 0 (degenerate rect, no fragments).
    const inset: f32 = HUD_DEATH_BAR_INSET_PX;
    const fill_track_w: f32 = bar_full_w - inset * 2.0;
    const fill_w: f32 = fill_track_w * respawn_remaining;
    assert(fill_w >= 0.0);
    appendInstance(self, .{
        .rect = math.Vec4.init(bar_x + inset, bar_y + inset, fill_w, bar_h - inset * 2.0),
        .color = HUD_DEATH_BAR_FILL_COLOR,
    });
}

/// Render-side accessor: the `HudUniforms` blob to bind at slot 1.
pub fn uniforms(self: *const HudFrame) shaders.HudUniforms {
    assert(self.viewport_size_px.x() > 0);
    assert(self.viewport_size_px.y() > 0);
    return .{ .viewport_size = self.viewport_size_px };
}

/// Render-side accessor: pointer to the instance array's start. The
/// renderer binds `instance_count` instances starting from this
/// pointer via `setVertexBytes:length:atIndex:`.
pub fn instanceBytes(self: *const HudFrame) []const shaders.HudInstance {
    return self.instances[0..self.instance_count];
}

// =============================================================================
// Internals
// =============================================================================

fn appendInstance(self: *HudFrame, inst: shaders.HudInstance) void {
    assert(self.instance_count < HUD_INSTANCE_CAPACITY);
    self.instances[self.instance_count] = inst;
    self.instance_count += 1;
}

pub const Box = struct { x: f32, y: f32, width: f32, height: f32 };

/// Append a plain rectangle. `color` is premultiplied, as in every appender.
pub fn appendRect(self: *HudFrame, box: Box, color: math.Vec4) void {
    appendShape(self, box, color, .{});
}

/// Append a shape the fragment shader draws inside `box`.
pub fn appendShape(self: *HudFrame, box: Box, color: math.Vec4, shape: shaders.HudShape) void {
    assert(box.width >= 0);
    assert(box.height >= 0);
    assert(color.w() >= 0);
    assert(color.w() <= 1);
    appendInstance(self, .{
        .rect = math.Vec4.init(box.x, box.y, box.width, box.height),
        .color = color,
        .shape = shape,
    });
}

/// Append `text` with the top left corner of a capital letter at (`x`, `y`).
/// A space costs no instance.
pub fn appendText(self: *HudFrame, letters: *const glyphs.Letters, style: glyphs.Style, text: []const u8, x: f32, y: f32, color: math.Vec4) void {
    assert(std.math.isFinite(x));
    assert(std.math.isFinite(y));
    const baseline = @round(y + letters.capHeight(style));
    var pen = x;
    for (text) |character| {
        const glyph = letters.glyph(style, character);
        // Each letter goes to a whole pixel, which keeps it as sharp as it
        // was drawn. The pen keeps its fraction, so the error never adds up.
        const box: Box = .{
            .x = @round(pen) + glyph.left * letters.stretch,
            .y = baseline - glyph.rise * letters.stretch,
            .width = @as(f32, @floatFromInt(glyph.width)) * letters.stretch,
            .height = @as(f32, @floatFromInt(glyph.height)) * letters.stretch,
        };
        pen += glyph.advance * letters.stretch;
        if (glyph.width > 0) appendShape(self, box, color, .{
            .kind = .glyph,
            .atlas_origin = .{ glyph.x, glyph.y },
            .atlas_size = .{ glyph.width, glyph.height },
        });
    }
}

/// Convert a refresh-rate Hz to a per-frame budget in nanoseconds.
/// Pulled out so a future caller (a config-time validator, say) can
/// share the math without duplicating the magic constants.
inline fn budgetNanoseconds(refresh_hz: f64) u64 {
    assert(refresh_hz > 0);
    const ns_per_s: f64 = 1.0e9;
    const ns: f64 = ns_per_s / refresh_hz;
    return @intFromFloat(ns);
}

/// Hot-loop bar generator -- primitive args, no `*self` chasing
/// (CLAUDE rule 20). Writes one `HudInstance` per bar into
/// `self.instances[self.instance_count..]` and bumps the count.
///
/// `samples_ns` is one of the FrameStats rings (typically
/// `work_samples_ns` — see `update`'s caller comment for the
/// rationale); `write_index` is the next slot it will write to
/// (so the most recent sample is at `(write_index - 1) & MASK`).
/// We render bars left-to-right with the *oldest* sample on the
/// left.
fn appendBars(
    self: *HudFrame,
    samples_ns: *const [frame_stats.CAPACITY]u64,
    write_index: u32,
    samples_len: u32,
    bar_count: u32,
    budget_ns: u64,
    bar_origin_x: f32,
    bar_floor_y: f32,
    bar_max_height: f32,
) void {
    assert(bar_count > 0);
    assert(bar_count <= samples_len);
    assert(budget_ns > 0);

    // The oldest renderable sample sits at `(write_index - bar_count)
    // mod CAPACITY` once `samples_len >= bar_count`. While the ring
    // is filling (`samples_len < CAPACITY`), the oldest sample is
    // simply at index 0.
    const ring_capacity: u32 = frame_stats.CAPACITY;
    const ring_mask: u32 = ring_capacity - 1;
    const start_index: u32 = blk: {
        if (samples_len < ring_capacity) {
            // Ring not yet full: the first `samples_len` slots are
            // the entire history, oldest at slot 0.
            const offset: u32 = samples_len - bar_count;
            break :blk offset;
        }
        // Ring full: oldest sample is at `write_index`.
        const offset_back: u32 = bar_count;
        break :blk (write_index + ring_capacity - offset_back) & ring_mask;
    };

    const warn_ns: u64 = @intFromFloat(@as(f64, @floatFromInt(budget_ns)) * HUD_THRESHOLD_WARN);
    const full_scale_ns: u64 = HUD_FRAME_TIME_FULL_SCALE_NS;

    var i: u32 = 0;
    while (i < bar_count) : (i += 1) {
        const ring_idx: u32 = (start_index + i) & ring_mask;
        const dt_ns: u64 = samples_ns[ring_idx];

        // Bar height: clamp dt to full-scale; otherwise dt / full_scale * max_height.
        const dt_clamped: u64 = if (dt_ns < full_scale_ns) dt_ns else full_scale_ns;
        const fraction: f32 = @floatCast(
            @as(f64, @floatFromInt(dt_clamped)) / @as(f64, @floatFromInt(full_scale_ns)),
        );
        const h: f32 = fraction * bar_max_height;

        // Bar color from the budget thresholds.
        const color: math.Vec4 = if (dt_ns >= budget_ns)
            HUD_BAR_COLOR_BAD
        else if (dt_ns >= warn_ns)
            HUD_BAR_COLOR_WARN
        else
            HUD_BAR_COLOR_GOOD;

        // Bar position. Bars stack with `HUD_BAR_GAP` between them;
        // they grow upward from `bar_floor_y` so frame-time spikes
        // visibly overshoot the budget line.
        const x: f32 = bar_origin_x + @as(f32, @floatFromInt(i)) * (HUD_BAR_WIDTH + HUD_BAR_GAP);
        const y: f32 = bar_floor_y - h;
        appendInstance(self, .{
            .rect = math.Vec4.init(x, y, HUD_BAR_WIDTH, h),
            .color = color,
        });
    }
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "initInPlace produces an empty HUD frame" {
    var f: HudFrame = undefined;
    initInPlace(&f);
    try testing.expectEqual(@as(u32, 0), f.instance_count);
    try testing.expect(f.viewport_size_px.x() > 0);
}

test "budgetNanoseconds: 120 Hz -> ~8.33 ms" {
    const budget_ns = budgetNanoseconds(120.0);
    // Allow ±1 ns rounding on the f64 conversion.
    try testing.expect(budget_ns >= 8_333_332);
    try testing.expect(budget_ns <= 8_333_334);
}

test "budgetNanoseconds: 60 Hz -> ~16.67 ms" {
    const budget_ns = budgetNanoseconds(60.0);
    try testing.expect(budget_ns >= 16_666_665);
    try testing.expect(budget_ns <= 16_666_668);
}

test "update on empty stats produces panel + crosshair (no bars yet)" {
    // No frames have been recorded yet -- only the panel + crosshair
    // exist. Bars require at least one sample. Pass 7.3: the
    // crosshair always renders, even on the very first frame.
    // Pass 7.4: the muzzle flash slot is *skipped* when intensity
    // is zero (the idle case), so the panel still occupies slot 0.
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);
    // Don't record any frames.

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

    try testing.expectEqual(@as(u32, 1 + HUD_CROSSHAIR_INSTANCES), hud.instance_count);
    // Panel color matches the constant.
    try testing.expectEqual(HUD_PANEL_COLOR.x(), hud.instances[0].color.x());
}

test "update produces panel + N bars + crosshair when samples are present" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);
    // Disable periodic flush so the test is silent.
    stats.report_interval_ns = std.math.maxInt(u64);

    // Record 5 frames; bar count = min(5, HUD_BAR_CAPACITY) = 5.
    // CPU-work value is fake (1 ms) — only the count + ring shape
    // are exercised here.
    var i: u32 = 0;
    while (i < 5) : (i += 1) frame_stats.recordFrame(&stats, 1_000_000);

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

    // 1 panel + 5 bars + the crosshair; no flash when
    // `flash_intensity = 0.0`, no death overlay when `dead = false`.
    try testing.expectEqual(@as(u32, 1 + 5 + HUD_CROSSHAIR_INSTANCES), hud.instance_count);
}

test "crosshair colour reflects the firing flag" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    var hud_idle: HudFrame = undefined;
    initInPlace(&hud_idle);
    update(&hud_idle, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

    var hud_firing: HudFrame = undefined;
    initInPlace(&hud_firing);
    update(&hud_firing, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = true, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

    // The top tick is at slot [5], after the panel at [0] and the four
    // dark edges (no bars when stats is empty). Compare
    // against the constant values rather than an inter-test
    // equality so a future colour tweak still leaves a clear
    // failure message.
    const idle_top = hud_idle.instances[5];
    const firing_top = hud_firing.instances[5];
    // Green, because white and red are equally red.
    try testing.expectEqual(HUD_CROSSHAIR_COLOR_IDLE.y(), idle_top.color.y());
    try testing.expectEqual(HUD_CROSSHAIR_COLOR_FIRING.y(), firing_top.color.y());
    try testing.expect(idle_top.color.y() != firing_top.color.y());
}

test "crosshair sits on the screen centre, edged, and grows with the screen" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    // Gap, length, thickness and edge in whole pixels, worked out by hand.
    const Case = struct { width: f32, height: f32, gap: f32, length: f32, thickness: f32, edge: f32 };
    for ([_]Case{
        .{ .width = 1280, .height = 720, .gap = 6, .length = 8, .thickness = 2, .edge = 1 },
        .{ .width = 5120, .height = 2880, .gap = 16, .length = 21, .thickness = 6, .edge = 3 },
    }) |case| {
        var hud: HudFrame = undefined;
        initInPlace(&hud);
        update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = case.width, .drawable_height_px = case.height, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

        // [0] is the panel, [1..5] the edges and [5..9] the ticks, each
        // in the order top, bottom, left, right.
        const top = hud.instances[5].rect;
        try testing.expectEqual(case.width * 0.5 - case.thickness * 0.5, top.x());
        try testing.expectEqual(case.height * 0.5 - case.gap - case.length, top.y());
        try testing.expectEqual(case.thickness, top.z());
        try testing.expectEqual(case.length, top.w());
        const right = hud.instances[8].rect;
        try testing.expectEqual(case.width * 0.5 + case.gap, right.x());
        try testing.expectEqual(case.height * 0.5 - case.thickness * 0.5, right.y());
        const edge = hud.instances[4].rect;
        try testing.expectEqual(right.x() - case.edge, edge.x());
        try testing.expectEqual(right.w() + case.edge * 2, edge.w());
    }
}

test "uniforms returns the recorded viewport size" {
    var hud: HudFrame = undefined;
    initInPlace(&hud);

    // Manually set viewport_size_px (skipping update) for a focused
    // test on the accessor.
    hud.viewport_size_px = math.Vec4.init(1920.0, 1080.0, 0.0, 0.0);

    const u = uniforms(&hud);
    try testing.expectEqual(@as(f32, 1920.0), u.viewport_size.x());
    try testing.expectEqual(@as(f32, 1080.0), u.viewport_size.y());
}

test "update never overflows its share of the instances when everything shows at once" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);
    stats.report_interval_ns = std.math.maxInt(u64);

    var i: u32 = 0;
    while (i < HUD_BAR_CAPACITY * 2) : (i += 1) frame_stats.recordFrame(&stats, 1_000_000);

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 1.0, .hitmarker_intensity = 1.0, .hitmarker_headshot = true, .dead = true, .respawn_remaining = 1.0 });

    try testing.expectEqual(HUD_INSTANCE_CAPACITY - HUD_COMBAT_INSTANCES - HUD_TOUCH_INSTANCES - HUD_PANEL_INSTANCES, hud.instance_count);
}

test "computeFlashIntensity: returns 0 when never fired" {
    // `last_fire_ns = 0` is the engine-init sentinel. The helper
    // must treat it as "flash off" so the engine doesn't need a
    // separate boolean to track "has the player ever fired?".
    try testing.expectEqual(@as(f32, 0.0), computeFlashIntensity(0, 1_000_000_000));
}

test "computeFlashIntensity: 1.0 at fire, 0.0 at end, ~0.5 at midpoint" {
    const fire_ns: u64 = 1_000_000_000;
    // At fire instant (now == last_fire): peak.
    try testing.expectApproxEqAbs(@as(f32, 1.0), computeFlashIntensity(fire_ns, fire_ns), 1e-6);
    // Halfway through decay.
    const mid_ns: u64 = fire_ns + HUD_FLASH_DURATION_NS / 2;
    try testing.expectApproxEqAbs(@as(f32, 0.5), computeFlashIntensity(fire_ns, mid_ns), 1e-2);
    // At end-of-decay: 0.
    const end_ns: u64 = fire_ns + HUD_FLASH_DURATION_NS;
    try testing.expectEqual(@as(f32, 0.0), computeFlashIntensity(fire_ns, end_ns));
    // Past end-of-decay: still 0 (clamped, not negative).
    try testing.expectEqual(@as(f32, 0.0), computeFlashIntensity(fire_ns, end_ns + 1_000_000));
}

test "computeFlashIntensity: returns 0 when now precedes last_fire" {
    // Defensive against a non-monotonic clock or arithmetic that
    // re-orders the two timestamps. CLAUDE rule 11 — explicit
    // positive branch (`now > last_fire`) makes the off-by-one
    // clear in the source. The test catches an accidental
    // unsigned wrap if someone replaces the early return with
    // `elapsed = now - last_fire` without the guard.
    try testing.expectEqual(@as(f32, 0.0), computeFlashIntensity(2_000_000_000, 1_000_000_000));
}

test "update emits fullscreen flash rect at slot 0 when intensity > 0" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    const w: f32 = 1280.0;
    const h: f32 = 720.0;
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = h, .firing = false, .flash_intensity = 1.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

    // Slot 0 is the flash; covers the entire drawable.
    const flash = hud.instances[0];
    try testing.expectApproxEqAbs(@as(f32, 0.0), flash.rect.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), flash.rect.y(), 1e-5);
    try testing.expectApproxEqAbs(w, flash.rect.z(), 1e-5);
    try testing.expectApproxEqAbs(h, flash.rect.w(), 1e-5);
    // Premultiplied: alpha = peak * intensity = 0.55 * 1.0.
    try testing.expectApproxEqAbs(HUD_FLASH_PEAK_ALPHA, flash.color.w(), 1e-5);
    // RGB premultiplied by alpha.
    try testing.expectApproxEqAbs(
        HUD_FLASH_RGB.x() * HUD_FLASH_PEAK_ALPHA,
        flash.color.x(),
        1e-5,
    );

    // Total instance count = 1 flash + 1 panel + the crosshair (no
    // bars; empty stats ring).
    try testing.expectEqual(
        @as(u32, HUD_FLASH_INSTANCES + 1 + HUD_CROSSHAIR_INSTANCES),
        hud.instance_count,
    );
}

test "update skips the flash slot entirely when intensity == 0" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

    // Slot 0 is the panel (the flash was skipped). The panel's
    // rect anchors at `HUD_PADDING_X, HUD_PADDING_Y` — NOT the
    // (0, 0) we'd see for a flash. The two are easy to confuse
    // visually so the slot ordering matters.
    try testing.expect(hud.instances[0].rect.x() == HUD_PADDING_X);
    try testing.expect(hud.instances[0].rect.y() == HUD_PADDING_Y);
}

test "update emits the death overlay (dim + draining bar) only when dead" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    const w: f32 = 1280.0;
    const h: f32 = 720.0;

    // Alive: no death instances. Empty stats ring -> panel +
    // crosshair only.
    var alive: HudFrame = undefined;
    initInPlace(&alive);
    update(&alive, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = h, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });
    try testing.expectEqual(@as(u32, 1 + HUD_CROSSHAIR_INSTANCES), alive.instance_count);

    // Dead: the same baseline plus exactly HUD_DEATH_INSTANCES more,
    // appended last (topmost).
    var dead: HudFrame = undefined;
    initInPlace(&dead);
    update(&dead, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = h, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = true, .respawn_remaining = 1.0 });
    try testing.expectEqual(
        @as(u32, 1 + HUD_CROSSHAIR_INSTANCES + HUD_DEATH_INSTANCES),
        dead.instance_count,
    );

    // The three death rects are the final three slots: dim, track,
    // fill (in that order).
    const dim = dead.instances[dead.instance_count - 3];
    const track = dead.instances[dead.instance_count - 2];
    const fill = dead.instances[dead.instance_count - 1];

    // Dim covers the whole drawable with the overlay colour.
    try testing.expectApproxEqAbs(@as(f32, 0.0), dim.rect.x(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), dim.rect.y(), 1e-5);
    try testing.expectApproxEqAbs(w, dim.rect.z(), 1e-5);
    try testing.expectApproxEqAbs(h, dim.rect.w(), 1e-5);
    try testing.expectEqual(HUD_DEATH_OVERLAY_COLOR.w(), dim.color.w());

    // At respawn_remaining = 1.0 the fill spans the inset track
    // width exactly.
    const expect_full_w = w * HUD_DEATH_BAR_WIDTH_FRAC - HUD_DEATH_BAR_INSET_PX * 2.0;
    try testing.expectApproxEqAbs(expect_full_w, fill.rect.z(), 1e-3);
    // The fill is the warm-red death colour, distinct from the
    // track.
    try testing.expectEqual(HUD_DEATH_BAR_FILL_COLOR.x(), fill.color.x());
    try testing.expect(track.color.x() != fill.color.x());
}

test "death respawn bar drains with the remaining fraction" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    const w: f32 = 1280.0;
    const h: f32 = 720.0;
    const inset_track_w = w * HUD_DEATH_BAR_WIDTH_FRAC - HUD_DEATH_BAR_INSET_PX * 2.0;

    // Half-remaining: fill width is half the inset track.
    var half: HudFrame = undefined;
    initInPlace(&half);
    update(&half, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = h, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = true, .respawn_remaining = 0.5 });
    const half_fill = half.instances[half.instance_count - 1];
    try testing.expectApproxEqAbs(inset_track_w * 0.5, half_fill.rect.z(), 1e-3);

    // Fully drained: fill width is zero (degenerate, but the slot
    // is still emitted so the budget accounting holds).
    var empty: HudFrame = undefined;
    initInPlace(&empty);
    update(&empty, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = h, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = true, .respawn_remaining = 0.0 });
    const empty_fill = empty.instances[empty.instance_count - 1];
    try testing.expectApproxEqAbs(@as(f32, 0.0), empty_fill.rect.z(), 1e-5);
    try testing.expectEqual(
        @as(u32, 1 + HUD_CROSSHAIR_INSTANCES + HUD_DEATH_INSTANCES),
        empty.instance_count,
    );
}

// Hit-marker tests (hit-feedback #1). The decay helper mirrors
// `computeFlashIntensity`; the emission tests cover slot accounting,
// the headshot-vs-body shape/size/colour split, and the diagonal
// placement that keeps the marks clear of the hollow-plus crosshair.

test "computeHitmarkerIntensity: returns 0 when never connected" {
    // `last_hit_ns = 0` is the engine-init sentinel — treated as
    // "marker off" so the engine needs no separate "ever hit?" flag.
    try testing.expectEqual(@as(f32, 0.0), computeHitmarkerIntensity(0, 1_000_000_000));
}

test "computeHitmarkerIntensity: 1.0 at connect, 0.0 at end, ~0.5 at midpoint" {
    const hit_ns: u64 = 1_000_000_000;
    try testing.expectApproxEqAbs(@as(f32, 1.0), computeHitmarkerIntensity(hit_ns, hit_ns), 1e-6);
    const mid_ns: u64 = hit_ns + HUD_HITMARKER_DURATION_NS / 2;
    try testing.expectApproxEqAbs(@as(f32, 0.5), computeHitmarkerIntensity(hit_ns, mid_ns), 1e-2);
    const end_ns: u64 = hit_ns + HUD_HITMARKER_DURATION_NS;
    try testing.expectEqual(@as(f32, 0.0), computeHitmarkerIntensity(hit_ns, end_ns));
    try testing.expectEqual(@as(f32, 0.0), computeHitmarkerIntensity(hit_ns, end_ns + 1_000_000));
}

test "computeHitmarkerIntensity: returns 0 when now precedes last_hit" {
    // Same non-monotonic-clock defence as the flash helper; the
    // shared `linearFadeIntensity` guards the unsigned subtraction.
    try testing.expectEqual(
        @as(f32, 0.0),
        computeHitmarkerIntensity(2_000_000_000, 1_000_000_000),
    );
}

test "update emits the edged hit-marker squares when intensity > 0, skips them at 0" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    // Marker on: baseline (panel + crosshair) plus exactly the
    // hit-marker slots. No flash, no death, empty stats ring.
    var on: HudFrame = undefined;
    initInPlace(&on);
    update(&on, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 1.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });
    try testing.expectEqual(
        @as(u32, 1 + HUD_CROSSHAIR_INSTANCES + HUD_HITMARKER_INSTANCES),
        on.instance_count,
    );

    // Marker off: the slots vanish (same skip policy as the
    // flash slot), leaving just panel + crosshair.
    var off: HudFrame = undefined;
    initInPlace(&off);
    update(&off, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });
    try testing.expectEqual(@as(u32, 1 + HUD_CROSSHAIR_INSTANCES), off.instance_count);
}

test "hit-marker squares straddle the centre in all four diagonal quadrants" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    const w: f32 = 1280.0;
    const h: f32 = 720.0;
    const cx: f32 = w * 0.5;
    const cy: f32 = h * 0.5;

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    // Body variant (headshot = false).
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = h, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 1.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

    // The four marks are the last four slots (their edges precede
    // them, death overlay is absent). Each must sit fully in its
    // diagonal quadrant: left marks end at/left of centre, right
    // marks start at/right of centre, likewise top/bottom — so the
    // crosshair's centre stays clear.
    const base = hud.instance_count - 4;
    const gap = HUD_HITMARKER_BODY_GAP_PX;
    const size = HUD_HITMARKER_BODY_SIZE_PX;
    var saw_nw = false;
    var saw_ne = false;
    var saw_sw = false;
    var saw_se = false;
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        const r = hud.instances[base + k].rect;
        // Square, sized per the body tunable.
        try testing.expectApproxEqAbs(size, r.z(), 1e-4);
        try testing.expectApproxEqAbs(size, r.w(), 1e-4);
        const left = r.x() < cx;
        const top = r.y() < cy;
        if (left and top) {
            saw_nw = true;
            // Inner corner sits exactly `gap` from centre.
            try testing.expectApproxEqAbs(cx - gap, r.x() + size, 1e-3);
            try testing.expectApproxEqAbs(cy - gap, r.y() + size, 1e-3);
        } else {
            if (!left and top) {
                saw_ne = true;
                try testing.expectApproxEqAbs(cx + gap, r.x(), 1e-3);
            } else {
                if (left and !top) {
                    saw_sw = true;
                    try testing.expectApproxEqAbs(cy + gap, r.y(), 1e-3);
                } else {
                    saw_se = true;
                    try testing.expectApproxEqAbs(cx + gap, r.x(), 1e-3);
                    try testing.expectApproxEqAbs(cy + gap, r.y(), 1e-3);
                }
            }
        }
    }
    try testing.expect(saw_nw and saw_ne and saw_sw and saw_se);
}

test "hit-marker: headshot reads tighter + fatter + gold vs body" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    const w: f32 = 1280.0;
    const h: f32 = 720.0;

    var body: HudFrame = undefined;
    initInPlace(&body);
    update(&body, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = h, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 1.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

    var head: HudFrame = undefined;
    initInPlace(&head);
    update(&head, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = h, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 1.0, .hitmarker_headshot = true, .dead = false, .respawn_remaining = 0.0 });

    const body_mark = body.instances[body.instance_count - 4].rect;
    const head_mark = head.instances[head.instance_count - 4].rect;

    // Shape/size is the primary channel: headshot squares are
    // fatter (bigger side) and pulled into a tighter cluster
    // (smaller gap) than body squares.
    try testing.expect(head_mark.z() > body_mark.z());
    try testing.expect(HUD_HITMARKER_HEAD_GAP_PX < HUD_HITMARKER_BODY_GAP_PX);

    // Colour is the secondary channel: gold head vs cool-white
    // body, and crucially neither is red — red stays reserved for
    // terminal states (the colour-collision constraint). We compare
    // the *un-premultiplied* base constants so the assertion is
    // independent of the decay alpha.
    try testing.expect(HUD_HITMARKER_HEAD_RGB.x() != HUD_HITMARKER_BODY_RGB.x());
    // "Not red" — a red accent would have R dominate G and B; both
    // our tints keep green + blue high relative to red's lead.
    try testing.expect(HUD_HITMARKER_BODY_RGB.z() > 0.5); // strong blue, cool white
    try testing.expect(HUD_HITMARKER_HEAD_RGB.y() > 0.6); // strong green → gold, not red
}
