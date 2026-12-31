//! All hard caps live here. CLAUDE.md rule 4: put a limit on everything.
//!
//! These values are deliberate caps, not hardware limits. They were sized
//! with back-of-envelope budgets and are checked at every
//! buffer boundary with assertions. If we hit one, the assertion fires
//! and we know the cap is wrong — the data is never wrong.
//!
//! Phase 1 only uses a small subset (mostly window-related constants),
//! but the full set is captured here so we never grow them piecemeal.
//! Bumping a cap should be a code review event with a clear "why".

const std = @import("std");
const assert = std.debug.assert;

// =============================================================================
// Job system (Phase 3)
// =============================================================================

/// Deliberate cap, not a hardware limit. M1/M2 Pro = 6–8 P-cores;
/// M3 Max = 12; M4 Max = 16. Beyond 8 we run out of independent work
/// per frame and lose to scheduling overhead. Bump only after profiling.
pub const MAX_WORKERS: u32 = 8;

/// One fiber per concurrently-suspended job. Most jobs run to completion
/// on a worker without suspending; fibers only exist for `wait_for_zero`-
/// style dependencies. 256 ≫ MAX_WORKERS is plenty.
pub const MAX_FIBERS: u32 = 256;

pub const MAX_JOBS_PER_FRAME: u32 = 4096;

/// Hard cap on rejection-sampling retries in `workers.pickVictim`. The
/// rejection probability is 1/n per try (n = worker_count, at most
/// MAX_WORKERS), so the odds of even a few consecutive rejections are
/// vanishingly small; 64 is an enormous margin for a healthy rng and
/// exists only so a corrupt or stuck rng fails fast instead of spinning
/// forever (rule 4 — every loop needs a bound).
pub const MAX_VICTIM_REJECTIONS: u32 = 64;

// =============================================================================
// ECS (Phase 4)
// =============================================================================

pub const MAX_ENTITIES: u32 = 4096;
pub const MAX_ARCHETYPES: u32 = 64;
pub const ENTITIES_PER_CHUNK: u32 = 1024;

/// Cap on distinct component *types* registered with the world. v1
/// expects ~6 (Transform, Velocity, BoxBounds, Health, Owner, Tags);
/// 32 leaves a large safety margin without inflating the
/// `ComponentMask` past `u32`. The `mask` width is load-bearing —
/// see `ecs/archetype.zig`'s `comptime` assertion.
pub const MAX_COMPONENT_TYPES: u8 = 32;

/// Global chunk pool size. Each chunk holds `ENTITIES_PER_CHUNK`
/// entities, so the algebraic minimum is
/// `MAX_ENTITIES / ENTITIES_PER_CHUNK = 4`. Doubled for headroom
/// during entity migration between archetypes (an entity moving
/// between two near-empty archetypes briefly needs both chunks
/// alive). 8 chunks × (4 KiB entities + 256 KiB storage) ≈ 2.1 MiB,
/// well within the per-engine memory envelope.
pub const MAX_CHUNKS_TOTAL: u16 = 8;

/// Bytes of SoA component storage per chunk. Sized for the
/// worst-case plausible v1 archetype: ~6 components averaging 32 B
/// each = 192 B/entity × 1024 entities = 192 KiB, rounded up to
/// 256 KiB for alignment padding between SoA sections. The Phase 4
/// concrete mix (Transform 64 + Velocity 16 + BoxBounds 32 ≈ 112 B ×
/// 1024 ≈ 112 KiB) sits comfortably under this. Bump only if a future
/// archetype trips the per-archetype layout assertion in
/// `ecs/archetype.zig`. CLAUDE rule 4: hitting this cap is a
/// code-review event.
pub const CHUNK_STORAGE_BYTES: u32 = 256 * 1024;

// =============================================================================
// Gameplay (Phase 7)
// =============================================================================

pub const MAX_PLAYERS: u32 = 32; // CS-class

/// Hard cap on hit-capsule targets a single hitscan probe may test
/// (`weapons.traceShotWithCapsules`, `sim/tick.zig`'s per-fire
/// target arrays). Each player contributes TWO volumes — a wide
/// body and a narrow head (`game/player.zig`'s two-cylinder model) —
/// so this is twice `MAX_NET_PLAYERS`. Worst case is one shot from
/// the host fired while all 32 player slots are occupied: 32 targets
/// × 2 volumes = 64. A full hunt needs more, because hogs have seven volumes
/// each (`hunt/hog.zig`) and hunters can hit one another. Bounds the per-fire
/// stack array; hitting it is a code-review event (CLAUDE rule 4).
pub const MAX_HIT_CAPSULES: u32 = @max(MAX_NET_PLAYERS * 2, MAX_HOGS * 7 + MAX_HUNTERS * 2);

/// Grenades in the air plus blasts still being drawn. Every fighter can
/// have both of theirs out at once, just about.
pub const MAX_PROJECTILES: u32 = 64;
pub const MAX_DECALS: u32 = 512;
pub const MAX_TRACERS: u32 = 128;

/// Muzzle-flash FX pool depth. Not yet wired (no `@import` consumer as
/// of Phase 6) — declared up front with the rest of the FX caps so the
/// set is captured in one place and never grown piecemeal. Wire it in
/// or remove it when the muzzle-flash pass lands; until then a reader
/// should treat it as a deliberate forward-decl, not dead code.
pub const MAX_MUZZLE_FLASHES: u32 = 64;

/// Hit-spark FX: the short-lived impact flash stamped on an
/// opponent when the local player's hitscan lands on a body/head
/// capsule. Far rarer than tracers (one per *connecting* shot, not
/// one per shot) and short-lived (~100 ms), so 64 covers a full
/// burst of fast fire with margin. The ring evicts oldest-first
/// like the decal/tracer rings.
pub const MAX_HIT_SPARKS: u32 = 64;

// =============================================================================
// Rendering (Phase 6)
// =============================================================================

pub const MAX_PASSES_PER_FRAME: u32 = 32;

/// Cap on distinct resources (textures/buffers) a single frame's
/// render graph may declare. Not yet wired (no `@import` consumer as
/// of Phase 6) — `gfx/rg.zig` currently sizes its tables locally.
/// Declared up front so the render-graph caps live together; treat as
/// a forward-decl until the graph adopts it, not as dead code.
pub const MAX_RG_RESOURCES: u32 = 64;

