//! Engine diagnostics + startup banners.
//!
//! Extracted verbatim from `engine.zig`: the `Engine` struct rightly
//! owns every handle, but the banner + once-per-second telemetry
//! *printers* are procedures, not ownership. Moving them here keeps
//! `engine.zig` to the struct, `initInPlace`, and `deinit` (CLAUDE
//! rule 5 / rule 10 applied at file granularity).
//!
//! These functions take `self: *Engine` (or `*const Engine`) and read
//! engine state to format stderr lines. They never mutate sim/render
//! state — only the per-line `last_*_log_ns` cadence anchors, which
//! are the printer's own bookkeeping. The `Engine` type is imported
//! back from the parent (`../engine.zig`); Zig resolves the file-level
//! cycle lazily, the same idiom `sim/systems/*` use against
//! `tick.SimState`.

const std = @import("std");
const assert = std.debug.assert;

const ai_bot = @import("../ai/bot.zig");
const directors = @import("../ai/director.zig");
const audio_event = @import("../audio/event_ring.zig");
const audio_mixer = @import("../audio/mixer.zig");
const audio_sounds = @import("../audio/sounds.zig");
const maps = @import("../maps/maps.zig");
const clock = @import("../platform/clock.zig");
const cocoa = @import("../platform/cocoa.zig");
const gfx_buffers = @import("../gfx/buffers.zig");
const gfx_fx = @import("../gfx/fx.zig");
const gfx_hud = @import("../gfx/hud.zig");
const gfx_peers = @import("../gfx/peers.zig");
const vitals = @import("../sim/health.zig");
const limits = @import("../limits.zig");
const network = @import("../net/net.zig");
const peers = @import("../sim/peer_players.zig");
const socket = @import("../platform/socket.zig");
const transport = @import("../net/transport.zig");

const engine_root = @import("../engine.zig");
const Engine = engine_root.Engine;

/// One line per decision, so a run can be read back afterwards.
pub fn logDirector(self: *const Engine, action: directors.Action) void {
    const zones = maps.active.zones;
    const ground = &(self.ground orelse return);
    assert(zones.len > 0);
    assert(ground.lane_count > 0);
    const seconds = @as(f32, @floatFromInt(self.sim.tick_index)) / limits.SIM_HZ;
    switch (action) {
        .play => |*orders| std.debug.print("[director] {d:.1} s: {s} at {s} by {s}, {s}\n", .{
            seconds,                                       @tagName(orders.plan.kind),                        zones[ground.lanes[orders.plan.place]].name,
            zones[ground.lanes[orders.plan.by_lane]].name, if (orders.step == .gather) "gathering" else "go",
        }),
        .march => |march| {
            if (march.leg.done) |*report| {
                std.debug.print("[drill] {d:.1} s: {s}:", .{ seconds, zones[ground.lanes[report.lane]].name });
                for (report.ticks[0..report.count], 0..) |ticks, bot| {
                    if (ticks) |taken| std.debug.print(" bot {d} arrived in {d:.1} s;", .{ bot, @as(f32, @floatFromInt(taken)) / limits.SIM_HZ }) else std.debug.print(" bot {d} NEVER ARRIVED;", .{bot});
                }
                std.debug.print("\n", .{});
            }
            std.debug.print("[drill] {d:.1} s: everyone to {s}\n", .{ seconds, zones[ground.lanes[march.leg.lane]].name });
        },
        .shift => |move| std.debug.print("[director] {d:.1} s: the map {s}\n", .{ seconds, if (move.out) "opens" else "closes" }),
    }
}

