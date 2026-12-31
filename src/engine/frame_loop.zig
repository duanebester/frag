//! Engine per-frame driver.
//!
//! Extracted from `engine.zig`: the former ~400-line `runOneFrame`
//! plus the render-side helpers it called. `runOneFrame` is now a
//! thin orchestrator (control flow only, CLAUDE rule 5) that calls
//! three phase helpers in a fixed, determinism-adjacent order:
//!
//!   runInputPhase  — pump AppKit, drain the input ring, poll resize
//!   runSimPhase    — take the frame command, advance sim, drive net
//!   runRenderPhase — build the HUD + contexts, submit the graph
//!
//! Why the phases share one clock read. `runSimPhase` reads the
//! monotonic clock exactly once (`now_ns`, just before `tickAdvance`)
//! and returns it; `runOneFrame` threads that same value into
//! `runRenderPhase`. The camera interp alpha must be measured against
//! the clock value sim ticked at, not a fresh read taken later in the
//! frame — re-reading would desync the rendered camera from the
//! published snapshot by a few hundred microseconds (CLAUDE rule 16).
//!
//! The `Engine` type is imported back from the parent
//! (`../engine.zig`); Zig resolves the file-level cycle lazily, the
//! same idiom `sim/systems/*` use against `tick.SimState`. Bodies
//! were moved byte-for-byte; the only behavioural contract is that
//! the phase ordering and the single `now_ns` anchor are preserved.

const std = @import("std");
const assert = std.debug.assert;

const gfx_buffers = @import("../gfx/buffers.zig");
const gameplay = @import("game.zig");
const accel = @import("../core/bvh.zig");
const maps = @import("../maps/maps.zig");
const clock = @import("../platform/clock.zig");
const cocoa = @import("../platform/cocoa.zig");
const frame_stats = @import("../telemetry/frame_stats.zig");
const gpu_stats = @import("../telemetry/gpu_stats.zig");
const hitch_counter = @import("../telemetry/hitch_counter.zig");
const drawable_pacing = @import("../telemetry/drawable_pacing.zig");
const latency_stats = @import("../telemetry/latency_stats.zig");
const pass_stats = @import("../telemetry/pass_stats.zig");
const gfx_camera = @import("../gfx/camera.zig");
const gfx_frame = @import("../gfx/frame.zig");
const gfx_fx = @import("../gfx/fx.zig");
const gfx_hud = @import("../gfx/hud.zig");
const gfx_combat_hud = @import("../gfx/combat_hud.zig");
const gfx_touch_hud = @import("../gfx/touch_hud.zig");
const gfx_panel_hud = @import("../gfx/panel_hud.zig");
const sounds = @import("../audio/sounds.zig");
const audio_event_ring = @import("../audio/event_ring.zig");
const bodies = @import("../sim/systems/bodies.zig");
const gfx_peers = @import("../gfx/peers.zig");
const gfx_sun_map = @import("../gfx/sun_map.zig");
const gfx_viewmodel = @import("../gfx/viewmodel.zig");
const looks = @import("../gfx/look.zig");
const gfx_shaders = @import("../gfx/shaders.zig");
const damage = @import("../sim/systems/damage.zig");
const grenade = @import("../sim/systems/grenade.zig");
const referee = @import("../sim/systems/match.zig");
const rifle = @import("../geom/rifle.zig");
const respawn = @import("../sim/systems/respawn.zig");
const vitals = @import("../sim/health.zig");
const weapons = @import("../sim/weapons.zig");
const input = @import("../platform/input.zig");
const commands = @import("../game/input_state.zig");
const match = @import("../game/match.zig");
const pawn = @import("../game/player.zig");
const limits = @import("../limits.zig");
const math = @import("../core/math.zig");
const metal = @import("../platform/metal.zig");
const mouse = @import("../platform/mouse.zig");
const objc = @import("../platform/objc.zig");
const network = @import("../net/net.zig");
const input_log = @import("../sim/input_history.zig");
const peers = @import("../sim/peer_players.zig");
const snapshot = @import("../core/snapshot.zig");
const teams = @import("../sim/teams.zig");
const tick = @import("../sim/tick.zig");

const diagnostics = @import("diagnostics.zig");
const log = @import("../core/log.zig");

const engine_root = @import("../engine.zig");
const Engine = engine_root.Engine;

/// How long the answer to a press of the side key stays.
const SIDE_NOTE_NS: u64 = 3 * std.time.ns_per_s;
const SENSITIVITY_NOTE_NS: u64 = 1_500 * std.time.ns_per_ms;

/// Run one frame. Returns false when the engine should stop (e.g. the
/// user hit Cmd+Q and AppKit is unwinding).
///
/// This split the former ~400-line body into
/// three phase helpers so this driver is pure control flow (CLAUDE
/// rule 5). The phase ordering is load-bearing and determinism-
/// adjacent: input is drained before sim consumes it, sim publishes
/// the snapshot render reads, and the single `now_ns` clock read
/// (captured inside `runSimPhase`, just before `tickAdvance`) is
/// returned and threaded into the render phase so the camera interp
/// alpha matches the tick the snapshot was published at.
///
/// `target_timestamp_s` is this frame's scanout deadline (perf lever 5a),
/// in the `CACurrentMediaTime()` timebase, supplied by the CADisplayLink
/// `step:` callback. It is threaded through the render phase into
/// `encodeAndPresent`'s `presentDrawable:atTime:` so the compositor
/// schedules scanout against the deadline rather than "next vsync after
/// commit."
///
/// Perf lever 5b reordered the body: the drawable is now
/// acquired *before* input, so the blocking vsync wait happens first and
/// a bounded late-latch pump can drain the events AppKit queued *during*
/// that wait — input the old "drain then block" order could not see until
/// the next frame. Only the drawable acquisition and the pump move ahead
/// of the drain; the determinism-load-bearing input→sim→render ordering
/// of the phases themselves is preserved.
pub fn runOneFrame(self: *Engine, target_timestamp_s: f64) bool {
    assert(self.running);

    const pool = cocoa.pushAutoreleasePool();
    defer cocoa.popAutoreleasePool(pool);

    // Anchor for the CPU-work measurement that lands in `frame_stats`
    // alongside the wall-clock cadence. Captured *before* anything
    // else so it covers the whole frame's CPU work. Under perf lever 2
    // AppKit dispatches events outside this callback, so
    // the pump cost no longer lands inside the measured span — the bars
    // now reflect input-drain + sim + render only.
    const cpu_work_start_ns: u64 = clock.nowNanoseconds();

    // perf lever 5b — acquire the drawable first so the
    // blocking `nextDrawable` vsync wait is paid before we latch input.
    // `acquireDrawable` always writes `vsync_wait_ns` (even on the nil
    // path), so the CPU-work subtraction below stays well-defined.
    //
    // The in-flight gate comes first: wait for last frame's GPU work, so
    // the input latched below is never queued behind a frame still
    // rendering (`limits.MAX_FRAMES_IN_FLIGHT`). Its wait is slack, not
    // CPU work, so it joins the vsync wait in the subtraction below.
    const gpu_wait_ns: u64 = gfx_frame.waitForInFlightFrame(&self.renderer);
    var vsync_wait_ns: u64 = 0;
    const drawable = gfx_frame.acquireDrawable(&self.renderer, &vsync_wait_ns);
    vsync_wait_ns += gpu_wait_ns;

    if (drawable != null) {
        // Bounded late-latch pump: dispatch the NSEvents AppKit queued
        // while `nextDrawable` blocked the run loop, so the drain below
        // sees this frame's freshest hardware input instead of last
        // frame's. `MAX_LATE_LATCH_EVENTS == 0` makes this a no-op — the
        // A/B escape hatch back to pre-5b draining (CLAUDE rule 19:
        // the cap is passed explicitly at the call site).
        // UIKit has no such queue to look into.
        if (!engine_root.on_phone) _ = cocoa.pumpPendingEvents(self.ns_app, limits.MAX_LATE_LATCH_EVENTS);

        // Phases run in a fixed order; see the doc comment for why the
        // `now_ns` anchor is produced by sim and consumed by render. The
        // input phase also returns the newest fresh fire/look timestamp
        // this frame (perf tier 2), threaded into render so the present
        // can tag the photon with the input it reflects.
        const input_ns = runInputPhase(self);
        const now_ns = runSimPhase(self);
        runRenderPhase(self, now_ns, input_ns, target_timestamp_s, drawable);
    } else {
        // `nextDrawable` returned nil — common during display reconfig.
        // Skip the pump + input + sim + encode cleanly: with no present
        // handler attached, the photon↔input pairing stays 1:1 (the same
        // contract the old `drawFrame` nil-return held). Sim is clock-
        // paced via `tickAdvance`, so the next non-dropped frame's
        // catch-up substeps absorb the tick we skip here.
        self.frames_dropped += 1;
    }

    recordFrameWork(self, cpu_work_start_ns, gpu_wait_ns, vsync_wait_ns);
    reportFrame(self);

    self.frame_index += 1;
    return self.running;
}