/// Cap on render-graph passes that carry a *GPU timing slot* (perf
/// tier 1b — per-pass GPU time via `MTLCounterSampleBuffer`). v1 times
/// the four named passes (`opaque`, `peers`, `fx`, `hud`); 8 leaves
/// headroom for a Phase 6.3 shadow pass and a Phase 7 viewmodel pass
/// without another bump. Distinct from `MAX_PASSES_PER_FRAME` because
/// not every declared pass is worth a counter-sample pair: the cap
/// sizes the timestamp sample buffer and the per-pass windowed
/// aggregates in `telemetry/pass_stats.zig`, and timing every one of
/// 32 passes would quadruple the resolve cost for slots that never
/// run. Must stay `<= MAX_PASSES_PER_FRAME` (a timed pass is a pass).
/// Hitting it is a code-review event (CLAUDE rule 4).
pub const MAX_TIMED_PASSES: u32 = 8;

comptime {
    // A timed pass is a pass — the timing-slot cap can never exceed the
    // per-frame pass cap. Asserted positively (CLAUDE rule 11) so a
    // future bump that inverts the relationship lights up here.
    assert(MAX_TIMED_PASSES <= MAX_PASSES_PER_FRAME);
}

pub const MAX_DRAW_CALLS: u32 = 256;
pub const MAX_INSTANCES_PER_DRAW: u32 = 4096;
pub const MAX_VERTICES_TOTAL: u32 = 1 << 18; // 256k vertices resident
pub const MAX_INDICES_TOTAL: u32 = 1 << 19; // 512k indices
/// Collision and drawing together. The Skyline look divides surfaces finely
/// to hold baked light, so it needs far more than collision, whose smaller
/// caps also size the BVH. A carved wall counts twice, once for each.
pub const MAX_DRAW_VERTICES: u32 = 1 << 19;
pub const MAX_DRAW_INDICES: u32 = 1 << 20;

// The field lab samples one quadrant at a time, then mirrors the contour.
pub const FIELD_CELLS: u32 = 36;
pub const FIELD_MAX_QUADS: u32 = 2048;
pub const FIELD_RAY_STEPS: u32 = 128;

/// Two rings of distant towers, in the same draw as the rooftop.
pub const SKYLINE_TOWERS: u32 = 80;

/// Startup light bake (`geom/canvas.zig`). A power of two keeps the ray
/// directions evenly spread.
pub const LIGHT_RAYS: u32 = 64;
pub const LIGHT_WORKERS: u32 = 8;
pub const MAX_LIGHT_PATCHES: u32 = 8192;
/// Samples per pixel while a frame is in tile memory. They are averaged on
/// the way out, so edges are smooth and the memory traffic stays the same.
pub const EDGE_SAMPLES: u32 = 4;
/// Pixels the GPU works on at once. Tile memory is 32 KiB, and four samples of
/// colour and `surface` would fill it at the usual 32x32. This leaves room for
/// the depths that the effects read (`fx_msl`).
pub const TILE_WIDTH: u32 = 32;
pub const TILE_HEIGHT: u32 = 16;
pub const TILE_DEPTH_BYTES: u32 = TILE_WIDTH * TILE_HEIGHT * @sizeOf(f32);
/// The image that smoke is drawn into (`gfx/smoke.zig`), stretched over the
/// whole screen: a sixteenth of the pixels at 5120x2880.
pub const SMOKE_IMAGE_WIDTH: u32 = 1280;
pub const SMOKE_IMAGE_HEIGHT: u32 = 720;
/// Sun shadow map edge in texels: under 2 cm each across the 72 m roof
/// diagonal, for 32 MiB at 16 bits.
pub const SUN_MAP_SIZE: u32 = 4096;
/// The same view of only the players, drawn every frame. Coarser, because
/// what it costs is clearing and storing it; an arm is still two texels wide.
pub const FIGURE_MAP_SIZE: u32 = 2048;
/// Cells along each edge of the bit map that says where in it to look. One
/// is about half a metre, and all of them fit in 2 KiB.
pub const FIGURE_CELLS: u32 = 128;
/// Sky image edge in texels. Clouds are soft, so 1024 covers the whole
/// sphere without visible texels, for 8 MiB at 16 bits per channel.
pub const SKY_IMAGE_SIZE: u32 = 1024;

/// Things to protect that the HUD shows with a bar each.
pub const MAX_HUD_MARKS: u32 = 8;

/// Hogs on the hog field. Each takes seven hit volumes (`hunt/hog.zig`) out
/// of `MAX_HIT_CAPSULES`.
pub const MAX_HOGS: u32 = 8;
/// People on one hunt server. They all start on the stand, which has no room
/// for more.
pub const MAX_HUNTERS: u32 = 8;
/// What a game may add to every snapshot about itself (`hunt/news.zig`), and
/// about what it is played on (`hunt/terrain.zig`). There is room because a hunt
/// has only so many players (`net/net.zig`).
pub const MAX_NEWS_BYTES: u32 = 64;
pub const MAX_TERRAIN_BYTES: u32 = 448;

/// Clumps of wheat on the hog field (`hunt/hog_field.zig`), at 16 bytes and
/// 18 vertices each. A field with more would be drawn slower than all else.
pub const MAX_CROP_TUFTS: u32 = 44_000;

/// Drops of rain in the air around the eye (`hunt/rain.zig`), at three vertices
/// each. All of them are fewer triangles than a tenth of the wheat.
pub const MAX_RAIN_DROPS: u32 = 3_000;

/// Threads that play duels while scoring a map (`bench/score.zig`).
pub const SCORE_WORKERS: u32 = 8;

