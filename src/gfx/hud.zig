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
//! `HUD_INSTANCE_CAPACITY = 128`: total instances <= 128 keeps
//! `setVertexBytes:` at 128 * 32 B = 4096 B exactly. Apple's Metal
//! validation layer enforces a hard 4 KiB ceiling on `setVertexBytes:`
//! payloads (the limit is documented as 4 KiB on iOS / tvOS, but the
//! macOS validation layer enforces the same value via the newer
//! `setVertexBytes:length:attributeStride:atIndex:` selector that
//! gets invoked under the hood for buffer-binding-style instanced
//! draws). 4128 B trips a validation assertion that drops the HUD
//! draw entirely.
//!
//! Layout: 1 panel background + 127 bars = 128 instances. We don't
//! pre-pad to 128 anywhere -- the array's static cap *is* 128, and
//! the producer asserts at append.
//!
//! Why no MTLBuffer
//! ----------------
//! 4 KiB of instance data per frame is exactly Apple's documented
//! `setVertexBytes:` ceiling. Apple inlines the payload into the
//! command-buffer arena on submit, which avoids the triple-buffering
//! bookkeeping a transient `MTLBuffer` would need (CPU writes frame
//! N+1 while GPU reads frame N). Phase 7 will revisit when the HUD
//! grows past 4 KiB -- e.g. when a bitmap-font text overlay or
//! gameplay readouts (crosshair, ammo, health) push past 128
//! instances.
//!
//! Allocation discipline
//! ---------------------
//! `HudFrame` is a value type. The instance array lives inline. No
//! allocator touched per frame.

const std = @import("std");
const assert = std.debug.assert;