/// Print the multi-phase startup banner to stderr. Called once from
/// `Engine.initInPlace` after every subsystem is up.
pub fn logStartupBanner(self: *const Engine) void {
    const size = cocoa.getContentSize(&self.window);
    std.debug.print(
        "frag phase 1: window {d:.0}x{d:.0} @ {d:.1}x backing scale, drawable {d:.0}x{d:.0}px, display {d:.1} Hz\n",
        .{
            size.width,
            size.height,
            self.window.scale_factor,
            self.renderer.drawable_pixels.width,
            self.renderer.drawable_pixels.height,
            self.renderer.display_refresh_hz,
        },
    );
    // Phase 5 banner — vertex/index/tri/node counts plus build
    // timings. PLAN gates: BVH < 20 ms, AO < 30 ms.
    const ms_bvh = @as(f64, @floatFromInt(self.bvh_build_ns)) / 1.0e6;
    const ms_ao = @as(f64, @floatFromInt(self.ao_bake_ns)) / 1.0e6;
    const ms_map = @as(f64, @floatFromInt(self.map_bake_ns)) / 1.0e6;
    std.debug.print(
        "frag phase 5: map verts={d} indices={d} tris={d} bvh_nodes={d} zones={d} bake_ms={d:.2} bvh_ms={d:.2} ao_ms={d:.2}\n",
        .{
            maps.active.vertices.len,
            maps.active.indices.len,
            self.bvh.tri_count,
            self.bvh.node_count,
            maps.active.zones.len,
            ms_map,
            ms_bvh,
            ms_ao,
        },
    );
    // Phase 6.1 banner — mesh + PSO + camera. Reports MSL compile
    // time (the dominant init cost in 6.1) and total GPU bytes
    // resident. PLAN gate: render at 120 Hz, GPU < 0.5 ms.
    const ms_pso = @as(f64, @floatFromInt(self.pso_build_ns)) / 1.0e6;
    std.debug.print(
        "frag phase 6.1: gpu_bytes={d} pso_ms={d:.2} cam_eye=({d:.1},{d:.1},{d:.1})\n",
        .{
            gfx_buffers.bytesUploaded(&self.mesh),
            ms_pso,
            self.camera.eye.x(),
            self.camera.eye.y(),
            self.camera.eye.z(),
        },
    );
    // Phase 6.2 banner — render graph + HUD. Reports the HUD PSO
    // build time + the graph's pass cap so a future bump to
    // MAX_PASSES_PER_FRAME shows up in stderr.
    const ms_hud_pso = @as(f64, @floatFromInt(self.hud_pso_build_ns)) / 1.0e6;
    std.debug.print(
        "frag phase 6.2: hud_pso_ms={d:.2} hud_bar_cap={d} rg_pass_cap={d}\n",
        .{
            ms_hud_pso,
            gfx_hud.HUD_BAR_CAPACITY,
            limits.MAX_PASSES_PER_FRAME,
        },
    );
    // Phase 7 Pass 7.1 banner — player capsule + first-person
    // camera. Reports spawn point, initial yaw, and the sim hz.
    // Controls: WASD = walk, Space = jump, Esc = quit.
    std.debug.print(
        "frag phase 7.1: player spawn=({d:.1},{d:.1},{d:.1}) yaw_deg={d:.0} sim_hz={d} (WASD/Space/Esc)\n",
        .{
            self.sim.player.position.x(),
            self.sim.player.position.y(),
            self.sim.player.position.z(),
            self.sim.player.yaw * 180.0 / std.math.pi,
            limits.SIM_HZ,
        },
    );
    // Phase 7 Pass 7.2 banner — capsule-vs-mesh sweep + mouse
    // capture. Reports the player capsule dims, sweep tunables,
    // and whether mouse capture armed successfully.
    std.debug.print(
        "frag phase 7.2: capsule h={d:.2}m r={d:.2}m sweep_iters={d} skin={d:.4}m mouse_capture={s}\n",
        .{
            @import("../game/player.zig").PLAYER_HEIGHT,
            @import("../game/player.zig").PLAYER_RADIUS,
            @import("../core/capsule.zig").MAX_PUSH_ITERATIONS,
            @import("../core/capsule.zig").SKIN_M,
            if (self.mouse_capture.armed) "armed" else "disarmed",
        },
    );
    // Phase 7 Pass 7.3 banner — hitscan + crosshair. Reports the
    // weapon's fire rate, hitscan range, decal ring capacity, and
    // crosshair gap (left-mouse fires).
    const guns = @import("../sim/weapons.zig");
    const sim_hz_f: f32 = @floatFromInt(limits.SIM_HZ);
    const cycle_ticks = (guns.BURST_ROUNDS - 1) * guns.BURST_ROUND_INTERVAL_TICKS + guns.BURST_RECOVERY_TICKS;
    const rpm = sim_hz_f * guns.BURST_ROUNDS * 60.0 / cycle_ticks;
    std.debug.print(
        "frag phase 7.3: weapon burst={d} rpm={d:.0} range={d:.0}m decal_cap={d} crosshair_gap={d:.0}px (LMB fires)\n",
        .{
            guns.BURST_ROUNDS,
            rpm,
            guns.HITSCAN_MAX_RANGE_M,
            limits.MAX_DECALS,
            gfx_hud.HUD_CROSSHAIR_GAP_PX,
        },
    );
    // Phase 7 Pass 7.4 banner — FX pass + HUD muzzle flash.
    // Reports the FX PSO build time, max instance count, tracer
    // lifetime, decal fade duration, and the HUD flash's total
    // decay duration so a future regression in any of them shows
    // up in stderr without needing a profiler.
    const ms_fx_pso = @as(f64, @floatFromInt(self.fx_pso_build_ns)) / 1.0e6;
    const decal_fade_s: f32 =
        @as(f32, @floatFromInt(gfx_fx.FX_DECAL_FADE_TICKS)) / sim_hz_f;
    const tracer_life_ms: f32 =
        @as(f32, @floatFromInt(gfx_fx.FX_TRACER_LIFETIME_TICKS)) /
        sim_hz_f * 1000.0;
    const flash_ms: f32 =
        @as(f32, @floatFromInt(gfx_hud.HUD_FLASH_DURATION_NS)) / 1.0e6;
    std.debug.print(
        "frag phase 7.4: fx_pso_ms={d:.2} fx_max_instances={d} decal_fade_s={d:.0} tracer_life_ms={d:.0} flash_ms={d:.0} flash_peak={d:.2}\n",
        .{
            ms_fx_pso,
            gfx_fx.MAX_FX_INSTANCES,
            decal_fade_s,
            tracer_life_ms,
            flash_ms,
            gfx_hud.HUD_FLASH_PEAK_ALPHA,
        },
    );
    // Phase 7 Pass 7.7 banner — peer-capsule render proxies.
    // Reports the peer PSO build time, max simultaneous capsules,
    // and the baked mesh's vertex/index counts so a tessellation
    // bump surfaces in stderr alongside the other render budgets.
    const ms_peer_pso = @as(f64, @floatFromInt(self.peer_pso_build_ns)) / 1.0e6;
    const bot_proxy = @import("../geom/bot_proxy.zig");
    std.debug.print(
        "frag phase 7.7: peer_pso_ms={d:.2} max_peers={d} bot_verts={d} bot_tris={d}\n",
        .{
            ms_peer_pso,
            gfx_peers.MAX_PEER_INSTANCES,
            bot_proxy.TOTAL_VERTS,
            bot_proxy.TOTAL_INDICES / 3,
        },
    );
    // Phase 7 Pass 7.5 banner — audio. Reports whether the AU
    // armed (silence-on-failure is non-fatal), the sound palette's
    // `.rodata` bytes, the voice pool capacity, and the per-callback
    // deadline so a regression in any of them shows up in stderr
    // without needing an external audio profiler.
    const buffer_ms: f32 =
        @as(f32, @floatFromInt(limits.AUDIO_BUFFER_FRAMES)) /
        @as(f32, @floatFromInt(limits.AUDIO_SAMPLE_RATE)) * 1000.0;
    std.debug.print(
        "frag phase 7.5: audio={s} sample_rate={d}Hz buffer={d}fr ({d:.2}ms) voices={d} sounds_kib={d:.1} init_errors={d}\n",
        .{
            if (self.audio.armed) "armed" else "silent",
            limits.AUDIO_SAMPLE_RATE,
            limits.AUDIO_BUFFER_FRAMES,
            buffer_ms,
            limits.MAX_SOUND_VOICES,
            @as(f32, @floatFromInt(audio_sounds.totalBytes())) / 1024.0,
            self.audio.init_errors,
        },
    );
    // Phase 8 Pass 8.6 banner — net plumbing. Reports the active
    // mode, the bound endpoint (server) or the target endpoint
    // (client), and the connection caps. Offline mode prints a
    // short line for symmetry so the banner block is consistent
    // across runs.
    logNetStartupBanner(self);
    // Phase 7 Pass 7.6 banner — AI bots. Reports the bot count
    // (0 in single-player or networked modes), the per-bot
    // tunables, and the seeding policy. Stays silent on a
    // zero-bot run to keep the banner block compact for the
    // single-player case.
    if (self.bot_count > 0) {
        std.debug.print(
            "frag phase 7.6: bots={d} places={d} explore_ms={d:.0} aim_cap={d:.0}pts/tick fire_thresh={d:.3}rad seed=0x{x}\n",
            .{
                self.bot_count,
                self.ground.?.routes.count,
                @as(f64, @floatFromInt(self.explore_ns)) / 1.0e6,
                ai_bot.MAX_AIM_DELTA_POINTS_PER_TICK,
                ai_bot.FIRE_ANGLE_THRESHOLD_RAD,
                engine_root.BOT_SEED_V1,
            },
        );
    }
}