/// Map-bake caps. A map over any of these
/// is rejected at init, never mid-frame. 1024 brushes of the largest
/// kind (a 64-segment cylinder, 262 verts) is ~268k verts, so the vertex
/// cap above still binds first for cylinder-heavy maps; box-only maps
/// (24 verts each) stay far under it.
pub const MAX_MAP_BRUSHES: u32 = 1024;
pub const MAX_MAP_SPAWNS: u32 = 32;
/// Boxes in one gun file. A rod is four, and a round one forty. The `fix` has
/// the most, 595, and each box is 24 vertices drawn once a frame.
pub const MAX_GUN_PIECES: u32 = 640;
/// Largest gun file read. One line per box comes to about 60 KB.
pub const MAX_GUN_FILE_BYTES: u32 = 256 * 1024;
/// Largest look file read (`gfx/look.zig`). Tron is 6 KB.
pub const MAX_LOOK_FILE_BYTES: u32 = 64 * 1024;
/// The same with one layer's own shaders around it.
pub const MAX_LOOK_SOURCE_BYTES: u32 = 128 * 1024;
/// Parts of a map that change during play, such as a bridge that splits,
/// and the states each can be in. Skyline has ten.
pub const MAX_MAP_PARTS: u32 = 12;
pub const MAX_PART_STATES: u32 = 3;
/// Parts the director may change at once. More would be hard to follow.
pub const MAX_PART_CHANGES: u32 = 3;
/// Things that can be added to a map during play (`geom/addition.zig`). Each
/// slot is a piece, so it counts toward `MAX_MAP_PIECES` even while empty.
/// Boxes in one of them, and how far those may reach.
pub const MAX_ADDITIONS: u32 = 8;
pub const MAX_ADDITION_BLOCKS: u32 = 4;
pub const MAX_ADDITION_SPAN_M: f32 = 16;
pub const MAX_ADDITION_HEIGHT_M: f32 = 5;
/// Room kept for drawing each one. The largest ready-made shape takes about
/// half of it, and eight slots cost 2 MiB of vertices and lights. A box has 26 surfaces.
pub const MAX_ADDITION_VERTICES: u32 = 4096;
/// Six per cell of a grid, which has fewer cells than vertices.
pub const MAX_ADDITION_INDICES: u32 = 6 * MAX_ADDITION_VERTICES;
pub const MAX_ADDITION_PATCHES: u32 = 128;
/// Spots along each side of the floor that a search for room looks at.
pub const MAX_WISH_SPOTS: u32 = 128;
/// Spots where a trial failed, remembered for one conversation.
pub const MAX_WISH_AVOIDED: u32 = 16;
/// The pieces all parts of one map are made of, and the collision vertices
/// they may have between them. Every one is rewritten each tick of a move,
/// and each is a draw call of its own in the scene and in the sun shadows.
pub const MAX_MAP_PIECES: u32 = 32;
/// Places the architect stands someone on to see where a rising or sinking
/// piece takes them. Three parts of Skyline at once come to about 300.
pub const MAX_LIFTED: u32 = 1024;
pub const MAX_PIECE_VERTICES: u32 = 4096;
/// Carved walls (`geom/carve.zig`). The splits cap is per 0.4 m tile, so
/// only a tile that many cuts cross at once can reach it.
pub const MAX_WALL_CUTS: u32 = 16;
pub const MAX_CARVE_SPLITS: u32 = 256;
pub const MAX_CARVE_PIECES: u32 = 1 << 14;
pub const MAX_CARVE_POINTS: u32 = 1 << 16;
/// Generated maps (`frag/maps/generate.zig`): how many layouts a seed may try
/// before it counts as a fault in the generator, and what one may hold.
pub const MAX_MAP_ATTEMPTS: u32 = 16;
pub const MAX_GENERATED_BRUSHES: u32 = 384;
/// Jumps one half of a generated map is built around.
pub const MAX_MAP_LEAPS: u32 = 6;
pub const MAX_GENERATED_CUTS: u32 = 48;
/// Arrows painted up one ramp. A longer ramp spaces them out.
pub const MAX_RAMP_ARROWS: u32 = 8;
/// Named zones (`mid`, `b_ramp`, …) are the vocabulary bot orders and
/// the game master refer to; a handful per map, 64 is generous.
pub const MAX_MAP_ZONES: u32 = 64;
/// Lifts on one map (`core/updraft.zig`). Every tick checks each body
/// against all of them, so there is no tree to search.
pub const MAX_MAP_UPDRAFTS: u32 = 8;
/// Zone names are short identifiers that also go into LLM prompts, so a
/// tight cap keeps prompts small.
pub const MAX_ZONE_NAME_BYTES: u32 = 16;
/// Every map coordinate must sit inside ±this many metres. Keeps f32
/// precision at 1/4096 m quantisation (net/quantise.zig) well clear of
/// the 24-bit mantissa limit and rejects garbage coordinates early.
pub const MAX_MAP_EXTENT_M: f32 = 2048.0;

/// Threads that explore a map (`frag/ai/routes.zig`, `frag/ai/tactics.zig`).
pub const EXPLORE_WORKERS: u32 = 8;

/// Places the map explorer (`frag/ai/routes.zig`) can record, one per 0.5 m
/// cell a player can stand in. Skyline's 60 × 40 m roof is 9,600 cells of
/// floor plus its raised areas; 65,536 covers a map several times that.
/// Must be a power of two: the cell table masks with twice this.
pub const MAX_ROUTE_PLACES: u32 = 1 << 16;

/// Places one tick may look at while planning a bot's route. A long search
/// goes on in the next tick. With cold caches this many take about half a
/// millisecond, and the longest search on Skyline about ten ticks.
pub const MAX_PLAN_PLACES_PER_TICK: u32 = 800;

/// 2 × (triangle count) is a safe upper bound for a binary BVH; with
/// 512k indices that's at most ~170k tris, so ~340k nodes. Round up.
pub const MAX_BVH_NODES: u32 = 1 << 19;

/// Drawable pool depth — the single bound on how many frames the swap
/// chain can have in flight at once. Under `setDisplaySyncEnabled:YES`
/// each in-flight frame holds a drawable, so this *one* number governs
/// three coupled quantities: the swap-chain depth, the GPU per-frame
/// buffer-ring slot count
/// (`gfx/fx.zig`, `gfx/peers.zig`), and the GPU-counter region count
/// (`gfx/gpu_counters.zig`). They track it precisely because they are
/// the same quantity (CLAUDE rule 10: one source of truth, no aliases).
///
/// Why the pool tops out at 3 but starts at 2 (`DRAWABLES_START`): on a
/// 60 Hz 6K external (two-tile Thunderbolt panel, Dec 2026) native
/// fullscreen with 2 drawables paced at 38–55 fps, frames alternating
/// 16.6 and 33 ms with the CPU and GPU idle, because the display returned
/// the on-screen buffer past the next vsync. With 3 it locked 60.0 fps.
/// But on the built-in 120 Hz panel 3 drawables cost a frame: median
/// click-to-photon rose from 12 to 20.6 ms, because `nextDrawable` stops
/// blocking near scanout and input is latched a vsync earlier. So every
/// screen starts at 2, and `telemetry/drawable_pacing.zig` raises the
/// layer to 3 once if frames keep missing vsync while the CPU and GPU sit
/// idle. This cap sizes the per-frame buffer rings for the larger count.
pub const MAX_DRAWABLES: u32 = 3;