const frame_stats = @import("../telemetry/frame_stats.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const shaders = @import("shaders.zig");
// Downward import (gfx rank 3 → game rank 2; see build.zig's layer DAG):
// the scoreboard only needs the `MatchPhase` enum to pick a phase-pip
// colour. The match *data* (your/leader frag counts) arrives as plain
// `u16`s through `UpdateInputs`, so this leaf stays free of any deeper
// `game`/`sim` reach (CLAUDE rule 20: primitive args).
const match = @import("../game/match.zig");

// =============================================================================
// Public caps + tunables
// =============================================================================

/// Total HUD instance cap. 128 instances * 32 B = 4096 B, which is
/// exactly the Metal `setVertexBytes:` ceiling. CLAUDE rule 4 (cap
/// everything).
///
/// Slot layout (hit-feedback follow-up):
///   * `HUD_FLASH_INSTANCES` fullscreen muzzle-flash overlay
///     (drawn first so the panel + crosshair sit on top of it)
///   * 1 panel background
///   * up to `HUD_BAR_CAPACITY` frame-time histogram bars
///   * `HUD_CROSSHAIR_INSTANCES` crosshair tick rectangles
///   * `HUD_HITMARKER_INSTANCES` diagonal hit-confirm ticks (on top
///     of the crosshair so a connect reads over the firing flash)
///   * `HUD_SCOREBOARD_CAPACITY` seven-segment score readout + phase pip
///   * `HUD_DEATH_INSTANCES` death dim + respawn bar (topmost)
pub const HUD_INSTANCE_CAPACITY: u32 = 128;

/// Muzzle-flash instance budget (Pass 7.4). Exactly one fullscreen
/// rect blended on top of the world + FX output. We keep the slot
/// reserved even on idle frames so `HUD_BAR_CAPACITY` is a single
/// stable constant the comptime budget check can pin down — the
/// alternative (variable bar capacity depending on whether the
/// flash is active this frame) would require runtime arithmetic
/// at every comptime assert site, for one slot's worth of bar
/// history that the eye doesn't notice.
pub const HUD_FLASH_INSTANCES: u32 = 1;

/// Crosshair instance budget (Pass 7.3). 4 small rectangles arranged
/// in a CS-style hollow plus: top, bottom, left, right tick. A
/// centre dot would be a 5th instance; we leave it out so the
/// crossing of the two implied diagonals stays visually clean
/// against any background.
pub const HUD_CROSSHAIR_INSTANCES: u32 = 4;

/// Hit-marker instance budget (hit-feedback #1). Four small squares
/// in the diagonal quadrants (NE/NW/SE/SW) — a screen-space "hit
/// confirmed" mark that lands on a connecting *local-player* shot.
/// Why four diagonal squares and not a literal rotated `✕`: the
/// `shaders.HudInstance` ABI is an axis-aligned `rect` (x, y, w, h)
/// with no rotation lane (pinned 32 B / 4096 B ceiling), so a true
/// diagonal stroke is impossible without growing the ABI. Four
/// squares nestled in the *gaps* of the N/S/E/W hollow-plus
/// crosshair give the hit-marker its own visual channel — exactly
/// what the colour-collision constraint asks for (a distinct shape,
/// not just a colour, so the connect never blends into the firing
/// flash). Reserved as a fixed slot count (like `HUD_FLASH_INSTANCES`)
/// so `HUD_BAR_CAPACITY` stays one stable comptime constant; the
/// marks are only *emitted* when the decay intensity is positive.
pub const HUD_HITMARKER_INSTANCES: u32 = 4;

/// Shared budget for the two shield-meter rects or the death overlay. Three
/// rects, emitted only while the local player is dead: the
/// fullscreen dim, the respawn-bar track, and the draining fill.
/// Reserved as a fixed slot count (like `HUD_FLASH_INSTANCES`) so
/// `HUD_BAR_CAPACITY` stays a single stable comptime constant the
/// budget check can pin down -- the dead + flash + full-bar frame
/// is the worst case and must still fit the 4096 B ceiling.
pub const HUD_DEATH_INSTANCES: u32 = 3;

/// Seven-segment scoreboard budget (Milestone 1, §7). The always-on
/// readout is three numbers (your frags, your deaths, the current
/// leader's frags), each a fixed two digits, plus two one-rect
/// separators and a one-rect phase pip. A seven-segment digit lights
/// at most all 7 segments (CLAUDE rule 4 — budget the `8`, not the
/// average ~5 lit), so the worst case is
/// `HUD_SCORE_NUMBERS * HUD_SCORE_DIGITS * 7 + 2 + 1 = 45`.
///
/// Why seven-segment and not a bitmap font (CLAUDE rule 16 — say why):
/// the `shaders.HudInstance` ABI is a textureless axis-aligned `rect`
/// + `color`, so a 5×7 bitmap glyph would cost ~1 quad per lit pixel
/// (~12–18 quads/digit) — a 40-glyph board blows the 128 ceiling six
/// times over and would need a new sampler + atlas + PSO path. Seven
/// segments reuse the exact primitive the HUD already emits.
///
/// Reserved as a fixed slot count (like the flash/death/hit-marker
/// budgets) so `HUD_BAR_CAPACITY` stays a single stable comptime
/// constant. We carve it out of the 128 rather than gate the
/// histogram off, because the *always-on* kills|deaths|leader readout
/// is small enough to coexist with the (slightly shorter) bar history — the
/// mutual-exclusion gate the milestone describes is only needed for
/// the deferred full "top-N" board (§9), not this v1 readout.
pub const HUD_SCORE_NUMBERS: u32 = 3; // kills, deaths, leader's frags.
pub const HUD_SCORE_DIGITS: u32 = 2; // frag limit is 30 → two digits.
pub const HUD_SCORE_SEPARATOR_INSTANCES: u32 = 2; // two centred dots.
pub const HUD_PHASE_PIP_INSTANCES: u32 = 1; // non-textual phase signal.
pub const HUD_SCOREBOARD_CAPACITY: u32 =
    HUD_SCORE_NUMBERS * HUD_SCORE_DIGITS * SEVEN_SEGMENT_COUNT +
    HUD_SCORE_SEPARATOR_INSTANCES + HUD_PHASE_PIP_INSTANCES;

/// One bar per recent frame. = `HUD_INSTANCE_CAPACITY - 1 (panel) -
/// HUD_FLASH_INSTANCES - HUD_DEATH_INSTANCES - HUD_CROSSHAIR_INSTANCES
/// - HUD_HITMARKER_INSTANCES - HUD_SCOREBOARD_CAPACITY`. Sized so the
/// worst-case frame (dead + flashing + hit-confirmed + a full
/// `88|88|88` scoreboard + full bar history) hits the 4096 B ceiling on
/// the nose; producing one extra instance would trip Metal's validation
/// assertion. The scoreboard reservation shortened the bar history from
/// 115 to its current value — an explicit, in-spirit trade (§7: shrink
/// the histogram so the always-on board coexists).
pub const HUD_BAR_CAPACITY: u32 =
    HUD_INSTANCE_CAPACITY - 1 - HUD_FLASH_INSTANCES - HUD_DEATH_INSTANCES -
    HUD_CROSSHAIR_INSTANCES - HUD_HITMARKER_INSTANCES - HUD_SCOREBOARD_CAPACITY;

comptime {
    assert(HUD_BAR_CAPACITY > 0);
    assert(HUD_INSTANCE_CAPACITY >=
        HUD_FLASH_INSTANCES + HUD_DEATH_INSTANCES + 1 + HUD_BAR_CAPACITY +
            HUD_CROSSHAIR_INSTANCES + HUD_HITMARKER_INSTANCES +
            HUD_SCOREBOARD_CAPACITY);
    assert(HUD_INSTANCE_CAPACITY <= limits.MAX_INSTANCES_PER_DRAW);
    // Stays at or under Apple's documented `setVertexBytes:` ceiling.
    // Going over by even 32 B (one extra instance) trips the
    // validation layer's assertion and silently drops the HUD draw.
    assert(HUD_INSTANCE_CAPACITY * @sizeOf(shaders.HudInstance) <= 4096);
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

// Crosshair tunables (Pass 7.3). All values in *pixels*; the HUD
// vertex shader does the pixel-to-NDC conversion.

/// Distance from the screen centre to the inner edge of each tick,
/// in pixels. CS uses ~6 px at 1024x768; we go slightly larger
/// (8 px) so it reads at modern 1920x1080. A future settings menu
/// will expose this as `cl_crosshair_gap`.
pub const HUD_CROSSHAIR_GAP_PX: f32 = 8.0;

/// Length of each crosshair tick, in pixels (the long axis).
/// Tick = 8 px gap + 6 px length; total reach from centre = 14 px.
pub const HUD_CROSSHAIR_LENGTH_PX: f32 = 6.0;

/// Thickness of each crosshair tick, in pixels (the short axis).
/// 2 px reads cleanly at 1x scale and is divisible at 2x retina.
pub const HUD_CROSSHAIR_THICKNESS_PX: f32 = 2.0;

/// Crosshair colour when the player is *not* firing. Linear-space
/// premultiplied RGBA with `a = 0.85` so it's visible against any
/// background but doesn't fully obscure the pixel underneath.
pub const HUD_CROSSHAIR_COLOR_IDLE: math.Vec4 = math.Vec4.init(0.95, 0.95, 0.95, 0.85);

/// Crosshair colour on the firing tick. Bright red — the same
/// signal as the bar `BAD` colour so it visually rhymes with a
/// budget breach. The single-tick flash decays to `IDLE` by the
/// next render frame because `PLAYER_FLAG_FIRING` is set for one
/// sim tick only (Pass 7.3 `weapons.update` clears it next tick).
pub const HUD_CROSSHAIR_COLOR_FIRING: math.Vec4 = math.Vec4.init(1.0, 0.30, 0.25, 1.0);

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
/// At 0.18 the source-over blend adds a brief, subtle warm-white
/// pulse without washing the whole frame. The earlier 0.55 tinted
/// ~55% of the *entire* screen on every shot — it buried the tracer
/// streak and read as a strobe rather than a muzzle flash. A
/// fullscreen overlay is a blunt instrument for a muzzle flash; a
/// future pass may localise it (vignette or a muzzle quad near the
/// crosshair), but a low-alpha pulse is the cheap fix that stops it
/// dominating. Tune up toward ~0.30 if you want more punch.
pub const HUD_FLASH_PEAK_ALPHA: f32 = 0.18;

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
// Pixel-space like the crosshair. Headshot vs body is carried in
// SHAPE/SIZE first and colour second (per HIT_FEEDBACK.md's
// colour-collision constraint): a headshot pulls the four marks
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

// Scoreboard (Milestone 1, §7). A seven-segment ("alarm-clock")
// readout in the top-right corner: your frag count, your death count,
// the current leader's frag count, separator dots between the numbers,
// and a phase pip. All pixel-space,
// top-left origin, like every other HUD element. Colours are opaque
// (alpha 1.0) straight RGBA — the HUD PSO blends source-over, and an
// opaque digit reads cleanly over the lit scene without the premul
// dance the translucent flash/death rects need.

/// Digit cell size (pixels). A digit is a 7-segment grid `W` wide by
/// `H` tall with stroke thickness `T`; the comptime template below
/// lays the seven rects out inside this cell. Sized to read at the
/// 2560×1440-on-Retina default without crowding the histogram across
/// the top edge.
pub const HUD_DIGIT_WIDTH_PX: f32 = 11.0;
pub const HUD_DIGIT_HEIGHT_PX: f32 = 18.0;
pub const HUD_DIGIT_THICKNESS_PX: f32 = 3.0;

/// Gap between the two digits of one number (pixels).
pub const HUD_DIGIT_GAP_PX: f32 = 4.0;

/// Gap on each side of the separator dot, between the two numbers
/// (pixels).
pub const HUD_SCORE_GROUP_GAP_PX: f32 = 8.0;

/// Phase pip: a small square left of the readout that signals the
/// match phase without glyphs (§7 — seven-segment is digits only).
/// `SIZE` is the square's side; `GAP` separates it from the first
/// digit.
pub const HUD_PHASE_PIP_SIZE_PX: f32 = 12.0;
pub const HUD_PHASE_PIP_GAP_PX: f32 = 8.0;

/// Largest score the two-digit readout can show. A value past this
/// clamps to `99` for display (the digit extraction stays a clean
/// `% 10` / `/ 10`); v1's `MATCH_FRAG_LIMIT_DEFAULT` is 30, so the
/// match ends long before this matters — the clamp is pure defensive
/// negative space (CLAUDE rule 11) for a misconfigured high limit.
pub const HUD_SCORE_VALUE_MAX: u16 = 99;

/// Your-frags (kills) digit colour: near-white cyan, opaque. Distinct
/// from the deaths salmon and the leader's gold so the three numbers
/// never read as one figure.
pub const HUD_SCORE_YOU_COLOR: math.Vec4 = math.Vec4.init(0.85, 0.95, 1.0, 1.0);

/// Your-deaths digit colour: warm salmon, opaque. Reads as "damage
/// taken" — deliberately warmer than the cyan kills and clear of the
/// leader's gold, so the middle number stands on its own.
pub const HUD_SCORE_DEATHS_COLOR: math.Vec4 = math.Vec4.init(0.95, 0.50, 0.45, 1.0);

/// Leader-frags digit colour: warm gold, opaque. During `.over` the
/// leader is the winner, so the gold doubles as the "who won" signal
/// alongside the phase pip.
pub const HUD_SCORE_LEADER_COLOR: math.Vec4 = math.Vec4.init(1.0, 0.82, 0.30, 1.0);

/// Separator-dot colour: dim neutral white. Reads as a divider between
/// the scores without competing with any digit colour.
pub const HUD_SCORE_SEPARATOR_COLOR: math.Vec4 = math.Vec4.init(0.7, 0.7, 0.7, 0.85);

/// Phase-pip colours, one per `MatchPhase`. Yellow = warmup (input
/// live, scoring frozen), green = live (frags count), red = over
/// (winner decided, scoreboard frozen). Mirrors the histogram's
/// good/warn/bad palette so the "red = stop" language stays shared
/// across the HUD (CLAUDE rule 16).
pub const HUD_PHASE_PIP_COLOR_WARMUP: math.Vec4 = math.Vec4.init(0.95, 0.85, 0.20, 0.95);
pub const HUD_PHASE_PIP_COLOR_LIVE: math.Vec4 = math.Vec4.init(0.30, 0.85, 0.30, 0.95);
pub const HUD_PHASE_PIP_COLOR_OVER: math.Vec4 = math.Vec4.init(0.90, 0.25, 0.25, 0.98);

// =============================================================================
// HudFrame
// =============================================================================

/// One frame's worth of HUD instance data, ready to upload via
/// `setVertexBytes:`. Owned inline by `Engine`. The renderer reads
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
    /// Gates the death overlay: when true, a fullscreen dim + a
    /// draining respawn bar are appended last (topmost). The engine
    /// derives it from sim's health table.
    dead: bool,
    /// Fraction of the respawn window still left, in `[0, 1]` -- 1.0
    /// the instant the player dies, draining to 0.0 at respawn-ready.
    /// Ignored when `dead` is false.
    respawn_remaining: f32,
    /// Shield fraction from the authoritative player state; null before
    /// it arrives or while dead. Zero still draws the empty track.
    shield_remaining: ?f32 = null,
    /// Gates the seven-segment scoreboard: when true, the
    /// kills/deaths/leader readout + phase pip are appended. The engine passes `true`
    /// every frame in v1 (the match state machine is always running,
    /// so the board is always-on); the flag is the explicit hook for
    /// the deferred "hold Tab" / over-only full board (§9) and the
    /// histogram mutual-exclusion gate. CLAUDE rule 11: positive form.
    ///
    /// The five scoreboard fields carry inert defaults (board off,
    /// zeroed) so the HUD's focused unit tests need not spell them out
    /// — the same backward-compatible-addition rationale `net/cli.zig`'s
    /// `Config` documents. The one real call site (`frame_loop`) still
    /// passes all five explicitly (CLAUDE rule 19).
    show_scoreboard: bool = false,
    /// Current match phase, drives the non-textual phase pip colour
    /// (warmup/live/over). Ignored when `show_scoreboard` is false.
    match_phase: match.MatchPhase = .live,
    /// The local player's frag count (left number, kills). Clamped to
    /// `HUD_SCORE_VALUE_MAX` for the two-digit display. Ignored when
    /// `show_scoreboard` is false.
    your_frags: u16 = 0,
    /// The local player's death count (middle number). Clamped to
    /// `HUD_SCORE_VALUE_MAX` like the others. Ignored when
    /// `show_scoreboard` is false.
    your_deaths: u16 = 0,
    /// The current leader's frag count (right number) -- the running
    /// max across the frag table, resolved engine-side. During
    /// `.over` this is the winner's score. Ignored when
    /// `show_scoreboard` is false.
    leader_frags: u16 = 0,
};

/// Rebuild the instance list for the current frame: muzzle-flash →
/// histogram panel + bars → crosshair → hit-marker → scoreboard →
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
    appendHistogram(self, inputs.stats, inputs.display_refresh_hz);

    // Crosshair after the panel + bars so it sits on top of them in
    // submission order. Metal honours submission order for
    // overlapping primitives within the same draw call --
    // `instances[i+1]` blends over `instances[i]` because both emit
    // at depth 0 and the HUD pass disables depth testing.
    appendCrosshair(self, inputs.drawable_width_px, inputs.drawable_height_px, inputs.firing);

    // Hit-marker on top of the crosshair so a connect reads *over*
    // the firing flash rather than under it (the whole point of #1:
    // a positive "you hit" signal the firing-red crosshair doesn't
    // already provide). Skip the four slots entirely when the decay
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

    // Seven-segment scoreboard: the always-on kills | deaths | leader
    // frag readout plus a non-textual phase pip, top-right corner. After the
    // hit-marker so the digits sit above the crosshair cluster, but
    // before the death overlay so a dead player's dim covers the board
    // too (you can't score while dead). Skipped entirely when the
    // engine gates it off. CLAUDE rule 11: positive form ("shown draws
    // the board").
    if (inputs.show_scoreboard) {
        appendScoreboard(
            self,
            inputs.drawable_width_px,
            inputs.your_frags,
            inputs.your_deaths,
            inputs.leader_frags,
            inputs.match_phase,
        );
    }

    // Death overlay strictly last so the dim + respawn bar sit on
    // top of everything else, including the crosshair (a dead player
    // can't aim, so dimming the reticle reinforces the state). Emits
    // nothing when alive. CLAUDE rule 11: positive form ("dead draws
    // the overlay").
    if (inputs.dead) {
        appendDeathOverlay(self, inputs.drawable_width_px, inputs.drawable_height_px, inputs.respawn_remaining);
    } else if (inputs.shield_remaining) |remaining| {
        appendShieldMeter(self, inputs.drawable_width_px, inputs.drawable_height_px, remaining);
    }
}