/// Time the frame that just ran, and judge it: hitches and late drawables.
/// `vsync_wait_ns` includes `gpu_wait_ns`.
fn recordFrameWork(self: *Engine, cpu_work_start_ns: u64, gpu_wait_ns: u64, vsync_wait_ns: u64) void {
    assert(vsync_wait_ns >= gpu_wait_ns);

    // 7. Record this frame's wall-clock time + CPU work time. The
    // reporter flushes a one-liner to stderr at most once per
    // `report_interval_ns` (1 s).
    //
    // CPU work = (now - cpu_work_start) - vsync_wait. Subtracting
    // the vsync stall is the whole point: with display-sync on,
    // `nextDrawable` absorbs all our slack so the wall-clock frame
    // time is pinned to 1/refresh regardless of load. The bars on
    // the HUD must reflect actual headroom, which is what this
    // delta gives us. Saturating subtract guards against the
    // pathological case where the clock measurements are near-
    // identical and noise pushes the difference negative.
    const cpu_work_end_ns: u64 = clock.nowNanoseconds();
    assert(cpu_work_end_ns >= cpu_work_start_ns);
    const wall_ns: u64 = cpu_work_end_ns - cpu_work_start_ns;
    const cpu_work_ns: u64 = if (wall_ns > vsync_wait_ns) wall_ns - vsync_wait_ns else 0;
    frame_stats.recordFrame(&self.stats, cpu_work_ns);

    // 7-bis. Feed the same CPU-work number to the perf tier 5 hitch gate.
    // It counts frames whose work overran the present budget (the
    // condition that forces a dropped frame under vsync) and tracks
    // the worst one, for the PASS/FAIL summary `run` prints at exit.
    hitch_counter.recordFrame(&self.hitches, cpu_work_ns);

    // 7-ter. Late-return detector. The GPU wait counts as work here: a
    // frame that slipped because the GPU was slow is ours, and a spare
    // drawable would not fix it. Without display sync a spare one makes
    // pauses no shorter, and up to a third of the frames were never shown.
    if (self.display_sync and drawable_pacing.recordFrame(&self.pacing, cpu_work_end_ns, cpu_work_ns + gpu_wait_ns)) {
        metal.setDrawableCount(&self.renderer, limits.MAX_DRAWABLES);
        log.note(
            "[gfx] drawables {d}→{d}: display returned buffers late at {d:.1} Hz\n",
            .{ limits.DRAWABLES_START, limits.MAX_DRAWABLES, self.renderer.display_refresh_hz },
        );
    }
}

/// Print the once-a-second reports that are due.
fn reportFrame(self: *Engine) void {
    // 7a. Drain whatever GPU-frame samples the command-buffer
    // completion handlers published since last frame (perf tier
    // 1a) and flush a `[gpu]` line on the same once-per-second
    // cadence. The samples lag the CPU frame by a frame or two (a
    // buffer must complete on the device before its handler fires),
    // which is fine for a windowed average — we just fold them in as
    // they arrive on this, the consumer, thread.
    gpu_stats.drainAndReport(&self.gpu_timing);

    // 7a-bis. Drain the per-pass GPU samples (perf tier 1b) and
    // flush a `[pass]` breakdown on the same once-per-second cadence,
    // right after the whole-frame `[gpu]` line so the two read
    // together. Empty (no-op) when the GPU lacks counter sampling.
    pass_stats.drainAndReport(&self.pass_timing);

    // 7a-ter. Drain the click-to-photon samples (perf tier 2) and
    // flush a `[latency]` line on the same once-per-second cadence. The
    // present handlers push the drawable's `presentedTime` from a
    // Metal-owned thread; here on the main thread we pair each with the
    // pending input timestamp the frame carried and fold the delta. Like
    // the GPU samples, photon samples lag the CPU frame by a frame or
    // two (the drawable must scan out before its handler fires).
    latency_stats.drainAndReport(&self.latency);

    // 7b. Periodic audio diagnostic. Sim pushes audio events
    // into the SPSC ring; the OS-owned audio thread drains them
    // through `mixer.process`. If `shots_fired` advances but
    // `events_drained_total` doesn't, the bug is in the
    // sim→ring→mixer plumbing. If `ring_overruns` is non-zero
    // the producer is outpacing the consumer (audio thread
    // stalled — should never happen in normal play). If both
    // counters advance but no sound is audible, the bug is
    // downstream of CoreAudio (system volume, output device
    // routing, etc.).
    diagnostics.logAudioDiagnostic(self);

    // 7c. Periodic net diagnostic. Mirrors the audio cadence so
    // a developer scanning stderr sees both lines side-by-side
    // once per second. Offline mode is a no-op.
    diagnostics.logNetDiagnostic(self);
}

/// Frame phase 1 — input. Drains the input ring (filled by AppKit's
/// native event dispatch under `[NSApp run]`) into `input_state`,
/// honours a quit request, and polls for a drawable resize. Runs before
/// sim so the tick consumes this frame's freshest input. perf lever 2
/// removed the explicit `cocoa.pumpEvents` step that used to lead
/// this phase — AppKit now owns the pump.
fn runInputPhase(self: *Engine) u64 {
    // 1. Drain the input ring into `input_state`. Pass 7.1: events
    // flip held-key bits and accumulate mouse delta; the engine no
    // longer logs every event to stderr (too noisy under continuous
    // mouse motion). The ring is filled by AppKit's native event
    // dispatch (perf lever 2) — `[NSApp run]` delivers events to
    // the input view's handlers before this vsync's `step:` callback
    // fires, so by the time we drain, this frame's events are waiting.
    // The Escape key sets `quit_requested` which we honour at the end of
    // the frame. The drain also reports the newest fresh fire/look
    // timestamp this frame for click-to-photon (perf tier 2),
    // returned at the end of the phase.
    if (engine_root.on_phone) engine_root.feelPhone(self) else followWindow(self);
    const was_open = self.panel.open;
    const drain = drainInputRing(self);
    if (was_open and !self.panel.open) engine_root.keepSettings(self);
    if (self.input_state.quit_requested) self.running = false;
    if (self.input_state.look_tapped) self.look.worn = !self.look.worn;
    self.input_state.look_tapped = false;
    self.game.press(self.game.context, &self.input_state, clock.nowNanoseconds());
    // Not every game knows these two.
    self.input_state.build_tapped = null;
    self.input_state.vision_tapped = false;
    if (self.input_state.gun_tapped) changeGun(self);
    self.input_state.gun_tapped = false;
    if (self.input_state.sync_tapped) switchSync(self, clock.nowNanoseconds());
    self.input_state.sync_tapped = false;
    assert(self.renderer.in_flight_command_buffer == null);
    looks.refresh(&self.look, clock.nowNanoseconds());
    syncMouseCapture(self);

    // 2. Resize check. AppKit may have resized the drawable since
    // last frame; `ensureDepthTexture` recreates the depth attachment
    // when the cached pixel size disagrees with the layer's. The
    // poll is two ObjC sends + one comparison — cheap.
    if (metal.ensureDepthTexture(&self.renderer)) {
        self.resize_count += 1;
        // The in-flight gate already waited for the only frame that could
        // still be reading the letters.
        assert(self.renderer.in_flight_command_buffer == null);
        self.glyph_atlas.resize(limits.HUD_SCALE * @as(f32, @floatCast(self.renderer.drawable_pixels.height)));
        log.note(
            "[gfx] resize → {d:.0}x{d:.0} px (count={d})\n",
            .{
                self.renderer.drawable_pixels.width,
                self.renderer.drawable_pixels.height,
                self.resize_count,
            },
        );
    }

    return drain.newest_latency_input_ns;
}

/// Keep the settings panel in the middle of a Mac's window.
fn followWindow(self: *Engine) void {
    const pixels = self.renderer.drawable_pixels;
    const scale = self.window.scale_factor;
    assert(scale > 0);
    assert(pixels.width >= 0);
    self.touch.area = .{ .width = @floatCast(pixels.width / scale), .height = @floatCast(pixels.height / scale) };
}

/// Whether the game waits for the player to close the settings. It cannot while
/// others play along or are about to: a handshake is timed in ticks.
fn standsStill(self: *const Engine) bool {
    if (!self.panel.open) return false;
    assert(self.panel.offer.has_settings);
    const ns = self.net orelse return true;
    return ns.mode == .server and network.connectedPeerCount(ns) + network.pendingPeerCount(ns) == 0;
}

/// Ask for the other gun, if there is one. The simulation makes the change.
fn changeGun(self: *Engine) void {
    const guns = &self.input_state.settings.guns;
    const other = if (self.input_state.weapon == guns[0]) guns[1] else guns[0];
    if (self.gun_fits[@backingInt(other)] == null) return;
    self.input_state.weapon = other;
    // Or the new one would jump to its own, stronger zoom.
    self.input_state.zoomed = false;
    // Not compared with the gun in view: two presses can come before one tick.
    assert(self.gun_fits[@backingInt(self.input_state.weapon)] != null);
}

fn switchSync(self: *Engine, now_ns: u64) void {
    assert(now_ns > 0);
    self.display_sync = !self.display_sync;
    self.sync_changed_ns = now_ns;
    metal.setDisplaySync(&self.renderer, self.display_sync);
    const spare = self.display_sync and self.pacing.raised;
    metal.setDrawableCount(&self.renderer, if (spare) limits.MAX_DRAWABLES else limits.DRAWABLES_START);
    log.note("[gfx] display sync {s}\n", .{if (self.display_sync) "on" else "off"});
}

/// `tick.tickAdvance`, unrolled so a server can poll and publish after
/// every tick. Publishing once per frame tied the snapshot rate to the
/// render rate: a server drawing at 52 fps sent 52 snapshots a second
/// however fast it simulated, and a frame that ran several ticks sent
/// only the newest. Polling between ticks also gets inputs that arrived
/// mid-frame to the very next tick. The frame's own net block still
/// runs afterwards; its repeat publish is dropped by the send gate.
fn runTicks(self: *Engine, now_ns: u64, frame_cmd: *const commands.FrameCommand) u32 {
    // Time that passes meanwhile is not made up for afterwards.
    if (standsStill(self) and self.sim.initialised) self.sim.last_tick_ns = now_ns;
    var per_tick_cmd: commands.FrameCommand = undefined;
    const ticks_planned = tick.tickPlan(&self.sim, now_ns, frame_cmd, &per_tick_cmd);
    var ticks_run: u32 = 0;
    while (ticks_run < ticks_planned) : (ticks_run += 1) {
        if (self.game.think) |think| think(self.game.context, now_ns);
        tick.tickRunOne(&self.sim, &per_tick_cmd);
        const ns = self.net orelse continue;
        if (ns.mode != .server) continue;
        const latest = snapshot.renderClaim(self.snapshots).latest;
        network.serverNoteFight(ns, &self.sim.combat, &self.sim.grenades.throws);
        network.serverNoteMatch(ns, &self.sim.match, self.sim.teams);
        network.netTick(ns, @intCast(self.sim.tick_index), latest);
    }
    tick.tickFinish(&self.sim, now_ns, ticks_run);
    assert(ticks_run <= limits.MAX_SUBSTEPS_PER_FRAME);
    return ticks_run;
}