/// Drawables the layer starts with. See `MAX_DRAWABLES`.
pub const DRAWABLES_START: u32 = 2;

/// Late-return detector (`telemetry/drawable_pacing.zig`). It judges
/// windows of this many post-warmup frames: 0.25 s at 120 Hz, 0.5 s at
/// 60 Hz. Short on purpose: until the detector acts, a late-returning
/// display stutters, and a 120-frame window left the 6K visibly
/// stuttering for ~3 s at startup.
pub const PACING_WINDOW_FRAMES: u32 = 30;

/// Long frames (≥ 1.5 refresh intervals with the CPU and GPU under half
/// a frame of work) a window may hold before the layer gets its spare
/// drawable. 3 of 30 (10%): the 6K showed 30–50%, a healthy 120 Hz run
/// ~0%, and a single stall of up to three frames stays under it.
pub const PACING_LONG_FRAMES_MAX: u32 = 3;

/// Frames the CPU may have submitted to the GPU and not seen complete.
/// One: the frame loop waits for the previous frame's command buffer
/// before acquiring a drawable and latching input, so input is sampled
/// against an empty GPU queue. Our GPU frame is ~0.5 ms of an 8.33 ms
/// budget, so the wait is free; it only bites when the GPU is slow, and
/// then it trades throughput for latency, which is the trade a
/// competitive shooter wants.
pub const MAX_FRAMES_IN_FLIGHT: u32 = 1;

comptime {
    // Two is the minimum that still overlaps CPU production with GPU
    // scanout; one would serialize them and stall every frame. Asserted
    // positively (CLAUDE rule 11) so a future drop to 1 lights up here.
    assert(MAX_DRAWABLES >= 2);
    assert(DRAWABLES_START >= 2);
    assert(DRAWABLES_START < MAX_DRAWABLES);
    assert(PACING_LONG_FRAMES_MAX < PACING_WINDOW_FRAMES);
    // `gfx/frame.zig` tracks the in-flight frame as one retained command
    // buffer. Raising this cap needs a ring of them.
    assert(MAX_FRAMES_IN_FLIGHT == 1);
    assert(MAX_FRAMES_IN_FLIGHT < DRAWABLES_START);
}

// =============================================================================
// Simulation (Phase 4)
// =============================================================================

pub const SIM_HZ: u32 = 128;
pub const MAX_SUBSTEPS_PER_FRAME: u32 = 4;

// =============================================================================
// Match — frag-limit deathmatch (Milestone 1)
// =============================================================================

/// Frags required to win a round. The classic deathmatch target; the
/// match driver compares each slot's frag count against this and
/// declares the first to reach it the winner. A code-review event to
/// change (rule 4): it sets round length and therefore session pacing.
pub const MATCH_FRAG_LIMIT_DEFAULT: u16 = 30;

/// Post-victory scoreboard hold, in ticks. The winner is decided and
/// the board is frozen for this long before the next round starts.
/// 8 s @ SIM_HZ.
pub const MATCH_OVER_TICKS: u32 = SIM_HZ * 8;

/// How long a round lasts at most: ten minutes, about as long as four
/// against four need for 30 kills. Then whoever leads has won, and level
/// sides play on until one is ahead. It counts only while there is somebody
/// to fight (`sim/systems/match.zig`).
pub const MATCH_TIME_LIMIT_TICKS: u32 = 10 * 60 * SIM_HZ;

/// A level of the hunt. Four of them last from day into the night.
pub const HUNT_TIME_LIMIT_TICKS: u32 = 12 * 60 * SIM_HZ;
/// Levels in a hunt: three such days. Then it starts over.
pub const HUNT_LEVELS: u32 = 12;
/// The one after them, for hunters who have won them all: the dead come back.
pub const ZOMBIE_LEVEL: u32 = HUNT_LEVELS + 1;

/// Past pictures of the scene that a game's overlay can show, for a sight that
/// lags (`hunt/vision.zig`): the one on show, the next one or two, and the one
/// being taken.
pub const PAST_PICTURES: u32 = 4;
/// Most rows in one, about what a real thermal sensor has. At four bytes a pixel
/// and 16:9 that is 1.5 MB each.
pub const PAST_ROWS_MAX: u32 = 450;

comptime {
    // A zero frag limit would make `victorySlot` fire on tick 0 before
    // anyone has scored — the round would never be playable. Split from
    // the duration checks (rule 3) so a bad bump lights the right line.
    assert(MATCH_FRAG_LIMIT_DEFAULT > 0);
    // The over phase must have real duration; a zero-tick phase would
    // end as soon as it began and the player would never see the result.
    assert(MATCH_OVER_TICKS > 0);
    // At 0 the first kill would always win.
    assert(MATCH_TIME_LIMIT_TICKS > 0);
}

// =============================================================================
// Networking (Phase 8)
// =============================================================================

pub const NETWORK_MTU: u32 = 1500;
pub const MAX_NET_PLAYERS: u32 = 32;

/// Lag-compensation player-history depth: how many past ticks of
/// per-player pose the server retains so a hitscan can be rewound to
/// the firer's view. Consumed by `sim/player_history.zig`. 128 ticks
/// ≈ 1 second @ 128 Hz. Distinct from `SNAPSHOT_DELTA_HISTORY_SLOTS`
/// below — that ring holds whole published snapshots for delta-
/// baseline lookup; this one holds per-player poses for rewind. The
/// two are easy to conflate, so they sit side by side here.
pub const SNAPSHOT_HISTORY_TICKS: u32 = 128;

/// The furthest back a shot is checked: 195 ms. Whoever takes longer to see
/// the others must aim ahead of them. Without a cap a claimed moment could
/// reach a second back, and people would die long after reaching cover.
pub const MAX_REWIND_TICKS: u32 = SIM_HZ / 5;
/// The furthest behind the newest snapshot a client has confirmed that it
/// may claim to be looking: `PLAYBACK_DELAY_TICKS`, and room for playback
/// that fell behind in a hiccup. It holds someone with a short delay to
/// about that delay, well inside the cap above.
pub const MAX_VIEW_LAG_TICKS: u32 = 8;