fn appendShieldMeter(self: *HudFrame, width_px: f32, height_px: f32, remaining: f32) void {
    assert(remaining >= 0.0);
    assert(remaining <= 1.0);
    assert(self.instance_count + 2 <= HUD_INSTANCE_CAPACITY);
    const width = width_px * 0.22;
    const height = height_px * 0.009;
    const left = (width_px - width) * 0.5;
    const top = height_px * 0.06;
    appendInstance(self, .{
        .rect = math.Vec4.init(left, top, width, height),
        .color = math.Vec4.init(0.02, 0.03, 0.04, 0.8),
    });
    if (remaining > 0) appendInstance(self, .{
        .rect = math.Vec4.init(left, top, width * remaining, height),
        .color = math.Vec4.init(0.23, 0.77, 0.95, 1.0),
    });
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

/// Append the 4-tick crosshair to the current HUD frame. Called
/// from `update` after the bars are emitted so the crosshair lands
/// in slots `[1 + bar_count .. 1 + bar_count + HUD_CROSSHAIR_INSTANCES)`.
///
/// Layout (4 ticks, hollow plus, no centre dot):
///
///   .  ^  .       (top tick: thin, gap+length tall, centred horizontally)
///   <  +  >       (left/right ticks: gap+length wide, thin)
///   .  v  .       (bottom tick: mirror of top)
///
/// The ticks are placed exactly `HUD_CROSSHAIR_GAP_PX` from the
/// screen centre on the inner edge, growing outward by
/// `HUD_CROSSHAIR_LENGTH_PX`.
fn appendCrosshair(self: *HudFrame, viewport_w: f32, viewport_h: f32, firing: bool) void {
    assert(self.instance_count + HUD_CROSSHAIR_INSTANCES <= HUD_INSTANCE_CAPACITY);
    const cx = viewport_w * 0.5;
    const cy = viewport_h * 0.5;
    const gap = HUD_CROSSHAIR_GAP_PX;
    const len = HUD_CROSSHAIR_LENGTH_PX;
    const th = HUD_CROSSHAIR_THICKNESS_PX;
    const half_th = th * 0.5;
    const color = if (firing) HUD_CROSSHAIR_COLOR_FIRING else HUD_CROSSHAIR_COLOR_IDLE;

    // Top tick. `rect.x` is the left edge; centre minus half
    // thickness. `rect.y` is the top edge; the tick's bottom edge
    // sits at `cy - gap`, so its top is `cy - gap - len`.
    appendInstance(self, .{
        .rect = math.Vec4.init(cx - half_th, cy - gap - len, th, len),
        .color = color,
    });
    // Bottom tick.
    appendInstance(self, .{
        .rect = math.Vec4.init(cx - half_th, cy + gap, th, len),
        .color = color,
    });
    // Left tick.
    appendInstance(self, .{
        .rect = math.Vec4.init(cx - gap - len, cy - half_th, len, th),
        .color = color,
    });
    // Right tick.
    appendInstance(self, .{
        .rect = math.Vec4.init(cx + gap, cy - half_th, len, th),
        .color = color,
    });
}

// =============================================================================
// Hit-marker
// =============================================================================

/// Append the four diagonal hit-confirm squares to the current HUD
/// frame. Called from `update` only when `intensity > 0`. Always
/// emits exactly `HUD_HITMARKER_INSTANCES` (4) instances so the slot
/// reservation is fixed.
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
    const gap: f32, const size: f32, const rgb: math.Vec4 = switch (kind) {
        .body => .{ HUD_HITMARKER_BODY_GAP_PX, HUD_HITMARKER_BODY_SIZE_PX, HUD_HITMARKER_BODY_RGB },
        .head => .{ HUD_HITMARKER_HEAD_GAP_PX, HUD_HITMARKER_HEAD_SIZE_PX, HUD_HITMARKER_HEAD_RGB },
        .kill => .{ HUD_KILL_MARKER_GAP_PX, HUD_KILL_MARKER_SIZE_PX, HUD_KILL_MARKER_RGB },
    };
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

    // NW.
    appendInstance(self, .{
        .rect = math.Vec4.init(left_x, top_y, size, size),
        .color = color,
    });
    // NE.
    appendInstance(self, .{
        .rect = math.Vec4.init(right_x, top_y, size, size),
        .color = color,
    });
    // SW.
    appendInstance(self, .{
        .rect = math.Vec4.init(left_x, bottom_y, size, size),
        .color = color,
    });
    // SE.
    appendInstance(self, .{
        .rect = math.Vec4.init(right_x, bottom_y, size, size),
        .color = color,
    });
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

// =============================================================================
// Scoreboard (seven-segment)
// =============================================================================
//
// A textureless score readout built from the same axis-aligned
// `HudInstance` rect the rest of the HUD emits. Each decimal digit is
// a classic seven-segment cell: three horizontal bars (top/middle/
// bottom) and four vertical bars (the two left + two right strokes).
// A comptime `[10]u7` table picks which of the seven light per digit;
// a comptime rect template places the seven inside one cell. The
// appenders translate the template by each digit's origin — no
// per-frame trig, no allocation (CLAUDE rule 2/20).

/// Segments per digit cell. Pinned so the mask width (`u7`), the
/// template length, and the `HUD_SCOREBOARD_CAPACITY` budget all key
/// off one constant (CLAUDE rule 4/18).
pub const SEVEN_SEGMENT_COUNT: u32 = 7;

// Segment bit indices within a digit mask. Standard calculator
// labelling a..g; `g` is the middle bar. The template array below is
// indexed by these same values, so a lit bit `i` maps directly to
// `DIGIT_TEMPLATE[i]`.
const SEG_A: u3 = 0; // top horizontal
const SEG_B: u3 = 1; // upper-right vertical
const SEG_C: u3 = 2; // lower-right vertical
const SEG_D: u3 = 3; // bottom horizontal
const SEG_E: u3 = 4; // lower-left vertical
const SEG_F: u3 = 5; // upper-left vertical
const SEG_G: u3 = 6; // middle horizontal

/// Which segments light for digits 0..9. Bit `i` set ↔ segment `i`
/// (see `SEG_*`) is lit. Worst case is `8` (all seven), which is
/// exactly what `HUD_SCORE_DIGITS * 7` budgets against (CLAUDE
/// rule 4 — budget the `8`, not the average).
const DIGIT_SEGMENTS: [10]u7 = .{
    0b0111111, // 0: a b c d e f
    0b0000110, // 1: b c
    0b1011011, // 2: a b d e g
    0b1001111, // 3: a b c d g
    0b1100110, // 4: b c f g
    0b1101101, // 5: a c d f g
    0b1111101, // 6: a c d e f g
    0b0000111, // 7: a b c
    0b1111111, // 8: a b c d e f g
    0b1101111, // 9: a b c d f g
};

/// Per-segment rects in cell-local pixels (top-left origin), indexed
/// by `SEG_*`. Built once at comptime from the digit-cell geometry so
/// the seven strokes meet cleanly at the corners (horizontals inset by
/// `T` on each side; verticals split above/below the middle bar). A
/// `Vec4` is `(x, y, w, h)`, matching `HudInstance.rect`.
const DIGIT_TEMPLATE: [SEVEN_SEGMENT_COUNT]math.Vec4 = buildDigitTemplate();

fn buildDigitTemplate() [SEVEN_SEGMENT_COUNT]math.Vec4 {
    @setEvalBranchQuota(2000);
    const w: f32 = HUD_DIGIT_WIDTH_PX;
    const h: f32 = HUD_DIGIT_HEIGHT_PX;
    const t: f32 = HUD_DIGIT_THICKNESS_PX;
    // Top of the middle bar; the verticals split into an upper run
    // (`T..mid_y`) and a lower run (`mid_y+T..H-T`).
    const mid_y: f32 = (h - t) / 2.0;
    const horiz_w: f32 = w - 2.0 * t; // inset so corners don't double up.
    const upper_h: f32 = mid_y - t;
    const lower_h: f32 = h - mid_y - 2.0 * t;
    // The cell must be large enough that every stroke has positive
    // extent, or a digit would emit degenerate (zero-area) rects
    // (CLAUDE rule 18: prove the geometry, don't assume it).
    assert(horiz_w > 0);
    assert(upper_h > 0);
    assert(lower_h > 0);

    var template: [SEVEN_SEGMENT_COUNT]math.Vec4 = undefined;
    template[SEG_A] = math.Vec4.init(t, 0.0, horiz_w, t);
    template[SEG_B] = math.Vec4.init(w - t, t, t, upper_h);
    template[SEG_C] = math.Vec4.init(w - t, mid_y + t, t, lower_h);
    template[SEG_D] = math.Vec4.init(t, h - t, horiz_w, t);
    template[SEG_E] = math.Vec4.init(0.0, mid_y + t, t, lower_h);
    template[SEG_F] = math.Vec4.init(0.0, t, t, upper_h);
    template[SEG_G] = math.Vec4.init(t, mid_y, horiz_w, t);
    return template;
}

/// Append one seven-segment digit at `(origin_x, origin_y)` (the
/// cell's top-left). Emits one rect per lit segment — between 2 (the
/// `1`) and 7 (the `8`) instances. The caller reserves the worst case
/// up front, so this only restates the cell-level bound (CLAUDE
/// rule 3). Primitive args, no `self`-field chasing in the inner walk
/// (CLAUDE rule 20).
fn appendSevenSegDigit(
    self: *HudFrame,
    digit: u8,
    origin_x: f32,
    origin_y: f32,
    color: math.Vec4,
) void {
    assert(digit < 10);
    assert(self.instance_count + SEVEN_SEGMENT_COUNT <= HUD_INSTANCE_CAPACITY);
    const mask: u7 = DIGIT_SEGMENTS[digit];
    inline for (0..SEVEN_SEGMENT_COUNT) |seg| {
        // Positive form (CLAUDE rule 11): a set bit lights the segment.
        if ((mask >> @as(u3, @intCast(seg))) & 1 == 1) {
            const cell = DIGIT_TEMPLATE[seg];
            appendInstance(self, .{
                .rect = math.Vec4.init(
                    origin_x + cell.x(),
                    origin_y + cell.y(),
                    cell.z(),
                    cell.w(),
                ),
                .color = color,
            });
        }
    }
}

/// Append a fixed two-digit number (leading zero, alarm-clock style)
/// starting at `(origin_x, origin_y)`. Returns the x just past the
/// number's right edge so the caller can chain the next element
/// without re-deriving the width. Values past `HUD_SCORE_VALUE_MAX`
/// clamp to `99` (defensive — the match ends at the frag limit long
/// before this; see `HUD_SCORE_VALUE_MAX`).
fn appendScoreNumber(
    self: *HudFrame,
    value: u16,
    origin_x: f32,
    origin_y: f32,
    color: math.Vec4,
) f32 {
    const shown: u16 = if (value <= HUD_SCORE_VALUE_MAX) value else HUD_SCORE_VALUE_MAX;
    const tens: u8 = @intCast(shown / 10);
    const ones: u8 = @intCast(shown % 10);
    // The clamp guarantees both digits land in 0..9 (CLAUDE rule 11).
    assert(tens < 10);
    assert(ones < 10);
    const advance: f32 = HUD_DIGIT_WIDTH_PX + HUD_DIGIT_GAP_PX;
    appendSevenSegDigit(self, tens, origin_x, origin_y, color);
    appendSevenSegDigit(self, ones, origin_x + advance, origin_y, color);
    return origin_x + HUD_SCORE_DIGITS * HUD_DIGIT_WIDTH_PX +
        (HUD_SCORE_DIGITS - 1) * HUD_DIGIT_GAP_PX;
}

/// Resolve the phase pip's colour. One place so the pip can't drift
/// out of sync with the phase enum (CLAUDE rule 10); exhaustive switch
/// so a future phase forces a colour decision (CLAUDE rule 11).
fn phasePipColor(phase: match.MatchPhase) math.Vec4 {
    return switch (phase) {
        .warmup => HUD_PHASE_PIP_COLOR_WARMUP,
        .live => HUD_PHASE_PIP_COLOR_LIVE,
        .over => HUD_PHASE_PIP_COLOR_OVER,
    };
}

/// One separator dot, vertically centred in the digit cell. Two of
/// these divide the three score numbers (kills | deaths | leader);
/// factored out so the pair can't drift apart (CLAUDE rule 10). `cell_top_y`
/// is the number's top edge, so the dot centres against the digits.
fn appendScoreSeparator(self: *HudFrame, origin_x: f32, cell_top_y: f32) void {
    const cell_h: f32 = HUD_DIGIT_HEIGHT_PX;
    const sep_w: f32 = HUD_DIGIT_THICKNESS_PX; // a small square dot.
    appendInstance(self, .{
        .rect = math.Vec4.init(origin_x, cell_top_y + (cell_h - sep_w) * 0.5, sep_w, sep_w),
        .color = HUD_SCORE_SEPARATOR_COLOR,
    });
}

/// Append the always-on scoreboard to the top-right corner: a phase
/// pip, then `kills | deaths | leader` — the local player's frag count,
/// a separator dot, the local player's death count, a separator dot,
/// and the current leader's frag count. Always reserves
/// `HUD_SCOREBOARD_CAPACITY` slots (the `88|88|88` worst case); fewer
/// are emitted when segments are dark, but the reservation is fixed so
/// the budget is a single comptime constant. Anchored to the right edge
/// so the readout grows leftward and never collides with the top-left
/// histogram panel.
///
/// Only `viewport_w` is needed (not height): the board hugs the top
/// edge at `HUD_PADDING_Y`, like the panel.
fn appendScoreboard(
    self: *HudFrame,
    viewport_w: f32,
    your_frags: u16,
    your_deaths: u16,
    leader_frags: u16,
    phase: match.MatchPhase,
) void {
    assert(viewport_w > 0);
    // Reservation invariant (CLAUDE rule 3): the worst-case slot count
    // must fit what `HUD_BAR_CAPACITY` was shrunk to make room for.
    assert(self.instance_count + HUD_SCOREBOARD_CAPACITY <= HUD_INSTANCE_CAPACITY);

    const pip_size: f32 = HUD_PHASE_PIP_SIZE_PX;
    const cell_h: f32 = HUD_DIGIT_HEIGHT_PX;
    const number_w: f32 = HUD_SCORE_DIGITS * HUD_DIGIT_WIDTH_PX +
        (HUD_SCORE_DIGITS - 1) * HUD_DIGIT_GAP_PX;
    const sep_w: f32 = HUD_DIGIT_THICKNESS_PX; // a small square dot.
    const group_gap: f32 = HUD_SCORE_GROUP_GAP_PX;

    // pip | gap | kills | (gap sep gap) | deaths | (gap sep gap) | leader.
    const sep_span: f32 = group_gap + sep_w + group_gap;
    const total_w: f32 = pip_size + HUD_PHASE_PIP_GAP_PX + number_w +
        sep_span + number_w + sep_span + number_w;
    const origin_x: f32 = viewport_w - HUD_PADDING_X - total_w;
    const origin_y: f32 = HUD_PADDING_Y;

    // Phase pip, vertically centred against the digit cell.
    appendInstance(self, .{
        .rect = math.Vec4.init(origin_x, origin_y + (cell_h - pip_size) * 0.5, pip_size, pip_size),
        .color = phasePipColor(phase),
    });

    // kills (cyan) | deaths (salmon) | leader (gold), each preceded by a
    // separator dot. `appendScoreNumber` returns the right edge so the
    // layout chains without re-deriving widths (CLAUDE rule 18).
    const you_x: f32 = origin_x + pip_size + HUD_PHASE_PIP_GAP_PX;
    const you_end: f32 = appendScoreNumber(self, your_frags, you_x, origin_y, HUD_SCORE_YOU_COLOR);

    const sep1_x: f32 = you_end + group_gap;
    appendScoreSeparator(self, sep1_x, origin_y);

    const deaths_x: f32 = sep1_x + sep_w + group_gap;
    const deaths_end: f32 = appendScoreNumber(self, your_deaths, deaths_x, origin_y, HUD_SCORE_DEATHS_COLOR);

    const sep2_x: f32 = deaths_end + group_gap;
    appendScoreSeparator(self, sep2_x, origin_y);

    const leader_x: f32 = sep2_x + sep_w + group_gap;
    _ = appendScoreNumber(self, leader_frags, leader_x, origin_y, HUD_SCORE_LEADER_COLOR);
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

inline fn appendInstance(self: *HudFrame, inst: shaders.HudInstance) void {
    assert(self.instance_count < HUD_INSTANCE_CAPACITY);
    self.instances[self.instance_count] = inst;
    self.instance_count += 1;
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

    // 1 panel + 5 bars + 4 crosshair instances; no flash when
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

    // The first crosshair instance is the top tick at slot
    // [1] (panel at [0]; no bars when stats is empty). Compare
    // against the constant values rather than an inter-test
    // equality so a future colour tweak still leaves a clear
    // failure message.
    const idle_top = hud_idle.instances[1];
    const firing_top = hud_firing.instances[1];
    try testing.expectEqual(HUD_CROSSHAIR_COLOR_IDLE.x(), idle_top.color.x());
    try testing.expectEqual(HUD_CROSSHAIR_COLOR_FIRING.x(), firing_top.color.x());
    try testing.expect(idle_top.color.x() != firing_top.color.x());
}

test "crosshair sits on the screen centre" {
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
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = h, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });

    // Top tick: x at cx - half_th, y above centre. Slots when
    // `flash_intensity = 0.0`:
    //   [0] = panel
    //   [1] = top tick     (slot index = 1)
    //   [2] = bottom tick
    //   [3] = left tick
    //   [4] = right tick
    const top = hud.instances[1];
    try testing.expect(@abs(top.rect.x() - (cx - HUD_CROSSHAIR_THICKNESS_PX * 0.5)) < 1e-3);
    try testing.expect(@abs(top.rect.y() - (cy - HUD_CROSSHAIR_GAP_PX - HUD_CROSSHAIR_LENGTH_PX)) < 1e-3);

    const right = hud.instances[4];
    try testing.expect(@abs(right.rect.x() - (cx + HUD_CROSSHAIR_GAP_PX)) < 1e-3);
    try testing.expect(@abs(right.rect.y() - (cy - HUD_CROSSHAIR_THICKNESS_PX * 0.5)) < 1e-3);
}