/// Bring the OS mouse capture in line with `input_state.look_captured`,
/// which Escape clears and a click sets during the drain. Re-arming
/// warps to the window centre, like the first capture at init.
fn syncMouseCapture(self: *Engine) void {
    if (engine_root.on_phone) return;
    const want = self.input_state.look_captured;
    if (want == self.mouse_capture.armed) return;
    if (want) {
        mouse.capture(&self.mouse_capture, mouse.windowContentCentreScreen(&self.window));
        commands.beginLook(&self.input_state, clock.nowNanoseconds());
    } else {
        mouse.release(&self.mouse_capture);
    }
    assert(self.mouse_capture.armed == want);
}

/// Apply the client's input-timing correction to the sim clock before
/// `tickAdvance` reads it. Moving `last_tick_ns` one period back makes
/// one more tick fit; moving it forward skips one, which is only done
/// on a frame where a tick was due, so the clock never passes `now_ns`.
/// A jump renumbers the tick index without simulating; it happens at
/// connect, before the client's prediction matters.
fn applyTickCorrection(sim: *tick.SimState, ns: *network.NetState, now_ns: u64) void {
    if (!sim.initialised) return;
    assert(now_ns >= sim.last_tick_ns);
    const tick_due = now_ns - sim.last_tick_ns >= tick.TICK_PERIOD_NS;
    switch (network.clientTakeTickCorrection(ns, tick_due)) {
        .none => {},
        .run_extra => sim.last_tick_ns -= tick.TICK_PERIOD_NS,
        .stall => sim.last_tick_ns += tick.TICK_PERIOD_NS,
        .jump => |jump_ticks| sim.tick_index += jump_ticks,
        .rewind => |tick_index| tick.simRewind(sim, tick_index),
    }
    assert(now_ns >= sim.last_tick_ns);
}

/// Frame phase 2 — sim + net drive. Takes this frame's command, reads
/// the monotonic clock exactly once (`now_ns`), advances 0..MAX_SUBSTEPS
/// sim ticks, then drives the tick-paced net pipeline. Returns `now_ns`
/// so the render phase interpolates against the precise clock value sim
/// ticked at (CLAUDE rule 16). Step 4 + 4b of the former `runOneFrame`,
/// moved verbatim — the net-drive ordering is determinism-load-bearing.
fn runSimPhase(self: *Engine) u64 {
    // 4. Advance sim. `tickAdvance` consults the monotonic clock,
    // runs 0..MAX_SUBSTEPS_PER_FRAME ticks (each integrates physics,
    // updates the player capsule from `frame_cmd`, and publishes
    // one snapshot), and returns the count actually run. The first
    // call seeds the clock and returns 0 — the next frame is when
    // sim starts ticking.
    //
    // `takeFrame` zeroes the accumulated mouse delta on `input_state`
    // so the next frame starts fresh; held-key bits stay live.
    const frame_cmd = commands.takeFrame(&self.input_state);
    const now_ns = clock.nowNanoseconds();
    if (self.net) |ns| applyTickCorrection(&self.sim, ns, now_ns);
    const ticks_run = runTicks(self, now_ns, &frame_cmd);
    self.sim_tick_total += ticks_run;

    if (ticks_run == 0) {
        returnUnusedInput(&self.input_state, &frame_cmd);
    } else {
        assert(ticks_run <= limits.MAX_SUBSTEPS_PER_FRAME);
    }

    if (self.net) |ns| {
        askForSide(self, ns, now_ns);
        driveNetwork(self, ns);
    }
    // Offline there is nothing to ask.
    self.input_state.side_tapped = false;

    // perf lever 4 — advance the render-rate view angle
    // off this frame's input, decoupled from the tick. Done *after* the
    // net block so the anchor reads the final authoritative angle
    // (post-reconcile in client mode). `frame_cmd` carries this frame's
    // mouse delta (already moved out of `input_state` by `takeFrame`),
    // and `ticks_run` says whether the sim consumed it.
    updateViewAngle(self, &frame_cmd, ticks_run);

    return now_ns;
}

/// A tickless frame (render outpacing the 128 Hz sim) consumed no look
/// input, but `takeFrame` already zeroed the accumulator. Hand the delta
/// back, and any tap with it, so the next tick applies them. Otherwise
/// the turn is lost from the authoritative angle, `updateViewAngle` snaps
/// the view back to it, and the tap does nothing.
fn returnUnusedInput(state: *commands.InputState, frame_cmd: *const commands.FrameCommand) void {
    // `takeFrame` emptied the accumulator on this same thread.
    assert(state.mouse_delta_x == 0);
    assert(state.mouse_delta_y == 0);
    state.mouse_delta_x += frame_cmd.mouse_delta_x;
    state.mouse_delta_y += frame_cmd.mouse_delta_y;
    if (frame_cmd.melee != 0) state.melee_tapped = true;
    // A trigger still held needs no reminder, and one would outlast it.
    if (frame_cmd.fire > 0.5 and !state.held_mouse_left) state.fire_tapped = true;
    if (frame_cmd.grenade != 0) state.grenade_tapped = true;
    if (frame_cmd.handling.reload) state.reload_tapped = true;
    if (frame_cmd.jump != 0) state.jump_tapped = true;
}

/// Network drive. The handshake / poll / send pipeline is
/// tick-driven (not frame-driven) so the wire cadence stays
/// pinned to sim regardless of render speed. We run it once
/// per frame and feed it the most-recent published snapshot,
/// identified by `sim.tick_index` (sim has already incremented
/// past the latest publish, so we subtract 1 to recover the
/// tick the snapshot was published at).
///
/// The `if (net) |ns|` guard is what makes the offline path
/// bit-for-bit identical to Phase 7 — no socket, no extra
/// syscalls, no diagnostic lines.
fn driveNetwork(self: *Engine, ns: *network.NetState) void {
    assert(self.net == ns);
    assert(ns.mode != .offline);
    const now_tick: u32 = @intCast(self.sim.tick_index);
    const latest_published: ?*const snapshot.WorldSnapshot = if (self.sim.initialised)
        snapshot.renderClaim(self.snapshots).latest
    else
        null;
    network.netTick(ns, now_tick, latest_published);

    if (ns.mode == .client) {
        if (self.input_history) |history| driveClient(self, ns, history);
    } else {
        // Pass 8.7.2 — reconcile sim's `peer_players` against the
        // transport's connection table. Done in server mode only;
        // the client never simulates remote peers in v1. Done
        // *after* `netTick` so a peer admitted by this frame's
        // handshake response is visible to next frame's sim. The
        // reconciliation is idempotent — it activates only on the
        // first frame a peer is connected and deactivates only on
        // the first frame after it leaves, so the call has no cost
        // on stable-state frames (the 90%+ case).
        reconcilePeerPlayers(self, ns);
    }
}

/// Turn a press of the side key into a wish for the side the player is not
/// on. Another press takes it back.
fn askForSide(self: *Engine, ns: *network.NetState, now_ns: u64) void {
    assert(self.net == ns);
    assert(now_ns > 0);
    if (!self.input_state.side_tapped) return;
    const table = self.sim.teams orelse return;
    const wanted = ns.side_wish orelse table.sides[vitals.HOST_INDEX];
    ns.side_wish = wanted.other();
    self.side_asked_ns = now_ns;
}

/// What to tell an online player about changing sides, if anything: how a
/// wish stands just after they made it and while they are dead, and the key
/// for it beside the score. The rest of the time the screen stays empty.
fn sideNote(self: *const Engine, world: ?*const snapshot.WorldSnapshot, now_ns: u64) ?[]const u8 {
    const ns = self.net orelse return null;
    const table = self.sim.teams orelse return null;
    const latest = world orelse return null;
    assert(latest.player_count <= limits.MAX_PLAYERS);
    const own = table.sides[vitals.HOST_INDEX];
    const wish = ns.side_wish orelse own;
    const stats = self.input_state.held_stats;
    if (wish == own) {
        if (!stats) return null;
        return if (own == .west) "T: SWITCH TO RED" else "T: SWITCH TO BLUE";
    }
    const just_asked = self.side_asked_ns > 0 and now_ns -| self.side_asked_ns < SIDE_NOTE_NS;
    const dead = self.sim.health.hp[vitals.HOST_INDEX] == 0;
    if (!stats and !just_asked and !dead) return null;
    var here: teams.Playing = @splat(false);
    for (latest.player_ids[0..latest.player_count]) |id| {
        if (id != snapshot.PLAYER_ID_NONE) here[vitals.healthIndexForId(id)] = true;
    }
    if (table.roomFor(vitals.HOST_INDEX, wish, &here)) {
        return if (wish == .west) "YOU JOIN BLUE AT YOUR NEXT RESPAWN" else "YOU JOIN RED AT YOUR NEXT RESPAWN";
    }
    return if (wish == .west) "BLUE IS FULL. YOU JOIN WHEN IT HAS ROOM" else "RED IS FULL. YOU JOIN WHEN IT HAS ROOM";
}