/// Print the Phase 8.7.2 net banner. Split out so `logStartupBanner`
/// stays under the 70-line CLAUDE rule 5 budget.
fn logNetStartupBanner(self: *const Engine) void {
    switch (self.net_config.mode) {
        .offline => std.debug.print(
            "frag phase 8.7.2: net=offline (single-player)\n",
            .{},
        ),
        .server => {
            const ns = self.net.?;
            const ep = transport.transportLocalEndpoint(&ns.transport) catch socket.Endpoint{
                .host_addr = 0,
                .host_port = 0,
                ._pad = 0,
            };
            std.debug.print(
                "frag phase 8.7.2: net=server bound=0.0.0.0:{d} max_peers={d} history_slots={d} input_ring={d} peer_players={d}\n",
                .{
                    ep.host_port,
                    ns.transport.connection_limit,
                    @import("../net/snapshot_history.zig").SNAPSHOT_HISTORY_CAPACITY,
                    limits.INPUT_RING_TICKS_PER_PEER,
                    limits.MAX_NET_PLAYERS,
                },
            );
        },
        .client => {
            const cfg = self.net_config;
            const addr = cfg.connect_endpoint.host_addr;
            std.debug.print(
                "frag phase 8.7.2: net=client target={d}.{d}.{d}.{d}:{d} handshake_retries={d}\n",
                .{
                    (addr >> 24) & 0xFF,
                    (addr >> 16) & 0xFF,
                    (addr >> 8) & 0xFF,
                    addr & 0xFF,
                    cfg.connect_endpoint.host_port,
                    @import("../net/handshake.zig").DEFAULT_CONFIG.max_handshake_attempts,
                },
            );
        },
    }
}