test "HUD instance budget: flash + panel + max bars + crosshair + hitmarker + scoreboard fits exactly" {
    // Catch a silent budget regression at test time. CLAUDE rule 4
    // (cap everything) — the comptime block above asserts the size
    // budget; this asserts the slot accounting, now including the
    // scoreboard reservation carved out for Milestone 1 §7.
    try testing.expectEqual(
        HUD_INSTANCE_CAPACITY,
        HUD_FLASH_INSTANCES + HUD_DEATH_INSTANCES + 1 + HUD_BAR_CAPACITY +
            HUD_CROSSHAIR_INSTANCES + HUD_HITMARKER_INSTANCES +
            HUD_SCOREBOARD_CAPACITY,
    );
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

test "update never overflows HUD_INSTANCE_CAPACITY at the dead + flash + full-bar + full-scoreboard worst case" {
    // Record `HUD_BAR_CAPACITY * 2` frames so the ring saturates at
    // its capacity; bar_count clamps to HUD_BAR_CAPACITY. The true
    // worst case is every overlay active at once: flash on
    // (intensity = 1.0), dead (the 3 death-overlay rects), the
    // hit-marker (4 slots, armed only when intensity > 0), AND a
    // fully-lit `88|88|88` scoreboard (every segment of all six
    // digits, all three numbers — the 45-slot reservation maxed). Total
    // = HUD_FLASH_INSTANCES + HUD_DEATH_INSTANCES + 1 panel +
    // HUD_BAR_CAPACITY bars + crosshair + hitmarker +
    // HUD_SCOREBOARD_CAPACITY, which must equal HUD_INSTANCE_CAPACITY
    // exactly -- every other combination is strictly less. A
    // regression here would trip Metal's 4096 B `setVertexBytes:`
    // ceiling. All three numbers at 88 force all seven segments of
    // each digit lit, exercising the true `HUD_SCOREBOARD_CAPACITY` peak.
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);
    stats.report_interval_ns = std.math.maxInt(u64);

    var i: u32 = 0;
    while (i < HUD_BAR_CAPACITY * 2) : (i += 1) frame_stats.recordFrame(&stats, 1_000_000);

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 1.0, .hitmarker_intensity = 1.0, .hitmarker_headshot = true, .dead = true, .respawn_remaining = 1.0, .show_scoreboard = true, .match_phase = .over, .your_frags = 88, .your_deaths = 88, .leader_frags = 88 });

    try testing.expectEqual(HUD_INSTANCE_CAPACITY, hud.instance_count);
}