/// The mouse sensitivity, just after it changed and beside the stats.
fn sensitivityNote(self: *Engine, buffer: *[48]u8, now_ns: u64) ?[]const u8 {
    assert(now_ns > 0);
    const sensitivity = self.input_state.settings.sensitivity;
    // The panel shows it already.
    if (self.panel.open) self.sensitivity_seen = sensitivity;
    if (sensitivity != self.sensitivity_seen) {
        self.sensitivity_seen = sensitivity;
        self.sensitivity_changed_ns = now_ns;
    }
    assert(self.sensitivity_changed_ns <= now_ns);
    const just_changed = self.sensitivity_changed_ns > 0 and now_ns - self.sensitivity_changed_ns < SENSITIVITY_NOTE_NS;
    // Online the stats already have a note there, about sides.
    if (!just_changed and !(self.input_state.held_stats and self.net == null)) return null;
    return std.fmt.bufPrint(buffer, "- + MOUSE SENSITIVITY {d:.2}", .{sensitivity}) catch unreachable;
}

/// The look's pipeline for `layer`. An overlay is made for the usual colors,
/// so it takes the place of a look.
fn lookFor(self: *const Engine, layer: looks.Layer) objc.Id {
    if (self.overlay != null) assert(self.game.overlay != null);
    return if (self.overlay == null) self.look.stateFor(layer) else null;
}

/// Which way display sync is, just after a switch.
fn syncNote(self: *const Engine, now_ns: u64) ?[]const u8 {
    assert(self.sync_changed_ns <= now_ns);
    if (self.sync_changed_ns == 0 or now_ns - self.sync_changed_ns >= SENSITIVITY_NOTE_NS) return null;
    return if (self.display_sync) "Y: DISPLAY SYNC ON" else "Y: DISPLAY SYNC OFF";
}

/// The client half of the network drive: send inputs, then correct the
/// local prediction against what the server last said.
fn driveClient(self: *Engine, ns: *network.NetState, history: *input_log.InputHistory) void {
    assert(ns.mode == .client);
    assert(self.input_history == history);

    // Each simulated tick's own command goes out, labelled with the
    // tick it ran on, read back from the input history: the server
    // simulates tick T with input T, and a multi-tick frame needs
    // one input per tick.
    network.clientSendRecentInputs(ns, history, self.sim.tick_index, self.others.?.viewTick());

    // Pass 8.7.3 — client-side prediction reconciliation. The
    // server's latest snapshot is in `ns.latest_decoded`; sim's
    // input history holds the client's predicted state for
    // every tick since the ring's window started. `netReconcileLocal`
    // compares the two for the snapshot's tick; on mismatch it
    // snaps sim's local player to authoritative and replays
    // the buffered commands forward.
    //
    // Done *after* `netTick` so a snapshot just-decoded this
    // frame is reconcilable in the same frame. Done *after*
    // peer-player reconciliation only because the two are
    // independent code paths sharing a frame; their order
    // doesn't matter.
    //
    // Skipping the call entirely on server / offline keeps
    // the offline path bit-for-bit identical to Pass 7 (no
    // history allocated either; see `initInPlace`).
    var room: bodies.Room = undefined;
    _ = network.netReconcileLocal(
        ns,
        history,
        &self.sim.player,
        self.sim.tick_index,
        self.bvh,
        bodies.enemiesOf(&self.sim, vitals.HOST_INDEX, &room),
    );
    while (network.clientNextHit(ns)) |hit| damage.hearOfHit(&self.sim, &hit);
    const view_tick = self.others.?.viewTick();
    while (network.clientNextThrow(ns, view_tick)) |throw| grenade.showThrow(&self.sim, &throw, view_tick - throw.tick);
    if (network.clientPlayer(ns)) |player| respawn.adoptOwnPlayer(&self.sim, player, ns.counters.latest_decoded_tick);
    if (network.clientBoard(ns)) |board| referee.adopt(&self.sim, &self.teams, &board);
}

/// Frame phase 3 — render. Builds the HUD + per-pass contexts from the
/// published snapshot and encodes + presents the render graph onto
/// `drawable`, which `runOneFrame` already acquired (perf lever 5b). Steps 5–6
/// of the former `runOneFrame`. `now_ns` is the sim phase's clock anchor,
/// not a fresh read — see `runOneFrame`'s doc comment for why that
/// matters. `latency_input_ns` is the newest fresh fire/look timestamp
/// this frame (0 if none), threaded into `encodeAndPresent` so the
/// present can tag the photon for click-to-photon (perf tier 2).
/// `target_timestamp_s` is this frame's scanout deadline (perf lever 5a),
/// passed on for `presentDrawable:atTime:`. The vsync wait was measured
/// up front by `acquireDrawable`, so this phase no longer returns it.
fn runRenderPhase(
    self: *Engine,
    now_ns: u64,
    latency_input_ns: u64,
    target_timestamp_s: f64,
    drawable: objc.Id,
) void {
    assert(drawable != null);
    // Sim ran this frame's ticks on this same thread, so the read is current.
    const host_dead = self.sim.health.hp[vitals.HOST_INDEX] == 0;
    advanceOthers(self, now_ns);
    updateHud(self, now_ns, host_dead);
    if (self.sim.initialised) self.steps.listen(everyone(self, now_ns).latest, self.bvh.updrafts, self.sim.audio_events);

    // 6. The pass contexts live on this stack; the graph keeps their
    // addresses. `now_ns` predates `tickAdvance`, so interpolation agrees
    // with the tick the sim just anchored. The rifle moves first, because
    // aiming down it sets the zoom.
    updateViewmodel(self, now_ns, host_dead);
    var camera = frameCamera(self, now_ns);
    gfx_viewmodel.moveHead(&self.viewmodel, &camera);
    const aspect: f32 = @floatCast(self.renderer.drawable_pixels.width / self.renderer.drawable_pixels.height);
    const light = if (self.game.light) |light| light(self.game.context) else gameplay.Light{ .night = 0, .lamp = 0, .cloud = 0, .mist = 0 };
    self.overlay = if (self.game.overlay) |overlay| overlay(self.game.context, .{ .night = light.night, .aspect = aspect, .now_ns = now_ns, .scene = self.renderer.scene_texture, .past = self.renderer.past_texture }) else null;
    const uniforms = buildFrameUniforms(camera.viewProj(aspect), light);
    // Some of it floats over things in the world, so it needs the camera.
    updateCombatHud(self, now_ns, &uniforms.view_proj);
    const opaque_ctx = levelContext(self, &uniforms, now_ns);

    // Effects face the eye the frame is drawn from.
    // Peers come first because the FX pass adds a burst to each kill.
    producePeerFrame(self, now_ns);
    produceFxFrame(self, now_ns, &camera);
    const fx_uniforms: gfx_shaders.FxUniforms = .{
        .view_proj = uniforms.view_proj,
        .eye = math.Vec4.fromVec3(self.fx_frame.eye, @floatFromInt(@intFromBool(self.look.holesGlow() and self.overlay == null))),
        .smoke = math.Vec4.init(gfx_fx.placeSmoke(&self.fx_frame, &uniforms.view_proj), 0, 0, 0),
    };
    const fx_ctx = uploadFx(self, &fx_uniforms);
    const peer_uniforms = peerUniforms(self, uniforms.view_proj, light);
    const peer_ctx = uploadPeers(self, &peer_uniforms);
    var viewmodel_uniforms = gfx_viewmodel.uniforms(&self.viewmodel, &camera, aspect, maps.active.sun_dir);
    wearSide(self, &viewmodel_uniforms);
    dimRifle(&viewmodel_uniforms, @max(light.night, 0));
    const viewmodel_ctx = gfx_frame.ViewmodelContext{
        .pso = &self.viewmodel_pso,
        .mesh = &self.gun_meshes[@backingInt(self.gun_held)],
        .uniforms = &viewmodel_uniforms,
        .visible = !host_dead and gfx_viewmodel.scopeShare(&self.viewmodel) == 0,
        .look = lookFor(self, .gun),
    };
    const hud_ctx = gfx_frame.HudContext{
        .pso = &self.hud_pso,
        .frame = &self.hud,
        .letters = self.glyph_atlas.texture,
    };
    if (!gfx_frame.encodeAndPresent(
        &self.renderer,
        &self.graph,
        &opaque_ctx,
        &peer_ctx,
        &viewmodel_ctx,
        &fx_ctx,
        self.overlay,
        &hud_ctx,
        drawable,
        latency_input_ns,
        // Shown as soon as it is ready on an iPhone, which would show only 60
        // frames a second if asked for a time, and 120 if not.
        if (engine_root.on_phone) 0 else target_timestamp_s,
    )) {
        // The render graph failed to compile — a validation bug, not a
        // runtime event (the nil-drawable drop is handled by the caller).
        // Count it as a dropped frame and keep going.
        self.frames_dropped += 1;
    }
}

/// At night less light reaches the rifle. The edge that `viewmodel.metal` draws
/// around it stays, or it would be a hole in the picture.
fn dimRifle(uniforms: *gfx_shaders.ViewmodelUniforms, night: f32) void {
    assert(night >= 0);
    assert(night <= 1);
    uniforms.sun.v[3] *= 1 - 0.88 * night;
    uniforms.muzzle.v[3] *= 1 - 0.93 * night;
}

/// Red players wear red. A gun with an accent of its own keeps it.
fn wearSide(self: *const Engine, uniforms: *gfx_shaders.ViewmodelUniforms) void {
    assert(uniforms.tints.len > @backingInt(rifle.Material.accent));
    const table = self.sim.teams orelse return;
    const accent = &uniforms.tints[@backingInt(rifle.Material.accent)];
    const plain = std.meta.eql(accent.*, rifle.TINTS[@backingInt(rifle.Material.accent)]);
    if (plain and table.sides[vitals.HOST_INDEX] == .east) accent.* = rifle.RED_ACCENT;
}

/// Everybody there is to see, with the player at this machine first.
const Crowd = struct {
    prev: *const snapshot.WorldSnapshot,
    latest: *const snapshot.WorldSnapshot,
    /// Blend from `prev` to `latest`.
    alpha: f32,
};

