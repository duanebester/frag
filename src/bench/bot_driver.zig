//! Re-export shim — Pass 7.6 lifted the canonical `BotDriver`
//! implementation to `src/ai/bot.zig` so the new gameplay AI
//! could reuse its determinism scaffolding without forking the
//! seed code. The soak harness (Pass 8.9) still imports this
//! module under the old name, so we preserve the surface
//! verbatim.
//!
//! Every public symbol on this module is a `pub const` alias
//! into `ai/bot.zig`. The original module's tests live there
//! too — they were lifted as part of the move so a regression in
//! `next()` or `botDriverInitInPlace` lights up against the
//! single canonical implementation.
//!
//! Why a shim rather than rewriting the soak harness imports:
//! the harness owns the test gate that the determinism property
//! is byte-stable across runs. Touching every harness import in
//! the same diff that moved the file would conflate "code moved"
//! with "code changed" in `git blame`; the shim keeps the two
//! events separate so a future bisect over Pass 7.6 surfaces
//! only the AI work.

const bot = @import("../ai/bot.zig");

pub const BotDriver = bot.BotDriver;
pub const botDriverInitInPlace = bot.botDriverInitInPlace;
pub const next = bot.next;

pub const FIRE_PERIOD_TICKS = bot.FIRE_PERIOD_TICKS;
pub const FIRE_HOLD_TICKS = bot.FIRE_HOLD_TICKS;
pub const MAX_MOUSE_DELTA_POINTS = bot.MAX_MOUSE_DELTA_POINTS;
pub const MOUSE_DELTA_LP_ALPHA = bot.MOUSE_DELTA_LP_ALPHA;
pub const MOVE_CHANGE_PERIOD_TICKS = bot.MOVE_CHANGE_PERIOD_TICKS;