comptime {
    assert(MAX_REWIND_TICKS < SNAPSHOT_HISTORY_TICKS);
    assert(MAX_VIEW_LAG_TICKS < MAX_REWIND_TICKS);
}

/// Snapshot delta-baseline ring depth: how many recently-published
/// `WorldSnapshot` copies the server retains so an acked sequence can
/// be resolved back to a baseline tick for delta encoding. Consumed
/// by `net/snapshot_history.zig`. Power-of-two for a masked wrap; 64
/// copies ≈ 500 ms at the 128 Hz send cadence — enough for any baseline
/// a peer under a 500 ms round trip would ack (a slower peer gets full
/// snapshots, bigger but correct). Costs ~4.8 MiB (64 × ~75 KiB) on the
/// server and on each client, which records decoded snapshots to
/// resolve the server's baselines.
pub const SNAPSHOT_DELTA_HISTORY_SLOTS: u32 = 64;

/// Sim ticks between snapshot sends. 1 sends every sim tick (128 Hz):
/// the freshest view of other players, at about 4 MB/s upload for 31
/// peers (one ~1 KiB delta each per send). 2 would halve that for one
/// more tick of snapshot age. The gate still drops repeats, so a
/// render-rate caller never resends a snapshot.
pub const SNAPSHOT_SEND_INTERVAL_TICKS: u32 = 1;

comptime {
    assert(SNAPSHOT_SEND_INTERVAL_TICKS >= 1);
    assert(SIM_HZ % SNAPSHOT_SEND_INTERVAL_TICKS == 0);
}

/// How far behind the newest snapshot a client shows the other players
/// (`net/playback.zig`). Two ticks, 16 ms, hide jitter of about that size
/// and single lost packets. More would hide more but age what is seen.
pub const PLAYBACK_DELAY_TICKS: u32 = 2;
/// Farther than this from where it should be, playback jumps instead of
/// catching up: a quarter second.
pub const PLAYBACK_SNAP_TICKS: u32 = 32;

comptime {
    assert(PLAYBACK_DELAY_TICKS < PLAYBACK_SNAP_TICKS);
    assert(PLAYBACK_DELAY_TICKS < MAX_VIEW_LAG_TICKS);
    // What is shown must still be in the client's history, and in the one
    // that the server rewinds.
    assert(PLAYBACK_DELAY_TICKS + PLAYBACK_SNAP_TICKS < SNAPSHOT_DELTA_HISTORY_SLOTS);
    assert(PLAYBACK_DELAY_TICKS + PLAYBACK_SNAP_TICKS < SNAPSHOT_HISTORY_TICKS);
}

/// IPv4 + UDP overhead per datagram, in bytes. Pinned for the
/// `MAX_PACKET_PAYLOAD_BYTES` derivation below: subtracting it
/// from `NETWORK_MTU` gives the application payload budget per
/// datagram. A future IPv6 port would re-pin this to 48 (40 IPv6
/// header + 8 UDP) and the budget would shrink by 20 bytes.
pub const IP_UDP_HEADER_BYTES: u32 = 28; // IPv4 (20) + UDP (8)

/// Maximum bytes of application payload (header + body) we ever
/// put into a single UDP datagram. `1500 - 28 = 1472` is the
/// strict Ethernet-MTU answer; we round down to 1400 to leave
/// headroom for VPN / PPPoE / IPsec tunnels that shave off a few
/// dozen bytes. LAN deathmatch won't see any
/// of those tunnels, but the discipline is correct.
pub const MAX_PACKET_BYTES: u32 = 1400;

/// Maximum bytes of *body* payload after the 24-byte packet header.
/// Sized so `serializeHeader` can assert `body.len <=
/// MAX_PACKET_PAYLOAD_BYTES` and `MAX_PACKET_PAYLOAD_BYTES +
/// HEADER_BYTES <= MAX_PACKET_BYTES` simultaneously. Phase 8.2's
/// snapshot delta encoder caps every per-tick blob at this size.
///
/// The `24` here is the *in-payload* wire packet header
/// (`net/packet.zig`'s `HEADER_BYTES = @sizeOf(Header) = 24`), NOT the
/// `IP_UDP_HEADER_BYTES` (28) above — those two "header" sizes are
/// unrelated and easy to conflate. We can't reference `HEADER_BYTES`
/// directly without inverting the layer DAG (`net/packet.zig` imports
/// this file), so the literal is mirrored here and the comptime assert
/// in `net/packet.zig` keeps the two in lock-step.
pub const MAX_PACKET_PAYLOAD_BYTES: u32 = MAX_PACKET_BYTES - 24;

comptime {
    // Body cap + header cap must fit in our wire-MTU cap, with no
    // gap. CLAUDE rule 11: positive invariant.
    assert(MAX_PACKET_PAYLOAD_BYTES + 24 == MAX_PACKET_BYTES);
    // The wire-MTU cap must fit inside the network MTU minus IP+UDP
    // overhead, with the chosen safety margin (>= 0). Asserted
    // positively so a future MTU bump that breaks the inequality
    // lights up at compile time.
    assert(MAX_PACKET_BYTES + IP_UDP_HEADER_BYTES <= NETWORK_MTU);
}

/// Maximum number of concurrent peer connections one socket can
/// service. For the v1 server: one connection per connected
/// client (= `MAX_NET_PLAYERS`). For the v1 client: exactly one
/// (the connection to the server). Sized to the server's worst
/// case so a client uses the same connection-table type without
/// branching on role.
pub const MAX_NET_CONNECTIONS: u32 = MAX_NET_PLAYERS;

/// Hits and throws a server remembers for one client until it confirms
/// them (`net/hit_feed.zig`). A round trip of 100 ms holds two bursts from
/// each of four attackers, 24 hits, and a grenade from everybody else in a
/// full match, 31. Past the cap the oldest are given up.
pub const HITS_PENDING_MAX: u32 = 64;

/// Datagrams the deterministic simulated network (`net/sim_network.zig`)
/// can hold in flight across all endpoints. Sketch: 32 peers each send
/// ~2 packets a tick; at the 250 ms worst simulated latency (32 ticks)
/// that is ~2048 in flight, doubled for duplication. A full queue
/// refuses the send with `WouldBlock`, as a full kernel buffer does.
/// 4096 × ~1.4 KiB ≈ 5.8 MiB, heap-allocated once per simulation.
pub const SIM_NETWORK_MAX_DATAGRAMS: u32 = 4096;