/// A client's own simulation holds nobody else, so there the others come
/// from the server's snapshots, on their own clock. Only the players do:
/// tracers, bullet holes and grenades are read from the simulation, where
/// `advanceOthers` leaves the marks of other people's shots and
/// `driveClient` puts their grenades.
fn everyone(self: *const Engine, now_ns: u64) Crowd {
    assert(self.sim.initialised);
    if (self.net != null) if (self.others) |others| {
        assert(others.last_ns == now_ns);
        return .{ .prev = &others.before, .latest = &others.after, .alpha = others.alpha };
    };
    const view = snapshot.renderClaim(self.snapshots);
    return .{ .prev = view.prev, .latest = view.latest, .alpha = renderInterpAlpha(self, now_ns) };
}

/// Bring the other players on an online client up to this frame.
fn advanceOthers(self: *Engine, now_ns: u64) void {
    assert(now_ns > 0);
    const others = self.others orelse return;
    // Null if the socket failed to open and the game went on offline.
    const ns = self.net orelse return;
    assert(ns.mode == .client);
    others.advance(.{
        .own = snapshot.renderClaim(self.snapshots),
        .history = ns.history,
        .newest_tick = ns.counters.latest_decoded_tick,
        .own_id = ns.client_handshake.response.client_id,
        .now_ns = now_ns,
    });
    others.gunfire.show(&others.before, &others.after, others.alpha, &.{
        .bvh = self.bvh,
        .rings = .{ .decals = self.sim.decal_ring, .tracers = self.sim.tracer_ring, .hit_sparks = null },
        .audio_events = self.sim.audio_events,
        // The next tick publishes them.
        .tick_index = self.sim.tick_index,
        .sides = .{ .rules = self.sim.rules, .teams = self.sim.teams },
    });
}

fn levelContext(
    self: *Engine,
    uniforms: *const gfx_shaders.FrameUniforms,
    now_ns: u64,
) gfx_frame.OpaqueContext {
    return .{
        .mesh = &self.mesh,
        .pso = &self.opaque_pso,
        .uniforms = uniforms,
        .sun = if (self.sun) |*sun| sun else null,
        .motions = pieceMotions(self, now_ns),
        .scenery = self.game.scenery,
        .now_ns = now_ns,
        .look = lookFor(self, .map),
    };
}

/// Where the map's pieces are at this render instant.
fn pieceMotions(self: *const Engine, now_ns: u64) gfx_buffers.Motions {
    var motions = gfx_buffers.Motions.still;
    const stage = self.stage orelse return motions;
    motions.blend = std.math.lerp(stage.progress_before, stage.progress, renderInterpAlpha(self, now_ns));
    assert(motions.blend >= 0);
    assert(motions.blend <= 1);
    for (stage.map.pieces, motions.offsets[0..stage.map.pieces.len]) |*piece, *offset| offset.* = stage.offset(piece, motions.blend);
    return motions;
}

/// Upload this frame's effects and describe their pass.
fn uploadFx(self: *Engine, uniforms: *const gfx_shaders.FxUniforms) gfx_frame.FxContext {
    const fx_buffer = gfx_fx.fxBuffersUpload(&self.fx_buffers, self.frame_index, &self.fx_frame);
    // Instances without a buffer would draw from null.
    if (self.fx_frame.instance_count > 0) assert(fx_buffer != null);
    return .{
        .pso = &self.fx_pso,
        // When `instance_count == 0` the buffer is null and the
        // graph skips the FX pass entirely; binding null would
        // trip a Metal validation assertion otherwise.
        .instance_buffer = fx_buffer orelse null,
        .instance_count = self.fx_frame.instance_count,
        .instances = self.fx_frame.instances[0..self.fx_frame.instance_count],
        .copies_depths = gfx_fx.copiesDepths(&self.fx_frame),
        .uniforms = uniforms,
        .smoke = &self.smoke,
        .puff_count = self.fx_frame.puff_count,
        .look = lookFor(self, .smoke),
    };
}

fn peerUniforms(self: *const Engine, view_proj: math.Mat4, light: gameplay.Light) gfx_shaders.PeerUniforms {
    return .{
        .view_proj = view_proj,
        .sun_dir = .{ .v = .{
            maps.active.sun_dir.x(),
            maps.active.sun_dir.y(),
            maps.active.sun_dir.z(),
            gfx_shaders.default_ambient,
        } },
        .eye = math.Vec4.fromVec3(self.fx_frame.eye, light.night),
        .lamp = math.Vec4.init(light.lamp, light.cloud, light.mist, 0),
    };
}

/// Upload this frame's fighters and describe their pass.
fn uploadPeers(self: *Engine, uniforms: *const gfx_shaders.PeerUniforms) gfx_frame.PeerContext {
    // 6b. Pass 7.7 — upload the peer instances: one per active peer slot,
    // then the local viewer, who is only drawn as a shadow. The render
    // graph skips the peer pass when there are no peers.
    const peer_buffer = gfx_peers.peerBuffersUpload(
        &self.peer_buffers,
        self.frame_index,
        &self.peer_frame,
    );
    if (self.peer_frame.caster_count > 0) assert(peer_buffer != null);
    if (self.sun) |*sun| gfx_sun_map.markFigures(sun, self.peer_frame.instances[0..self.peer_frame.caster_count]);
    return .{
        .look = lookFor(self, .player),
        .pso = &self.peer_pso,
        .vertex_buffer = self.peer_buffers.vertex_buffer,
        .index_buffer = self.peer_buffers.index_buffer,
        // Null when `caster_count == 0`, and then nothing binds it.
        .instance_buffer = peer_buffer orelse null,
        .beast = self.peer_buffers.beast,
        .beast_count = self.peer_frame.beast_count,
        .instance_count = self.peer_frame.instance_count,
        .caster_count = self.peer_frame.caster_count,
        .uniforms = uniforms,
    };
}

/// Rebuild the HUD instances from the latest snapshot and this frame's stats.
fn updateHud(self: *Engine, now_ns: u64, host_dead: bool) void {
    // 5. Update HUD: rebuild the instance list from the FrameStats
    // ring. Done before the draw because the HUD context that goes
    // into the render graph reads `self.hud.instances`.
    //
    // Pass 7.3 (crosshair): read `PLAYER_FLAG_FIRING` from the
    // latest published snapshot so the crosshair flashes red on
    // the firing tick. The FIRING bit is fine here — a missed
    // frame just leaves the crosshair white for one extra frame,
    // imperceptible at 120 Hz.
    const firing = readFiringFlag(self);

    noteShots(self, now_ns);
    // A suppressor keeps the flash off the shooter's eyes.
    const flash_intensity = if (self.sim.weapon.suppressed) 0 else gfx_hud.computeFlashIntensity(self.last_fire_ns, now_ns);
    noteHits(self, now_ns);
    const hitmarker_intensity = if (self.last_hit_killed)
        gfx_hud.computeKillMarkerIntensity(self.last_hit_ns, now_ns)
    else
        gfx_hud.computeHitmarkerIntensity(self.last_hit_ns, now_ns);

    // Pass 7.7 follow-up (death freeze) — local-player death state
    // for the HUD's dim overlay + draining respawn bar. Read
    // straight from sim's inline `HealthState`: the sim already ran
    // this frame's ticks above on this same (main) thread, so the
    // read is current and race-free. `hp == 0` is the dead state;
    // `hostRespawnRemaining` turns the host's death tick into the
    // `[0, 1]` drain fraction. A client's row in the table is the
    // server's word (`respawn.adoptOwnPlayer`).
    const respawn_remaining = hostRespawnRemaining(self, host_dead);

    gfx_hud.update(&self.hud, .{
        .stats = &self.stats,
        .display_refresh_hz = self.renderer.display_refresh_hz,
        .drawable_width_px = @floatCast(self.renderer.drawable_pixels.width),
        .drawable_height_px = @floatCast(self.renderer.drawable_pixels.height),
        .firing = firing,
        .ring = gfx_viewmodel.showsRing(&self.viewmodel),
        .flash_intensity = flash_intensity,
        .hitmarker_intensity = hitmarker_intensity,
        .hitmarker_headshot = self.last_hit_was_headshot,
        .hitmarker_kill = self.last_hit_killed,
        .histogram = self.input_state.held_stats,
        // The result takes the place of the respawn bar.
        .dead = host_dead and self.sim.match.phase == .live,
        .respawn_remaining = respawn_remaining,
    });
}

/// Restart the muzzle flash when a new shot shows up in the snapshot.
fn noteShots(self: *Engine, now_ns: u64) void {
    // Pass 7.4 (muzzle flash, counter-based): drive the flash off
    // the monotonic `shots_fired` counter in the latest published
    // snapshot, not the FIRING bit. The bit lives in a single
    // snapshot and disappears when sim publishes 3+ snapshots
    // between renders (multi-substep frames under load) — the
    // firing-marked snapshot gets overwritten before render can
    // observe it, dropping the flash entirely. The counter is
    // cumulative — even if intermediate snapshots are dropped,
    // `view.latest.players[0].shots_fired` reflects the true
    // total, so any net increase since last frame means at least
    // one shot happened and we re-arm `last_fire_ns`. Same
    // architectural pattern as Pass 7.5.1 used to fix audio-event
    // loss across multi-substep frames.
    const latest_shots = readShotsFiredCount(self);
    if (latest_shots != self.last_observed_shots_fired) {
        // A higher count is a new shot, and so is a wrap to zero. A lower
        // one is a respawn, which clears the counter and is no shot.
        const wrapped = self.last_observed_shots_fired == std.math.maxInt(u32) and
            latest_shots == 0;
        const is_new_shot = latest_shots > self.last_observed_shots_fired or wrapped;
        if (is_new_shot) {
            self.last_fire_ns = now_ns;
        } else {
            // Not `== 0`: a respawn and a held trigger's first shot can
            // land in one tick, and only the 1 is ever published.
            assert(latest_shots < self.last_observed_shots_fired);
        }
        assert(latest_shots != self.last_observed_shots_fired);
        self.last_observed_shots_fired = latest_shots;
    }
}