test "shield meter fills to the reported fraction and leaves an empty track at zero" {
    // At partial charge the fill must stop before the track does.
    @import("../platform/clock.zig").init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);
    var hud: HudFrame = undefined;
    initInPlace(&hud);
    var inputs: UpdateInputs = .{
        .stats = &stats,
        .display_refresh_hz = 60.0,
        .drawable_width_px = 1920.0,
        .drawable_height_px = 1080.0,
        .firing = false,
        .flash_intensity = 0,
        .hitmarker_intensity = 0,
        .hitmarker_headshot = false,
        .dead = false,
        .respawn_remaining = 0,
        .shield_remaining = 0.25,
    };
    update(&hud, inputs);
    const track = hud.instances[hud.instance_count - 2];
    const fill = hud.instances[hud.instance_count - 1];
    try testing.expectApproxEqAbs(@as(f32, 105.6), fill.rect.z(), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 960), track.rect.x() + track.rect.z() * 0.5, 0.01);

    const count_with_fill = hud.instance_count;
    inputs.shield_remaining = 0;
    update(&hud, inputs);
    try testing.expectEqual(count_with_fill - 1, hud.instance_count);
    try testing.expectEqual(track.rect, hud.instances[hud.instance_count - 1].rect);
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

    // Total instance count = 1 flash + 1 panel + 4 crosshair (no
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

    // Alive: no death instances. Empty stats ring -> panel + 4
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