/// Endpoints one simulated network can bind: a server plus every peer.
pub const SIM_NETWORK_MAX_ENDPOINTS: u32 = MAX_NET_PLAYERS + 1;

/// Per-peer ring capacity for server-side input commands
/// (`net/input_ring.zig`, Phase 8 Pass 8.7.1). Sized in ticks
/// at `SIM_HZ = 128` so the ring buffers ~500 ms of inputs:
/// generous enough that a client predicting ahead by a typical
/// internet RTT (50–100 ms = 6–13 ticks) plus jitter and out-
/// of-order delivery still fits, tight enough that the total
/// memory across `MAX_NET_CONNECTIONS` peers stays in the
/// 80–100 KiB range (heap-allocated; CLAUDE rule 14).
///
/// Power-of-two so the ring's `tick & MASK` indexing is a
/// single AND, not a modulo. The mask invariant is asserted at
/// `input_ring.zig`'s comptime block.
///
/// Hitting this cap on the server means a client is `> 500 ms`
/// ahead of server time — which is unrecoverable for a 64 Hz
/// authoritative sim anyway. The drop counter
/// (`InputRing.dropped_stale_total`) makes the symptom
/// attributable in the `[net]` diagnostic line.
pub const INPUT_RING_TICKS_PER_PEER: u32 = 64;

/// Client input timing (`net/client.zig`). The server simulates tick T
/// with the input labelled T, so a client must run far enough ahead
/// that input T has arrived before the server reaches T. Slack is how
/// many ticks early the newest input sat in the server's ring when it
/// published a snapshot; the client holds the window minimum at the
/// target by running one extra tick or stalling one.
/// Two ticks absorbs the poll granularity plus a little jitter;
/// the window minimum absorbs the rest of the jitter.
pub const INPUT_SLACK_TARGET_TICKS: i32 = 2;
/// Slack above target + this counts as too far ahead. Without the band
/// the client would trim its lead on every window.
pub const INPUT_SLACK_HYSTERESIS_TICKS: i32 = 2;
/// Snapshots per measurement window: half a second at the 128 Hz send
/// cadence, longer than the worst round trip the VOPR plays, so a
/// correction lands inside the window it was measured in.
pub const INPUT_SLACK_WINDOW_SAMPLES: u32 = 64;
/// Snapshots to ignore after a correction: those already in flight,
/// which still measure the old lead. A quarter second at 128 Hz covers
/// round trips up to 250 ms (the VOPR plays up to ~200 ms). Skipping a
/// whole window instead made each correction cost a second.
pub const INPUT_SLACK_SKIP_SAMPLES: u32 = 32;
/// Slack this far below target renumbers the client's tick in one jump
/// rather than catching up a tick at a time. The first sample after
/// connecting is always this far off: the client counts from 0 while
/// the server has been running.
pub const INPUT_SLACK_JUMP_TICKS: i32 = 8;
/// Outgoing input sequences the client remembers, to map the server's
/// ack back to the input tick it carried. A power of two for masking.
pub const INPUT_SEND_LOG_ENTRIES: u32 = 64;
/// Inputs the client sends per step: one per tick a frame simulated,
/// plus one so a single extra correction tick is not lost.
pub const MAX_INPUT_SENDS_PER_STEP: u32 = MAX_SUBSTEPS_PER_FRAME + 1;

comptime {
    assert(INPUT_SLACK_TARGET_TICKS > 0);
    assert(INPUT_SLACK_JUMP_TICKS > INPUT_SLACK_HYSTERESIS_TICKS);
    assert(INPUT_SLACK_SKIP_SAMPLES <= INPUT_SLACK_WINDOW_SAMPLES);
    assert((INPUT_SEND_LOG_ENTRIES & (INPUT_SEND_LOG_ENTRIES - 1)) == 0);
    assert(MAX_INPUT_SENDS_PER_STEP < INPUT_SEND_LOG_ENTRIES);
}

comptime {
    assert(INPUT_RING_TICKS_PER_PEER > 0);
    // Power-of-two: enables `index & mask` wrap in `input_ring.zig`.
    // Split from the >0 check (CLAUDE rule 3) so a future bump to
    // 0 lights up the right assertion.
    assert((INPUT_RING_TICKS_PER_PEER & (INPUT_RING_TICKS_PER_PEER - 1)) == 0);
}

/// Per-connection baseline ring capacity (`net/baseline_ring.zig`):
/// how many (outgoing sequence → snapshot tick) pairs the server
/// retains per connection so a peer's ack can be resolved back to the
/// baseline tick the delta encoder should diff against. 64 pairs ≈
/// half a second of sends at the 128 Hz snapshot cadence.
///
/// Coincidentally equal to `INPUT_RING_TICKS_PER_PEER` (also 64) but a
/// distinct concept — that ring is keyed by *input tick*, this one by
/// *outgoing sequence*. Kept separate so a change to one can't
/// silently move the other. Power-of-two for the `index & MASK` wrap.
pub const BASELINE_RING_SLOTS: u32 = 64;

comptime {
    assert(BASELINE_RING_SLOTS > 0);
    // Power-of-two: enables `index & mask` wrap in `baseline_ring.zig`.
    // Split from the >0 check (CLAUDE rule 3) so a future bump to 0
    // lights up the right assertion.
    assert((BASELINE_RING_SLOTS & (BASELINE_RING_SLOTS - 1)) == 0);
}

// =============================================================================
// Audio (Phase 7)
// =============================================================================

pub const AUDIO_SAMPLE_RATE: u32 = 48000;
// Hard cap on the per-callback frame count. The OS picks the
// actual buffer size based on the output device (DefaultOutput
// commonly uses 512 frames ≈ 10.7 ms @ 48 kHz; some HAL devices
// go up to 1024). We sized the cap to 4096 — 4× the largest
// real-world default — to keep the mixer's per-call assertion
// meaningful while never tripping on legitimate OS choices.
// `MaximumFramesPerSlice` is meant for upstream AUs in a graph;
// it does not constrain the OS-driven output AU's pull size,
// so we cannot pin this to a smaller number.
pub const AUDIO_BUFFER_FRAMES: u32 = 4096;
pub const MAX_SOUND_VOICES: u32 = 64;