/// Restart the hit marker when a new hit lands.
fn noteHits(self: *Engine, now_ns: u64) void {
    // Hit-feedback #1 (hit-marker) — re-arm the hit-marker decay on
    // each new local-player connect. Read sim's monotonic
    // `host_capsule_hits_landed` straight off `SimState`: the sim
    // already ran this frame's ticks above on this same (main)
    // thread, so the read is current and race-free — the same
    // rationale as the death-state read just below, and the right
    // pattern for a host-local presentation signal (no wire-format
    // round-trip needed). The counter is cumulative and never
    // resets mid-session, so a single `!=` test resolves to either
    // an increment or the completeness-only u32 wrap — both mean
    // "a fresh connect landed", so we re-arm and latch the variant.
    // CLAUDE rule 3: two assertions record independent properties
    // of the transition; rule 11: positive form.
    const latest_hits = self.sim.host_capsule_hits_landed;
    if (latest_hits != self.last_observed_capsule_hits) {
        const wrapped = self.last_observed_capsule_hits == std.math.maxInt(u32) and
            latest_hits == 0;
        const is_new_hit = latest_hits > self.last_observed_capsule_hits or wrapped;
        // Monotonic by construction: the only legal transitions are
        // an increase or the wrap. A decrement would mean sim reset
        // the counter mid-session, which nothing does (it lives in
        // `SimState`, untouched by `respawnHost`).
        assert(is_new_hit);
        self.last_hit_ns = now_ns;
        self.last_hit_was_headshot = self.sim.host_last_hit_region == .head;
        self.last_hit_killed = self.sim.host_last_hit_killed;
        self.last_observed_capsule_hits = latest_hits;
        assert(self.last_observed_capsule_hits == latest_hits);
    }
}

/// Build the per-frame uniform blob handed to the opaque PSO.
///
/// Pass 7.1: the camera is now derived from the published snapshot
/// pair, lerped by `alpha = (now - last_tick_ns) / TICK_PERIOD_NS`.
/// The fixed Phase 6.1 camera (`self.camera`) is
/// kept as a fallback for the very first frame, before sim has
/// published its first non-empty snapshot — without it the renderer
/// would briefly show a degenerate camera looking from (0,0,0)
/// toward (0,0,0).
///
/// `params.x` (ambient) and `params.y` (ao_strength) are pulled from
/// the `gfx_shaders` defaults; a future debug HUD can override them
/// without touching this function.
fn buildFrameUniforms(view_proj: math.Mat4, light: gameplay.Light) gfx_shaders.FrameUniforms {
    return .{
        .view_proj = view_proj,
        .sun_dir = math.Vec4.fromVec3(maps.active.sun_dir, light.night),
        .albedo = gfx_shaders.default_albedo,
        .params = math.Vec4.init(
            gfx_shaders.level_ambient,
            gfx_shaders.default_ao_strength,
            gfx_shaders.default_floor_scale,
            gfx_shaders.default_ceiling_glow,
        ),
        .sky = gfx_shaders.default_sky,
        .ground = math.Vec4.fromVec3(gfx_shaders.default_ground.xyz(), light.lamp),
        .air = math.Vec4.init(light.cloud, light.mist, 0, 0),
    };
}

/// Pick the camera for the current frame.
///
/// Decision tree:
///   * Sim hasn't ticked yet (`!initialised`)        → fixed camera
///   * Latest snapshot has no players (player_count = 0) → fixed
///     camera (this only happens between init and first tick)
///   * Otherwise → snapshot-interpolated camera
///
/// The interpolation alpha is `(now - last_tick_ns) / TICK_PERIOD_NS`
/// clamped to [0, 1] and drives only the eye *position*, which trails
/// sim by <1 tick for smooth motion. The look *direction* comes from
/// the render-rate view angle (`self.view_yaw/view_pitch`, perf lever 4),
/// not the snapshot, so perceived aim is not
/// quantized to the 128 Hz tick. See `updateViewAngle` and
/// `gfx_camera.fromSnapshotEyeWithViewAngles`.
fn frameCamera(self: *const Engine, now_ns: u64) gfx_camera.Camera {
    if (!self.sim.initialised) return self.camera;

    const view = snapshot.renderClaim(self.snapshots);
    if (view.latest.player_count == 0) return self.camera;

    // Position interp alpha: 0 right after publish to 1 just before the
    // next publish. The eye trails sim by <1 tick; the angle does not.
    // `renderInterpAlpha` is the single source of this formula (CLAUDE
    // rule 10) — `produceFxFrame` shares it off the same anchored
    // `now_ns`, so the FX basis tracks this camera eye bit-for-bit.
    const alpha = renderInterpAlpha(self, now_ns);

    var camera = gfx_camera.fromSnapshotEyeWithViewAngles(
        &view.prev.players[0],
        &view.latest.players[0],
        alpha,
        self.view_yaw,
        self.view_pitch,
    );
    // The same dip that `pawn.eyePosition` gives the shots. The frame shows
    // a moment between the last two ticks.
    const dip = math.Vec3.init(0, 0, pawn.landingDip(&self.sim.player, alpha - 1));
    camera.eye = camera.eye.sub(dip);
    camera.target = camera.target.sub(dip);
    return camera;
}

/// Whether the level hides the sun from the player's eye. One ray answers
/// for the whole rifle, because its shader works in the rifle's own space
/// and cannot look places up in the sun map.
fn inShade(self: *const Engine) bool {
    if (self.sun == null or !self.sim.initialised) return false;
    const toward_sun = maps.active.sun_dir.neg();
    assert(@abs(toward_sun.length() - 1) < 1e-2);
    const eye = pawn.eyePosition(&self.sim.player);
    assert(eye.isFinite());
    return accel.traceRay(self.bvh, math.Ray.init(eye, toward_sun.normalize()), FARTHEST_SHADE_M).hit;
}
/// Longer than any playable map is wide.
const FARTHEST_SHADE_M: f32 = 200;

/// Feed the rifle this frame's aim, speed and newest shot. `last_fire_ns`
/// was re-armed earlier this frame if a shot landed in the snapshot. The
/// zoom it ends up with slows the mouse from the next frame on.
fn updateViewmodel(self: *Engine, now_ns: u64, host_dead: bool) void {
    assert(self.last_fire_ns <= now_ns);
    const view = snapshot.renderClaim(self.snapshots);
    const ready = self.sim.initialised and view.latest.player_count > 0;
    const player = &view.latest.players[0];
    const fired = self.sim.weapon.kind;
    if (fired != self.gun_held) if (self.gun_fits[@backingInt(fired)]) |*fit| {
        gfx_viewmodel.takeUp(&self.viewmodel, fit);
        self.gun_held = fired;
    };
    var inputs: gfx_viewmodel.UpdateInputs = .{
        .now_ns = now_ns,
        .last_fire_ns = self.last_fire_ns,
        .view_yaw = self.view_yaw,
        .view_pitch = self.view_pitch,
        .velocity = if (ready) player.velocity.linear else math.Vec3.zero,
        .on_ground = !ready or player.flags & snapshot.PLAYER_FLAG_ON_GROUND != 0,
        .dead = host_dead,
        .shaded = inShade(self),
        .swing_s = secondsInto(self, pawn.swingAge(&self.sim.player), now_ns),
        .throw_s = secondsInto(self, weapons.throwAge(&self.sim.weapon), now_ns),
        .reload_s = secondsInto(self, weapons.reloadAge(&self.sim.weapon), now_ns),
        .aiming = false,
        .rounds = self.sim.weapon.rounds,
        .weapon = self.sim.weapon.kind,
        .suppressed = self.sim.weapon.suppressed,
    };
    // It stays off after a reload or a throw until the next click, so the
    // view never jumps closer by itself.
    if (!gfx_viewmodel.canAim(&inputs)) self.input_state.zoomed = false;
    inputs.aiming = self.input_state.zoomed;
    gfx_viewmodel.update(&self.viewmodel, inputs);
    if (ready) gfx_viewmodel.feelBlasts(&self.viewmodel, view.latest, pawn.eyePosition(&self.sim.player), renderInterpAlpha(self, now_ns));
    self.input_state.look_scale = gfx_viewmodel.lensScale(&self.viewmodel);
    assert(self.viewmodel.last_ns == now_ns);
}

/// An age in ticks as seconds at the moment being drawn.
fn secondsInto(self: *const Engine, ticks: ?u8, now_ns: u64) ?f32 {
    assert(now_ns > 0);
    const age = ticks orelse return null;
    const seconds = (@as(f32, @floatFromInt(age)) + renderInterpAlpha(self, now_ns)) / limits.SIM_HZ;
    assert(seconds >= 0);
    return seconds;
}