test "update emits four hit-marker squares when intensity > 0, skips them at 0" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    // Marker on: baseline (panel + crosshair) plus exactly the four
    // hit-marker slots. No flash, no death, empty stats ring.
    var on: HudFrame = undefined;
    initInPlace(&on);
    update(&on, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 1.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0 });
    try testing.expectEqual(
        @as(u32, 1 + HUD_CROSSHAIR_INSTANCES + HUD_HITMARKER_INSTANCES),
        on.instance_count,
    );

    // Marker off: the four slots vanish (same skip policy as the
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

    // The four marks are the last four slots (crosshair precedes
    // them, death overlay is absent). Each must sit fully in its
    // diagonal quadrant: left marks end at/left of centre, right
    // marks start at/right of centre, likewise top/bottom — so the
    // crosshair's centre stays clear.
    const base = hud.instance_count - HUD_HITMARKER_INSTANCES;
    const gap = HUD_HITMARKER_BODY_GAP_PX;
    const size = HUD_HITMARKER_BODY_SIZE_PX;
    var saw_nw = false;
    var saw_ne = false;
    var saw_sw = false;
    var saw_se = false;
    var k: u32 = 0;
    while (k < HUD_HITMARKER_INSTANCES) : (k += 1) {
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

    const body_mark = body.instances[body.instance_count - HUD_HITMARKER_INSTANCES].rect;
    const head_mark = head.instances[head.instance_count - HUD_HITMARKER_INSTANCES].rect;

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

// =============================================================================
// Scoreboard tests
// =============================================================================
//
// Goal: prove the seven-segment readout's slot accounting, layout
// anchoring, phase-pip colour, and digit-table well-formedness with no
// sim/match setup — the appender is pure in its args (CLAUDE rule 20),
// so a bare `HudFrame` plus literal frag counts exercise it fully. The
// histogram is left empty (no recorded frames) so the baseline is just
// the panel + crosshair and the scoreboard slots stand out in the
// count. Phase enums come straight from `game/match.zig` (the legal
// downward import this leaf already uses for the pip colour).

/// The HUD slot count with no flash, no bars, no hit-marker, and no
/// death overlay: one panel + the crosshair. The scoreboard, when
/// shown, appends strictly after these.
const SCOREBOARD_BASELINE: u32 = 1 + HUD_CROSSHAIR_INSTANCES;

/// Lit-segment total for one rendered two-digit number (leading
/// zero), summed from the real `DIGIT_SEGMENTS` table so the
/// expectation tracks the table itself rather than a hand-copied
/// constant (CLAUDE rule 10: one source of truth).
fn expectedNumberSegments(value: u16) u32 {
    const tens: u8 = @intCast(value / 10);
    const ones: u8 = @intCast(value % 10);
    return @as(u32, @popCount(DIGIT_SEGMENTS[tens])) +
        @as(u32, @popCount(DIGIT_SEGMENTS[ones]));
}

test "seven-segment table and digit template are well-formed" {
    // `1` lights exactly two segments; `8` lights all seven — the two
    // anchors of the table. Pinning them catches a transcription slip
    // in any of the eight digits between.
    try testing.expectEqual(@as(u32, 2), @as(u32, @popCount(DIGIT_SEGMENTS[1])));
    try testing.expectEqual(SEVEN_SEGMENT_COUNT, @as(u32, @popCount(DIGIT_SEGMENTS[8])));
    // No digit is blank or near-blank (every glyph reads as a digit),
    // and none exceeds the cell's seven segments.
    for (DIGIT_SEGMENTS) |mask| {
        try testing.expect(@popCount(mask) >= 2);
        try testing.expect(@as(u32, @popCount(mask)) <= SEVEN_SEGMENT_COUNT);
    }
    // Every template stroke has positive extent — no degenerate quad
    // (the comptime builder asserts this too; restated as a runtime
    // gate so a geometry tweak can't silently produce a zero-area
    // segment).
    for (DIGIT_TEMPLATE) |seg| {
        try testing.expect(seg.z() > 0.0);
        try testing.expect(seg.w() > 0.0);
    }
}

test "scoreboard is appended only when show_scoreboard is set" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    // Off: only the baseline panel + crosshair (the four scoreboard
    // data fields are inert defaults).
    var off: HudFrame = undefined;
    initInPlace(&off);
    update(&off, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0, .show_scoreboard = false });
    try testing.expectEqual(SCOREBOARD_BASELINE, off.instance_count);

    // On: baseline + pip + two separators + the lit segments of all
    // three two-digit numbers (here `08|08|08`).
    var on: HudFrame = undefined;
    initInPlace(&on);
    update(&on, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0, .show_scoreboard = true, .match_phase = .live, .your_frags = 8, .your_deaths = 8, .leader_frags = 8 });
    const expected: u32 = SCOREBOARD_BASELINE + HUD_PHASE_PIP_INSTANCES +
        HUD_SCORE_SEPARATOR_INSTANCES + expectedNumberSegments(8) +
        expectedNumberSegments(8) + expectedNumberSegments(8);
    try testing.expectEqual(expected, on.instance_count);
}