/// Per-tick cap on how many audio events a single sim tick may emit
/// (read by `weapons.update`'s output buffer + the snapshot writer's
/// assertion). One v1 weapon emits at most 2 events (fire + impact);
/// 32 players firing on the same tick = 64. The cap is sized at 256
/// to leave headroom for future per-tick effects (footsteps, item
/// pickups) without another bump. Hitting it is a code-review event.
pub const MAX_AUDIO_EVENTS_PER_TICK: u32 = 256;

/// Capacity of the lock-free SPSC ring that decouples sim audio
/// emission from the CoreAudio render callback (`audio/event_ring.zig`).
/// Power-of-two so the consumer can wrap with `& MASK`.
///
/// Sizing rationale (CLAUDE rule 7, back-of-envelope):
///   * Sim emits at most `MAX_AUDIO_EVENTS_PER_TICK` events per tick.
///   * Sim runs up to `MAX_SUBSTEPS_PER_FRAME = 4` ticks per frame.
///   * Audio polls every `AUDIO_BUFFER_FRAMES / AUDIO_SAMPLE_RATE`
///     seconds (typically 5–10 ms; up to ~20 ms on USB devices).
///   * Worst case backlog before the audio thread drains:
///     `4 ticks * 64 events ≈ 256 events`. 1024 is 4× headroom for
///     a stalled audio thread (system stress, GC pause in another
///     process competing for the P-cores).
///   * Memory cost: 1024 * @sizeOf(AudioEvent) = 1024 * 12 = 12 KiB.
///
/// Why not smaller: we *want* the ring to absorb a hiccup without
/// dropping events. Why not larger: the ring lives on the same
/// cache lines as sim's hot audio-emit path; oversizing wastes
/// cache. The `events_dropped_total` diagnostic on the producer
/// side will catch a bump-needed regression.
pub const AUDIO_EVENT_RING_CAPACITY: u32 = 1024;

comptime {
    assert(AUDIO_EVENT_RING_CAPACITY > 0);
    // Power-of-two: enables `index & mask` wrap in `event_ring.zig`.
    // Split from the >0 check (CLAUDE rule 3) so a future bump to 0
    // lights up the right assertion.
    assert((AUDIO_EVENT_RING_CAPACITY & (AUDIO_EVENT_RING_CAPACITY - 1)) == 0);
    // Ring must be sized to absorb at least one full sim frame's
    // worst-case burst. Asserted positively (CLAUDE rule 11).
    assert(AUDIO_EVENT_RING_CAPACITY >= MAX_AUDIO_EVENTS_PER_TICK * MAX_SUBSTEPS_PER_FRAME);
}

/// Hard cap on the sample count of any single comptime-baked sound.
/// At 48 kHz this is 2 s of mono audio, ~96 KiB in `.rodata` per sound
/// — generous for the v1 short-cue palette (gun fire, impact). Bumping
/// this is a code-review event because every entry in `audio/sounds.zig`
/// inflates the binary's `.rodata` by `4 * duration_samples` bytes.
pub const MAX_SOUND_DURATION_SAMPLES: u32 = 96000;

/// Number of slots in the comptime sound table (`audio/sounds.zig`).
/// Index 0 is reserved for silence so a stray `sound_id = 0` event is a
/// no-op rather than a buffer-OOB read; indices 1..N hold the palette
/// (`SOUND_ID_FIRE`, `SOUND_ID_IMPACT`, …). Every slot is in use.
pub const MAX_SOUND_IDS: u32 = 25;

// =============================================================================
// Window / platform (Phase 1)
// =============================================================================

/// Phase 1 ships with a single window. Single-window assumption is
/// invariant for v1 — do not parameterise it without a design discussion.
pub const MAX_WINDOWS: u32 = 1;

/// Upper bound (bytes) on the application name spliced into the
/// "Quit <app_name>" menu item. `cocoa.installMinimalMainMenu` builds that
/// title in a fixed stack buffer (rule 2: no post-init allocation), so the
/// name must fit; an over-long name trips an assertion rather than
/// truncating silently. 64 bytes is ample for any product name we ship.
pub const MAX_APP_NAME_BYTES: u32 = 64;

/// Cap on how many ObjC selectors we cache (rule 4: cap everything,
/// even debug-only structures). 256 covers Cocoa + Metal + IOHID with
/// room to spare.
pub const MAX_CACHED_SELECTORS: u32 = 256;

/// Cap on how many ObjC classes we cache. 64 is generous for our use.
pub const MAX_CACHED_CLASSES: u32 = 64;

/// perf lever 3 — compositor-frame removal. When `true`, the engine
/// enters native fullscreen (`-toggleFullScreen:`) once `[NSApp run]` is
/// pumping (from the first display-link tick, never mid-`initInPlace`).
/// A windowed `CAMetalLayer`
/// is composited by the WindowServer (+1 vsync, which `presentedTime`
/// reflects); fullscreen direct-to-display scanout removes that frame
/// (~25 → ~16.7 ms at 120 Hz, the Target tier).
///
/// Verified on device: a `[gfx] resize` to the
/// panel's native pixels appears and continuous-aim click-to-photon
/// dropped ~one frame to median ~19.7 ms / worst ~24.4 ms (windowed was
/// ~24.8 ms), so `latency_bench.COMPOSITOR_FRAMES` is now 0 — a value
/// that only holds while this stays `true`. Remains a compile-time A/B
/// knob: flip it `false` to fall back to windowed pacing (the first,
/// naive attempt that fired the toggle mid-`initInPlace` regressed to
/// ~500 ms; this path fires it from the first display-link tick instead).
pub const FULLSCREEN_ON_LAUNCH: bool = true;

/// Default window size on launch (logical points, not pixels). Phase 1
/// shipped a 1280×720 window; we now ship 2560×1440 (QHD) so the
/// default fills more of a typical 14"/16" MacBook display. On Retina
/// the Metal drawable ends up at this × `backingScaleFactor` pixels,
/// e.g. 5120×2880 on a 2× panel — `metal.zig` calls `setDrawableSize:`
/// with the scaled value and the depth texture follows.
///
/// The renderer treats the drawable size as the source of truth so
/// resize works without code changes here. The HUD layout (`gfx/hud.zig`)
/// is anchored to the top-left and scales to any resolution.
pub const DEFAULT_WINDOW_WIDTH: u32 = 2560;
pub const DEFAULT_WINDOW_HEIGHT: u32 = 1440;
/// The most screens to look through for `--screen`.
pub const MAX_SCREENS: u32 = 16;
/// Frames per refresh without display sync, evenly spaced. Drawing flat out
/// used up both drawables and then waited up to 9 ms for the screen to return
/// one: the built-in 120 Hz panel showed 300 fps with gaps of 12 ms. At two
/// per refresh the worst gap was 9 ms, and the input was as fresh.
pub const FRAMES_PER_REFRESH: u32 = 2;