/// Advance the render-rate view angle (perf lever 4),
/// the heart of decoupling perceived aim from the 128 Hz sim tick.
///
/// Two cases, keyed on whether the sim consumed this frame's input:
///
///   * `ticks_run > 0` (the steady state at 120 Hz render / 128 Hz
///     sim — every present interval ≥ one tick period, so a tick
///     almost always runs): the sim has just folded this frame's mouse
///     delta into the authoritative `sim.player` angle, which is the
///     *freshest* angle there is. Re-anchor the view to it. This is
///     drift-free by construction — the render angle can never wander
///     from authoritative because it is overwritten with it — and it
///     removes the old lerp trail (the snapshot path rendered the angle
///     up to one tick *behind* `latest`).
///   * `ticks_run == 0` (render outpacing sim — the fast-panel case):
///     the sim did *not* absorb this frame's look input, so advance the
///     view straight from the live delta via the same `pawn.integrateLook`
///     the tick uses. The camera keeps rotating sub-tick instead of
///     freezing until the next tick boundary — exactly the
///     refresh-independent `sim_quantize` term perf lever 4 targets at high
///     refresh.
///
/// Eye position is untouched here — it stays snapshot-interpolated in
/// `frameCamera`. Firing still resolves on the authoritative tick;
/// only the *displayed* aim is decoupled. CLAUDE rule 11: the two
/// branches partition the positive (tick ran) and negative (it didn't)
/// spaces exhaustively.
fn updateViewAngle(self: *Engine, frame_cmd: *const commands.FrameCommand, ticks_run: u32) void {
    // Before the first tick the fixed fallback camera is shown
    // (`frameCamera`), so there is nothing to track yet; leave the
    // seeded angle alone.
    if (!self.sim.initialised) return;

    if (ticks_run > 0) {
        self.view_yaw = self.sim.player.yaw;
        self.view_pitch = self.sim.player.pitch;
    } else {
        pawn.integrateLook(
            &self.view_yaw,
            &self.view_pitch,
            frame_cmd.mouse_delta_x,
            frame_cmd.mouse_delta_y,
        );
    }

    // The integrator and the authoritative clamp share `MAX_PITCH_RAD`,
    // so the view pitch is always in range however we got here.
    assert(self.view_pitch >= -pawn.MAX_PITCH_RAD);
    assert(self.view_pitch <= pawn.MAX_PITCH_RAD);
}

/// Build the FX instance list for the current frame from the published
/// snapshot. Effects face the eye of `camera`, and bullet holes measure
/// from it, so it has to be the camera the frame is drawn with.
fn produceFxFrame(self: *Engine, now_ns: u64, camera: *const gfx_camera.Camera) void {
    assert(camera.eye.isFinite());
    self.fx_frame.instance_count = 0;
    self.fx_frame.puff_count = 0;
    if (!self.sim.initialised) return;
    const view = snapshot.renderClaim(self.snapshots);
    if (view.latest.player_count == 0) return;
    gfx_fx.produce(&self.fx_frame, .{
        .snap = view.latest,
        .eye = camera.eye,
        .alpha = renderInterpAlpha(self, now_ns),
        .peers = self.peer_frame.instances[0..self.peer_frame.instance_count],
        .teams = self.sim.teams,
        .barrel_shift = gfx_viewmodel.barrelShift(&self.viewmodel, camera),
        .updrafts = self.bvh.updrafts,
    });
}

/// Build the peer-capsule instance list for the current frame from
/// the published snapshot. Skips `players[0]` (the local viewer);
/// emits one instance per active peer slot. Pre-spawn (sim not yet
/// initialised) or empty-snapshot frames produce an empty list,
/// which the render graph uses to skip the peer pass entirely.
///
/// Peer poses blend between two snapshots (see `everyone` and
/// `gfx_peers.produce`), so they move smoothly at any refresh rate.
fn producePeerFrame(self: *Engine, now_ns: u64) void {
    self.peer_frame.beast_count = 0;
    self.peer_frame.instance_count = 0;
    self.peer_frame.caster_count = 0;
    if (!self.sim.initialised) return;
    const view = snapshot.renderClaim(self.snapshots);
    if (view.latest.player_count == 0) return;
    const alpha = renderInterpAlpha(self, now_ns);
    const crowd = everyone(self, now_ns);
    gfx_peers.produce(&self.peer_frame, .{
        .prev = crowd.prev,
        .snap = crowd.latest,
        .alpha = crowd.alpha,
        .own = .{ .before = &view.prev.players[0], .latest = &view.latest.players[0], .alpha = alpha },
        .now_ns = now_ns,
        .eye = gfx_camera.fromPlayerSnapshots(&view.prev.players[0], &view.latest.players[0], alpha).eye,
        .body_hp = vitals.BODY_HP,
        .teams = self.sim.teams,
        .species = self.game.species,
        .sizeOf = self.sim.rules.sizeOf,
        .undead = self.sim.rules.undead,
    });
}

/// Compute the snapshot-interp alpha for the current render frame.
/// The single source of the cadence-derived alpha (CLAUDE rule 10):
/// `frameCamera` (camera eye) and `produceFxFrame` (FX basis)
/// both call it, so the two eyes track bit-for-bit.
///
/// `now_ns` is the frame's anchored clock — the same value sim ticked
/// at, threaded down from `runSimPhase` through `runRenderPhase`. It
/// is *not* a fresh `clock.nowNanoseconds()` read: re-reading here
/// would measure a later instant than the camera eye and desync the
/// FX basis from the rendered camera by a few hundred microseconds,
/// breaking the single-clock invariant the file header is built
/// around (CLAUDE rule 16).
fn renderInterpAlpha(self: *const Engine, now_ns: u64) f32 {
    if (!self.sim.initialised) return 0.0;
    if (now_ns <= self.sim.last_tick_ns) return 0.0;
    const elapsed_f: f32 = @floatFromInt(now_ns - self.sim.last_tick_ns);
    const period_f: f32 = @floatFromInt(tick.TICK_PERIOD_NS);
    const alpha = std.math.clamp(elapsed_f / period_f, 0.0, 1.0);
    // Postcondition (CLAUDE rule 11, positive form): the clamp pins
    // the result into the unit interval the camera/FX lerps require.
    assert(alpha >= 0.0);
    assert(alpha <= 1.0);
    return alpha;
}

/// Read `PLAYER_FLAG_FIRING` for `players[0]` across both published
/// snapshots. Returns false before sim has produced its first
/// snapshot (in which case the crosshair stays in idle colour).
///
/// Why we OR across `prev` and `latest`. The FIRING bit is sticky
/// for exactly one sim tick (`weapons.update` clears it on the
/// next tick). At 128 Hz sim vs 120 Hz render the tick periods are
/// 7.81 ms and 8.33 ms respectively, so sim publishes ~7% more
/// often than render samples — roughly every 14 render frames sim
/// double-publishes between two `renderClaim`s. On those frames a
/// FIRING tick that landed in the older publish would be invisible
/// to render (the firing snapshot becomes `prev`, the not-firing
/// one becomes `latest`) and the shot's muzzle flash + crosshair
/// flash would be dropped while the shot itself (hitscan, audio,
/// decal) still happened. Widening the visible window to two sim
/// ticks (~15.6 ms) covers every realistic sim/render cadence pair
/// and gracefully degrades for the rare 3-substep frame.
///
/// Split out so `runOneFrame` stays readable per CLAUDE rule 5.
/// CLAUDE rule 11 — positive invariant: "player exists AND firing
/// in prev or latest" rather than "no player OR not firing".
fn readFiringFlag(self: *const Engine) bool {
    if (!self.sim.initialised) return false;
    const view = snapshot.renderClaim(self.snapshots);
    const latest_firing = view.latest.player_count > 0 and
        (view.latest.players[0].flags & snapshot.PLAYER_FLAG_FIRING) != 0;
    const prev_firing = view.prev.player_count > 0 and
        (view.prev.players[0].flags & snapshot.PLAYER_FLAG_FIRING) != 0;
    return latest_firing or prev_firing;
}

/// Read `players[0].shots_fired` from the latest published
/// snapshot. Returns 0 before sim has produced its first publish
/// (the seeded zero-init buffers). Unlike `readFiringFlag`, we
/// only need `latest` — the counter is monotonic, so the freshest
/// snapshot strictly dominates `prev` for change detection.
/// Reading from `latest.players[0]` touches a cache line
/// `frameCamera` will hit two function calls later, so this
/// is effectively free.
///
/// Split out so `runOneFrame` stays readable per CLAUDE rule 5.
/// CLAUDE rule 11 — positive invariant in the asserts at the
/// call site: "counter advanced" rather than "counter not stale".
fn readShotsFiredCount(self: *const Engine) u32 {
    if (!self.sim.initialised) return 0;
    const view = snapshot.renderClaim(self.snapshots);
    if (view.latest.player_count == 0) return 0;
    return view.latest.players[0].shots_fired;
}

/// Fraction of the host's respawn window still remaining, in
/// `[0, 1]`: 1.0 the instant the host dies, draining to 0.0 when
/// the respawn becomes ready. The HUD turns this into the
/// draining respawn bar's fill width. Returns 0 when alive (the
/// HUD ignores the value in that case, but a defined return keeps
/// the call site total).
///
/// Reads sim's live tick + the host's `death_tick`; the host
/// always uses the human `RESPAWN_DELAY_TICKS` window (peers and
/// bots can differ via `peer_respawn_delay_ticks`, but the local
/// player is always a human). Single-threaded with the sim step,
/// so the read is current.
///
/// CLAUDE rule 17: a cosmetic HUD readout must never abort a
/// frame, so the "clock ran backwards" negative space recovers to
/// a full bar rather than asserting.
fn hostRespawnRemaining(self: *const Engine, host_dead: bool) f32 {
    if (!host_dead) return 0.0;
    const delay: u32 = vitals.RESPAWN_DELAY_TICKS;
    assert(delay >= 1); // health.zig pins this at comptime; restate locally.
    const death_tick: u32 = self.sim.health.death_tick[vitals.HOST_INDEX];
    const now_tick: u32 = @intCast(self.sim.tick_index & 0xFFFF_FFFF);
    if (now_tick < death_tick) return 1.0; // see doc comment.
    const elapsed: u32 = now_tick - death_tick;
    const elapsed_clamped: u32 = if (elapsed < delay) elapsed else delay;
    const remaining_ticks: u32 = delay - elapsed_clamped;
    const fraction: f32 =
        @as(f32, @floatFromInt(remaining_ticks)) / @as(f32, @floatFromInt(delay));
    // Pair of post-conditions (CLAUDE rule 3): the fraction is a
    // well-formed `[0, 1]` the HUD's own asserts also require.
    assert(fraction >= 0.0);
    assert(fraction <= 1.0);
    return fraction;
}