/// Print a one-line audio diagnostic at most once per
/// `stats.report_interval_ns` (1 s). Reads diagnostic counters
/// only — never mutates mixer or backend state. Counters are
/// monotonic single-writer values; reading them from the main
/// thread without synchronisation is safe (we may see a slightly
/// stale value, never a torn one for u64 on aarch64).
pub fn logAudioDiagnostic(self: *Engine) void {
    const now_ns = clock.nowNanoseconds();
    if (now_ns < self.last_audio_log_ns) return; // monotonic clock; defensive
    const elapsed_ns: u64 = now_ns - self.last_audio_log_ns;
    if (elapsed_ns < self.stats.report_interval_ns) return;
    // Past both guards: the clock advanced monotonically and a full
    // report interval has elapsed since the last line.
    assert(now_ns >= self.last_audio_log_ns);
    assert(elapsed_ns >= self.stats.report_interval_ns);
    self.last_audio_log_ns = now_ns;

    const guns = @import("../sim/weapons.zig");
    const armed_str: []const u8 = if (self.audio.armed) "armed" else "silent";
    const shots_fired: u32 = self.sim.weapon.shots_fired;
    const fire_drained: u32 = self.mixer.events_by_sound_id[guns.SOUND_ID_FIRE];
    const impact_drained: u32 = self.mixer.events_by_sound_id[guns.SOUND_ID_IMPACT];
    // Hit-feedback #2 — local-player enemy-hit confirms (body + head).
    // These are the centred ticks retargeted off the impact slot in
    // `tick.tickOnce`; their drain count should track the host's
    // capsule connects. A non-zero `hit` with `impact` only climbing
    // on wall shots is the signal the split landed correctly.
    const hit_drained: u32 = self.mixer.events_by_sound_id[guns.SOUND_ID_HIT_BODY] +
        self.mixer.events_by_sound_id[guns.SOUND_ID_HIT_HEAD];
    const last_id: u8 = self.mixer.last_voice_sound_id;
    const last_dist: f32 = self.mixer.last_voice_distance;
    const last_gl: f32 = self.mixer.last_voice_gain_l;
    const last_gr: f32 = self.mixer.last_voice_gain_r;
    const cb_invocations: u64 = self.audio.callback_invocations;
    // Pass 7.5.1 ring diagnostics: `overruns` should stay at 0
    // under any realistic load; `pending` is the instantaneous
    // backlog (typically 0–2 between callbacks).
    const ring_overruns: u64 = self.audio_event_ring.overruns_total.load(.monotonic);
    const ring_pending: u64 = audio_event.pendingCount(self.audio_event_ring);

    // `fire_drained` and `impact_drained` should track
    // `shots_fired` (every shot emits a fire event; only hits emit
    // an impact event). If `impact_drained < shots_fired - misses`,
    // hits are landing but the mixer isn't seeing them — a sim
    // → ring bug. `last_*` shows the last started voice's
    // listener-relative distance and stereo gains; gain near zero
    // explains "event drained but no sound heard."
    std.debug.print(
        "[audio] {s} cb={d} shots={d} fire={d} impact={d} hit={d} active={d} ring={d}/{d} overruns={d} | last id={d} dist={d:.2}m L={d:.2} R={d:.2}\n",
        .{
            armed_str,
            cb_invocations,
            shots_fired,
            fire_drained,
            impact_drained,
            hit_drained,
            audio_mixer.activeVoiceCount(self.mixer),
            ring_pending,
            audio_event.Capacity,
            ring_overruns,
            last_id,
            last_dist,
            last_gl,
            last_gr,
        },
    );
}