test "scoreboard at 88|88|88 fills exactly HUD_SCOREBOARD_CAPACITY" {
    // `88` lights every segment of both digits, so each number is at
    // its 14-quad peak; with the pip + two separators this hits the
    // reservation on the nose. Proves the budget carved out of the 128
    // is exactly the worst case (CLAUDE rule 4).
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0, .show_scoreboard = true, .match_phase = .live, .your_frags = 88, .your_deaths = 88, .leader_frags = 88 });
    try testing.expectEqual(SCOREBOARD_BASELINE + HUD_SCOREBOARD_CAPACITY, hud.instance_count);
}

test "scoreboard clamps a past-limit value to the two-digit max" {
    // A value above `HUD_SCORE_VALUE_MAX` must render as `99`, not
    // index past the digit table or smear a third digit. The emitted
    // segment count must match `99`'s, proving the clamp (CLAUDE
    // rule 11: defensive negative space).
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0, .show_scoreboard = true, .match_phase = .over, .your_frags = 1234, .your_deaths = 0, .leader_frags = 0 });
    const expected: u32 = SCOREBOARD_BASELINE + HUD_PHASE_PIP_INSTANCES +
        HUD_SCORE_SEPARATOR_INSTANCES + expectedNumberSegments(99) +
        expectedNumberSegments(0) + expectedNumberSegments(0);
    try testing.expectEqual(expected, hud.instance_count);
}