/// Add score, health, kill feed and hit direction to this frame's HUD, and
/// play the hurt sound. The ring to the mixer has one producer, the main
/// thread, and the simulation runs on it too, so pushing from here is safe.
fn updateCombatHud(self: *Engine, now_ns: u64, view_proj: *const math.Mat4) void {
    assert(now_ns > 0);
    const client: ?*const network.NetState = if (self.net) |ns| (if (ns.mode == .client) ns else null) else null;
    if (self.combat_hud.observe(&self.sim.combat, self.sim.health.hp[vitals.HOST_INDEX], now_ns)) {
        const at = self.sim.player.position;
        _ = audio_event_ring.push(self.sim.audio_events, .{
            .sound_id = sounds.SOUND_ID_HURT,
            .voice_priority = sounds.HURT_VOICE_PRIORITY,
            // Where the listener is, so it plays in both ears.
            .position_x_q15 = snapshot.quantizePos(at.x()),
            .position_y_q15 = snapshot.quantizePos(at.y()),
            .position_z_q15 = snapshot.quantizePos(at.z()),
            .tick_emitted = @truncate(self.sim.tick_index),
        });
    }
    const world: ?*const snapshot.WorldSnapshot = if (self.sim.initialised) everyone(self, now_ns).latest else null;
    if (world) |latest| self.combat_hud.listen(latest, now_ns);
    var note: [48]u8 = undefined;
    gfx_combat_hud.append(&self.combat_hud, &self.hud, &.{
        .now_ns = now_ns,
        .width_px = @floatCast(self.renderer.drawable_pixels.width),
        .height_px = @floatCast(self.renderer.drawable_pixels.height),
        .eye = self.sim.player.position,
        .yaw = self.view_yaw,
        .match = if (client != null and client.?.board_tick == 0) null else &self.sim.match,
        .teams = self.sim.teams,
        .grenades = if (self.sim.rules.grenades) self.sim.weapon.grenades else null,
        .rounds = self.sim.weapon.rounds,
        .weapon = self.sim.weapon.kind,
        .scope = gfx_viewmodel.scopeShare(&self.viewmodel),
        .world = world,
        .radar = self.game.radar,
        .show_stats = self.input_state.held_stats,
        .side_note = (if (self.game.note) |line| line(self.game.context, now_ns) else null) orelse syncNote(self, now_ns) orelse sensitivityNote(self, &note, now_ns) orelse sideNote(self, world, now_ns),
        .progress = if (self.game.progress) |progress| progress(self.game.context) else null,
        .verdict = if (self.game.verdict) |verdict| verdict(self.game.context) else null,
        .marks = if (self.game.marks) |marks| marks(self.game.context) else &.{},
        // Behind the settings it would only get in the way of the words.
        .foe = if (self.panel.open) null else if (self.game.foe) |foe| foe(self.game.context) else null,
        .view_proj = view_proj.*,
        .notice = if (client) |ns| switch (network.clientLink(ns)) {
            .joining => "CONNECTING TO THE SERVER",
            .playing => if (self.game.notice) |notice| notice(self.game.context, now_ns) else null,
            .rejoining => "CONNECTION LOST. RECONNECTING",
            .wrong_map => "THE SERVER PLAYS ANOTHER MAP. START THE GAME AGAIN",
            .guest_is_old => "UPDATE YOUR APP TO JOIN",
            .host_is_old => "THE HOST NEEDS TO UPDATE",
        } else looks.notice(&self.look, now_ns) orelse if (self.panel.open) null else if (self.game.notice) |notice| notice(self.game.context, now_ns) else null,
        .letters = &self.glyph_atlas.letters,
        .side_inset_px = if (engine_root.on_phone) self.touch.area.left * @as(f32, @floatCast(self.window.scale_factor)) else 0,
    });
    const scale: f32 = @floatCast(self.window.scale_factor);
    if (self.panel.open) {
        gfx_panel_hud.append(&self.hud, &.{ .panel = &self.panel, .chosen = &self.input_state.settings, .level = self.panel.levelShown(&self.input_state), .area = &self.touch.area, .letters = &self.glyph_atlas.letters, .scale = scale, .paused = standsStill(self) });
    } else {
        gfx_touch_hud.append(&self.touch, &self.hud, &self.glyph_atlas.letters, scale, self.input_state.held_stats);
    }
    assert(self.hud.instance_count > 0);
}

/// Reconcile sim's `peer_players` with the transport's connection
/// table for Pass 8.7.2. For each connection slot:
///   * `connected` and `peer_players[slot].state == inactive`:
///     bring the player into the match (`respawn.admitPeer`).
///   * not `connected` (pending / disconnected / invalid) and
///     `peer_players[slot].state == active`: deactivate so the
///     next snapshot drops the peer.
///   * stable states (both active+connected or both
///     inactive+!connected): no-op.
///
/// Idempotent on stable-state frames. Called once per frame in
/// server mode after `netTick`.
///
/// CLAUDE rule 5: 26 lines.
fn reconcilePeerPlayers(self: *Engine, ns: *const network.NetState) void {
    assert(ns.mode == .server);
    const pp = self.peer_players;
    if (self.sim.teams) |table| network.serverPassWishes(ns, table);

    // Cap the scan at the transport's high-water mark; slots
    // beyond it have never been brought up by the connection
    // table and can't be `connected`. Walking only the live
    // range keeps the cost proportional to actual peer count.
    // Beasts live below the first one, without a connection.
    var slot: u32 = ns.transport.connection_first;
    while (slot < ns.transport.connection_high_water) : (slot += 1) {
        const conn_connected = ns.transport.connections[slot].state == .connected;
        const peer_active = pp.state[slot] == .active;
        if (conn_connected and !peer_active) {
            respawn.admitPeer(&self.sim, slot);
        } else if (!conn_connected and peer_active) {
            respawn.retirePeer(&self.sim, slot);
        }
        // else: stable; no-op.
    }
    // Post: every connected peer below the high water has an
    // active slot. CLAUDE rule 3 — the matching invariant is
    // expensive to check in full (linear scan), so we sample
    // the slot we just touched.
    if (ns.transport.connection_high_water > 0) {
        const top = ns.transport.connection_high_water - 1;
        if (ns.transport.connections[top].state == .connected) {
            assert(pp.state[top] == .active);
        }
    }
}

/// Result of draining the input ring for one frame: the diagnostic
/// event count plus the newest fresh fire/look input timestamp seen
/// (ns, mach scale; 0 when the frame carried none). The latter is the
/// input side of the perf tier 2 click-to-photon measurement — the
/// engine threads it down to the present so `latency_stats` can pair it
/// with the drawable's `presentedTime`. Newest (not oldest) because the
/// frame reflects the freshest input the player perceives as the cause
/// of what they see — see `drainInputRing` and perf lever 1.
const DrainResult = struct {
    events_drained: u32,
    newest_latency_input_ns: u64,
};

/// True for the input events click-to-photon cares about: aiming
/// (`mouse_move`) and firing (`mouse_button_down`). Movement keys and
/// scroll are excluded — they aren't the "what the player feels" signal
/// perf tier 2 measures. CLAUDE rule 11: stated as the positive set.
inline fn isLatencyRelevant(tag: input.EventTag) bool {
    return tag == .mouse_move or tag == .mouse_button_down;
}

/// Drain every input event and apply it, unless the settings keep it.
/// Returns the event count (for diagnostics) and the newest fresh
/// fire/look timestamp (for click-to-photon).
///
/// The loop is bounded by `INPUT_RING_CAPACITY` — the strict upper bound
/// on how many events can be sitting in the SPSC ring between AppKit's
/// native dispatch (producer) and this once-per-vsync drain (consumer).
fn drainInputRing(self: *Engine) DrainResult {
    const ring = &self.input_ring;
    var events_drained: u32 = 0;
    // The *newest* relevant timestamp this frame. Every event drained
    // here is reflected by the same photon — they're all applied to
    // `state` before this frame encodes — so the only question is which
    // one to attribute the latency to. We pick the freshest: under
    // continuous mouse-look a frame coalesces several `mouse_move`s and
    // the camera reflects their *sum*, including the newest delta, so
    // the newest input is the one the player perceives as the cause of
    // what they see. Pairing the oldest instead charged ~1 frame of ring
    // staleness the player never feels (perf lever 1). 0 is
    // both the max-identity here and the "none seen" / no-input sentinel
    // the pending FIFO expects, and every real timestamp is > 0 (guarded
    // below) — so no separate sentinel collapse is needed.
    var newest_input_ns: u64 = 0;
    var i: u32 = 0;
    while (i < limits.INPUT_RING_CAPACITY) : (i += 1) {
        const ev = ring.pop() orelse break;
        events_drained += 1;
        if (isLatencyRelevant(ev.tag) and ev.timestamp_ns != 0) {
            if (ev.timestamp_ns > newest_input_ns) newest_input_ns = ev.timestamp_ns;
        }
        if (!self.panel.take(&self.input_state, &self.touch.area, &ev)) commands.applyEvent(&self.input_state, ev);
    }
    // Strict-less-than: the loop only reaches the cap if `pop` kept
    // returning events for `INPUT_RING_CAPACITY` consecutive iterations
    // *without* hitting the empty case — i.e. the ring was completely
    // full and somehow stayed that way. SPSC semantics make that
    // unreachable (the consumer drains as it goes), so the assertion
    // is a real DoS check, not a tautology.
    assert(i < limits.INPUT_RING_CAPACITY);
    // One `events_drained += 1` per loop entry that popped an event, and
    // the loop breaks before incrementing on the empty case — so the
    // drained count can never exceed the iteration count.
    assert(events_drained <= i);
    if (ring.dropped_count > 0) {
        log.note(
            "[input] dropped={d} events; raise INPUT_RING_CAPACITY\n",
            .{ring.dropped_count},
        );
        ring.dropped_count = 0;
    }
    return .{
        .events_drained = events_drained,
        .newest_latency_input_ns = newest_input_ns,
    };
}