/// Capacity of the SPSC `EventRing` between AppKit's native event
/// dispatch (producer, thread 0) and the per-vsync engine drain
/// (consumer, thread 0). Bounds how far the consumer can fall behind
/// the producer: AppKit may dispatch many events into the ring before
/// the `CADisplayLink` `step:` callback drains it once per frame
/// (perf lever 2). Must be a power of two — `EventRing` uses
/// `& mask` for the wrap, so the assertions below are load-bearing,
/// not cosmetic. 1024 is a generous DoS-style cap: real input rarely
/// exceeds a couple dozen events per frame, so a producer that fills
/// this trips the drain's assertion instead of stalling forever.
pub const INPUT_RING_CAPACITY: u32 = 1024;

comptime {
    assert(INPUT_RING_CAPACITY > 0);
    // Power-of-two: enables `index & mask` wrap in `EventRing`. Split
    // from the >0 check (CLAUDE rule 3) so a future bump to 0 lights
    // up the right assertion.
    assert((INPUT_RING_CAPACITY & (INPUT_RING_CAPACITY - 1)) == 0);
}

/// Fingers followed at once on a phone. An iPhone reports five and an iPad
/// ten; two thumbs and a stray palm fit easily.
pub const MAX_TOUCHES: u32 = 10;

/// Games shown that other people near have started. More would not fit on an
/// iPhone's screen.
pub const MAX_NEARBY_GAMES: u32 = 4;
/// What the system may say about them at one look. The rest waits for the next.
pub const MAX_NEARBY_ANSWERS: u32 = 16;
/// Longest host name in DNS, written with escapes.
pub const MAX_HOST_NAME_BYTES: u32 = 1008;

/// Samples of an iPhone's motion sensors that wait for the next frame. They
/// come 100 times a second, so this is more than half a second of them.
pub const MAX_MOTION_SAMPLES: u32 = 64;

comptime {
    // The counts wrap around, which only works out for a power of two.
    assert(@popCount(MAX_MOTION_SAMPLES) == 1);
}

/// How much larger the HUD is than its share of a desktop screen. An iPhone
/// is about as many pixels high, but only 6 cm.
pub const HUD_SCALE: f32 = if (@import("builtin").target.os.tag == .ios) 1.5 else 1;

/// Most the mouse may turn the view in one tick, in points per axis. Yaw
/// wraps by one turn at most, so a tick must never turn further than that:
/// 2048 points is 0.8 of a turn, far beyond any hand. `takeFrame` holds the
/// local mouse to it and the server refuses packets beyond it.
pub const MAX_LOOK_POINTS_PER_TICK: f32 = 2048;

/// Hard cap on the late-latch event pump (lever 5b).
/// After acquiring the drawable, `runOneFrame` bounded-pumps already-
/// queued `NSEvent`s so the input drain sees the freshest hardware
/// input the moment before sim runs — the just-in-time slot that shaves
/// the model's `input_wait` term. The cap is the CLAUDE rule 4 loop
/// bound: the pump dequeues with a `distantPast` deadline (never blocks),
/// so it stops the instant the queue drains or this many events have been
/// dispatched, whichever comes first. 64 is comfortably above realistic
/// per-frame input (a 1 kHz mouse yields ~8 moves per 8.33 ms frame, plus
/// a click or two); a frame that hits the cap leaves the rest queued for
/// the next drain rather than unbounding the pump. Set to 0 to skip the
/// pump entirely — the A/B escape hatch that reverts to pre-5b draining.
pub const MAX_LATE_LATCH_EVENTS: u32 = 64;

comptime {
    // The pump bound must not exceed the ring it feeds: a single frame
    // can never dispatch more events than the ring can hold without the
    // `EventRing` drop path engaging, so bounding the pump at or below
    // capacity keeps the late-latch path inside the ring's contract.
    assert(MAX_LATE_LATCH_EVENTS <= INPUT_RING_CAPACITY);
}

// =============================================================================
// Bots, their director and its adviser
// =============================================================================

/// Named ways across a map that bots tell apart. Skyline has five.
pub const MAX_LANES: u32 = 8;

/// Places in one `--drill` path.
pub const MAX_DRILL_LEGS: u32 = 16;

/// Starting spots per side. A bigger team shares them.
pub const MAX_TEAM_SPOTS: u32 = 16;

/// How many more players than the other a side may have after somebody chose
/// it. One would mean that nobody could ever leave even sides.
pub const MAX_TEAM_LEAD: u32 = 2;

/// What goes to the language model and comes back. A question too long to
/// fit is not asked, and a reply too long to fit is refused.
pub const MAX_ADVISER_QUESTION_BYTES: u32 = 4096;
/// A whole conversation about one change to the map, and its most turns.
pub const MAX_ADVISER_TALK_BYTES: u32 = 10 * 1024;
pub const MAX_ADVISER_TURNS: u32 = 12;
pub const MAX_ADVISER_REQUEST_BYTES: u32 = 16 * 1024;
pub const MAX_ADVISER_REPLY_BYTES: u32 = 32 * 1024;
/// A lane, or a part of the map and its state joined by a sign.
pub const MAX_ADVISER_NAME_BYTES: u32 = 2 * MAX_ZONE_NAME_BYTES + 1;
pub const MAX_ADVISER_REASON_BYTES: u32 = 160;
/// The thoughts, and then an order of about 60 tokens.
pub const MAX_ADVISER_TOKENS: u32 = 600;
/// One tool call, and a sentence or two before it.
pub const MAX_ADVISER_CALL_TOKENS: u32 = 400;

comptime {
    // The question travels inside the request, next to the instructions.
    assert(MAX_ADVISER_QUESTION_BYTES < MAX_ADVISER_TALK_BYTES);
    assert(MAX_ADVISER_TALK_BYTES < MAX_ADVISER_REQUEST_BYTES);
}