/// Print a one-line net diagnostic at most once per
/// `stats.report_interval_ns` (1 s). Offline mode is a no-op so
/// stderr stays uncluttered when net isn't engaged.
///
/// Server line: connected/pending peer counts + the cumulative
/// deltas-sent / bytes-sent / baseline-hit-rate. A stalled handshake
/// shows up as `connected=0 pending=N`; a stalled send shows up
/// as `sent=N bytes=...` not advancing.
///
/// Client line: connection state + the latest decoded tick. A
/// healthy connection has `latest_decoded` advancing at roughly
/// the server's send cadence; a stalled receive shows up as
/// `decoded` not advancing or `errors` growing.
pub fn logNetDiagnostic(self: *Engine) void {
    const ns = self.net orelse return;
    const now_ns = clock.nowNanoseconds();
    if (now_ns < self.last_net_log_ns) return; // monotonic clock; defensive
    const elapsed_ns: u64 = now_ns - self.last_net_log_ns;
    if (elapsed_ns < self.stats.report_interval_ns) return;
    // Past both guards: the clock advanced monotonically and a full
    // report interval has elapsed since the last line.
    assert(now_ns >= self.last_net_log_ns);
    assert(elapsed_ns >= self.stats.report_interval_ns);
    self.last_net_log_ns = now_ns;

    const connected = network.connectedPeerCount(ns);
    const pending = network.pendingPeerCount(ns);
    const c = &ns.counters;

    switch (ns.mode) {
        .server => {
            const total = c.baseline_hits_total + c.baseline_misses_total;
            const hit_pct: f32 = if (total == 0)
                0.0
            else
                @as(f32, @floatFromInt(c.baseline_hits_total)) /
                    @as(f32, @floatFromInt(total)) * 100.0;
            // Pass 8.7.1: inputs_in surfaces the recv path
            // health. Decode errors / stale drops / duplicates
            // appear on the second half so a sustained issue is
            // visible without expanding the line into a HUD.
            // Pass 8.7.2: peer_sim_active surfaces the count of
            // peer players sim is currently advancing. Lags
            // connected by at most one frame (reconciliation
            // runs after netTick), so a steady-state mismatch is
            // a bug in the reconcile loop.
            const peer_sim_active = peers.peerCount(self.peer_players);
            // Pass 8.7.9: lag-comp counters surface the rewind
            // health. `latest_tick` is the most recent recorded
            // history slot — should track sim's tick index minus
            // one (the sentinel-skip on tick 0). `rewound` is the
            // running count of fires that consulted the ring;
            // `cap_hits` is the subset that landed on a peer
            // (peer-vs-peer hit rate proxy). `oow` (out-of-window)
            // should stay at 0 on a healthy LAN; sustained
            // non-zero means a peer's view-tick is more than
            // ~1 s behind sim's latest publish — RTT, bandwidth,
            // or per-peer stall investigation territory. The
            // block reads zeroed when no history is attached
            // (server-only feature) which prints visibly as
            // `latest=0 rewound=0 cap_hits=0 oow=0`.
            var lagcomp_latest: u32 = 0;
            var lagcomp_rewound: u64 = 0;
            var lagcomp_cap_hits: u64 = 0;
            var lagcomp_oow: u64 = 0;
            if (self.player_history) |hist| {
                lagcomp_latest = hist.latest_tick;
                lagcomp_rewound = hist.rewound_fires_total;
                lagcomp_cap_hits = hist.capsule_hits_total;
                lagcomp_oow = hist.out_of_window_drops_total;
            }
            // Pass 8.7.10: damage / death / respawn counters
            // sourced from sim's inline `HealthState`. `dmg` is
            // the total damage applications that actually
            // landed on a live target (capsule hits that
            // weren't on a corpse); `deaths` is the subset that
            // killed; `respawns` should track `deaths` with a
            // 1-second delay per kill. `host_hp` surfaces the
            // local player's current HP so an operator can
            // verify the server's own player got shot. The
            // block reads from `sim.health` unconditionally
            // because the table is inline (no optional pointer
            // to nil-check, unlike `player_history`).
            const dmg_total = self.sim.health.damage_applied_total;
            const deaths_total = self.sim.health.deaths_total;
            const respawns_total = self.sim.health.respawns_total;
            const host_hp = self.sim.health.hp[vitals.HOST_INDEX];
            // Pass 8.8: synthetic packet-loss accounting. The
            // `loss_send` field surfaces the cumulative send-side
            // drops attributable to the `--loss` CLI flag. On a
            // non-loss run the field stays at 0 for the entire
            // process lifetime; we still emit it so an operator
            // can confirm the no-loss path is wired correctly.
            const loss_send_total = ns.transport.synthetic_send_drops_total;
            std.debug.print(
                "[net] server peers={d}/{d} pending={d} sent={d} bytes={d} errors={d} baseline_hit={d:.1}% inputs_in={d} accepted={d} dec_err={d} stale={d} dup={d} peer_sim={d} lagcomp latest={d} rewound={d} cap_hits={d} oow={d} dmg={d} deaths={d} respawns={d} host_hp={d} loss_send={d} input_on_time={d} input_late_or_lost={d}\n",
                .{
                    connected,
                    ns.transport.connection_limit,
                    pending,
                    c.deltas_sent_total,
                    c.delta_bytes_sent_total,
                    c.delta_send_errors_total,
                    hit_pct,
                    c.inputs_received_total,
                    c.inputs_accepted_total,
                    c.input_decode_errors_total,
                    c.inputs_dropped_stale_total,
                    c.inputs_dropped_duplicate_total,
                    peer_sim_active,
                    lagcomp_latest,
                    lagcomp_rewound,
                    lagcomp_cap_hits,
                    lagcomp_oow,
                    dmg_total,
                    deaths_total,
                    respawns_total,
                    host_hp,
                    loss_send_total,
                    c.input_lookups_hit_total,
                    c.input_lookups_missed_total,
                },
            );
        },
        .client => {
            const conn_state = ns.transport.connections[ns.client_handshake.server_conn_index].state;
            const state_str: []const u8 = switch (conn_state) {
                .invalid => "invalid",
                .pending => "pending",
                .connected => "connected",
                .disconnected => "disconnected",
            };
            // Pass 8.7.1: inputs_out surfaces the client's send
            // path. `send_err` should stay 0; a sustained non-
            // zero means the kernel send buffer is full (game-
            // breaking on a LAN, recoverable on the internet).
            // Pass 8.7.3: reconcile_* counters surface the
            // prediction reconciliation health. `snapped` should
            // stay near zero on a healthy LAN (predictions match
            // authoritative); a sustained non-zero value points
            // at a sim divergence between client and server.
            // `replay_ticks` divided by `snapped` is the average
            // replay depth — should track the round-trip latency
            // in ticks (~RTT × SIM_HZ).
            const rc = &ns.reconcile_counters;
            // Pass 8.8: same `loss_send` surface on the client
            // side. Mirrors the server line so an operator
            // running both ends sees symmetric loss accounting.
            const loss_send_total = ns.transport.synthetic_send_drops_total;
            std.debug.print(
                "[net] client {s} decoded={d} errors={d} latest_tick={d} handshake_reqs={d} inputs_out={d} send_err={d} my_slot={d} reconcile invocs={d} in_sync={d} snapped={d} replay_ticks={d} too_long={d} loss_send={d} tick_corrections={d} tick_jumps={d}\n",
                .{
                    state_str,
                    c.deltas_decoded_total,
                    c.delta_decode_errors_total,
                    c.latest_decoded_tick,
                    ns.client_handshake.handshake_requests_sent_total,
                    c.inputs_sent_total,
                    c.input_send_errors_total,
                    ns.client_my_slot,
                    rc.invocations_total,
                    rc.in_sync_total,
                    rc.snapped_total,
                    rc.replay_ticks_total,
                    rc.replay_too_long_total,
                    loss_send_total,
                    c.tick_corrections_total,
                    c.tick_jumps_total,
                },
            );
        },
        .offline => unreachable,
    }
}