test "phase pip colour tracks the match phase" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    // The pip is the first scoreboard instance, so it lands right at
    // the baseline slot (panel + crosshair precede it; the histogram
    // is empty here).
    const pip_slot: u32 = SCOREBOARD_BASELINE;

    var warmup: HudFrame = undefined;
    initInPlace(&warmup);
    update(&warmup, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0, .show_scoreboard = true, .match_phase = .warmup, .your_frags = 0, .leader_frags = 0 });

    var live: HudFrame = undefined;
    initInPlace(&live);
    update(&live, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0, .show_scoreboard = true, .match_phase = .live, .your_frags = 0, .leader_frags = 0 });

    var over: HudFrame = undefined;
    initInPlace(&over);
    update(&over, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0, .show_scoreboard = true, .match_phase = .over, .your_frags = 0, .leader_frags = 0 });

    try testing.expectEqual(HUD_PHASE_PIP_COLOR_WARMUP.x(), warmup.instances[pip_slot].color.x());
    try testing.expectEqual(HUD_PHASE_PIP_COLOR_LIVE.y(), live.instances[pip_slot].color.y());
    try testing.expectEqual(HUD_PHASE_PIP_COLOR_OVER.x(), over.instances[pip_slot].color.x());
    // The three phases must read as three distinct colours, not just
    // map to the same default. The red channel separates all three
    // (warmup 0.95 vs live 0.30 vs over 0.90); the green channels of
    // warmup and live happen to coincide, so x() is the discriminator.
    try testing.expect(warmup.instances[pip_slot].color.x() != live.instances[pip_slot].color.x());
    try testing.expect(live.instances[pip_slot].color.x() != over.instances[pip_slot].color.x());
}

test "kills, deaths, and leader scores use distinct colours" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    var hud: HudFrame = undefined;
    initInPlace(&hud);
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = 1280.0, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0, .show_scoreboard = true, .match_phase = .live, .your_frags = 8, .your_deaths = 8, .leader_frags = 8 });

    // The instance right after the pip is the first lit segment of the
    // kills number (cyan). The deaths number (salmon) follows after
    // the kills segments and one separator. The very last appended
    // instance is the final segment of the leader number (gold).
    const first_you = hud.instances[SCOREBOARD_BASELINE + HUD_PHASE_PIP_INSTANCES];
    const first_deaths = hud.instances[
        SCOREBOARD_BASELINE + HUD_PHASE_PIP_INSTANCES +
            expectedNumberSegments(8) + 1
    ];
    const last_leader = hud.instances[hud.instance_count - 1];
    try testing.expectEqual(HUD_SCORE_YOU_COLOR.x(), first_you.color.x());
    try testing.expectEqual(HUD_SCORE_DEATHS_COLOR.x(), first_deaths.color.x());
    try testing.expectEqual(HUD_SCORE_LEADER_COLOR.x(), last_leader.color.x());
    // All three read as three distinct colours (the red channel
    // separates cyan 0.85, salmon 0.95, gold 1.0 — close, so also
    // check the green channel, where they diverge sharply).
    try testing.expect(first_you.color.y() != first_deaths.color.y());
    try testing.expect(first_deaths.color.y() != last_leader.color.y());
    try testing.expect(first_you.color.y() != last_leader.color.y());
}

test "scoreboard anchors top-right, clear of the left histogram panel" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: frame_stats.FrameStats = undefined;
    frame_stats.initInPlace(&stats);

    const w: f32 = 1280.0;
    var hud: HudFrame = undefined;
    initInPlace(&hud);
    // Widest case (`88|88|88`) so the right-edge check is the tightest.
    update(&hud, .{ .stats = &stats, .display_refresh_hz = 120.0, .drawable_width_px = w, .drawable_height_px = 720.0, .firing = false, .flash_intensity = 0.0, .hitmarker_intensity = 0.0, .hitmarker_headshot = false, .dead = false, .respawn_remaining = 0.0, .show_scoreboard = true, .match_phase = .live, .your_frags = 88, .your_deaths = 88, .leader_frags = 88 });

    const pip = hud.instances[SCOREBOARD_BASELINE];
    // The pip (leftmost scoreboard element) sits well into the right
    // half, clear of the top-left histogram panel.
    try testing.expect(pip.rect.x() > w * 0.5);
    // The pip top-aligns to the padding band.
    try testing.expect(pip.rect.y() >= HUD_PADDING_Y);
    // Every scoreboard rect stays within the right padding inset — the
    // readout is right-anchored, so the rightmost edge lands at
    // `w - HUD_PADDING_X` (within float slack).
    var max_right: f32 = 0.0;
    var i: u32 = SCOREBOARD_BASELINE;
    while (i < hud.instance_count) : (i += 1) {
        const r = hud.instances[i].rect;
        const right = r.x() + r.z();
        if (right > max_right) max_right = right;
    }
    try testing.expect(max_right <= w - HUD_PADDING_X + 0.5);
}
