//! Per-pass GPU timing — drives an `MTLCounterSampleBuffer` with
//! stage-boundary timestamps so each render-graph pass gets its own
//! GPU duration. perf tier 1b, the per-pass follow-up to Tier 1a's
//! whole-frame timer (`gpu_timer.zig`).
//!
//! How a pass is timed (stage-boundary sampling)
//! ---------------------------------------------
//! Apple Silicon render encoders sample counters at **stage
//! boundaries**, not draw boundaries — you don't call
//! `sampleCountersInBuffer:` on the encoder, you decorate the *render
//! pass descriptor*. Each pass writes two timestamps into a shared
//! `MTLCounterSampleBuffer`: one at the **start of the vertex stage**
//! and one at the **end of the fragment stage**. Their difference is
//! the pass's GPU span. `configureDescriptor` sets those two sample
//! indices on `MTLRenderPassSampleBufferAttachmentDescriptor 0`; the
//! two interior boundaries are left at `MTLCounterDontSample`.
//!
//! Why this can be a graceful no-op
//! --------------------------------
//! Not every GPU family or driver advertises stage-boundary counter
//! sampling, and `newCounterSampleBufferWithDescriptor:error:` can
//! fail. This is a known open question, so the module
//! is **capability-gated**: `init` checks `supportsCounterSampling:`
//! and the presence of the `timestamp` counter set, and if either is
//! missing (or buffer creation fails) `enabled` stays false and every
//! entry point becomes a no-op. The whole-frame Tier 1a timer keeps
//! working regardless — per-pass is strictly additive.
//!
//! GPU ticks → nanoseconds (self-calibrating)
//! ------------------------------------------
//! Resolved timestamps are in the GPU's own time base, and converting
//! an absolute tick to wall-clock ns needs a `sampleTimestamps:` CPU/GPU
//! correlation that is itself approximate. We sidestep that: the
//! completion handler reads the command buffer's `GPUEndTime -
//! GPUStartTime` (the *same* trusted number Tier 1a reports, in real
//! seconds) and distributes it across passes **in proportion to their
//! tick spans**. So per-pass ns are normalized to sum to the measured
//! whole-frame GPU time — gaps between passes are attributed
//! proportionally. This is exact in aggregate and proportionally
//! accurate per pass, which is exactly the Tier 1b deliverable ("GPU
//! 1.2 ms = opaque 0.3 + fx 0.8 + hud 0.1"). It needs no absolute
//! tick→ns constant, so it can't drift if the GPU's timer period
//! changes across Apple GPU generations. A future refinement could use
//! `sampleTimestamps:` for absolute values; the ratio approach is the
//! robust v1.
//!
//! Threading + the per-region block trick
//! ---------------------------------------
//! Like `gpu_timer.zig`, the resolve runs in a `addCompletedHandler:`
//! block on a **Metal-owned thread**, and we hand-build a *global*
//! block (zero allocation, CLAUDE rule 2 — see `gpu_timer.zig` for the
//! Block ABI rationale). The twist: the handler must know *which
//! frame's* samples to resolve. A global block can't capture per-frame
//! state — so we keep one global block **per in-flight region** and
//! bake the region index into a trailing field of each block literal.
//! The block pointer is passed to `invoke`, so the handler reads its
//! own region back out. The main thread publishes that region's pass
//! count/ids with a `release` store the handler reads with `acquire`.
//! Region reuse is spaced `REGIONS` frames apart (= `MAX_DRAWABLES + 1`),
//! one full frame beyond the deepest possible in-flight depth, so a
//! region's metadata is never overwritten while its handler is still
//! reading it.

const std = @import("std");
const assert = std.debug.assert;
const log = @import("../core/log.zig");

const limits = @import("../limits.zig");
const metal_api = @import("../platform/metal_api.zig");
const objc = @import("../platform/objc.zig");
const pass_stats = @import("../telemetry/pass_stats.zig");

// =============================================================================
// Layout constants
// =============================================================================

/// Two timestamps per timed pass: start-of-vertex and end-of-fragment.
const SAMPLES_PER_PASS: u32 = 2;

/// Sample-buffer slots reserved for one frame's worth of timed passes.
const SAMPLES_PER_REGION: u32 = limits.MAX_TIMED_PASSES * SAMPLES_PER_PASS;

/// Number of independent sample regions cycled across frames. Sized one
/// past the maximum number of frames the swap chain can have in flight
/// (`MAX_DRAWABLES`), so the region a frame writes is
/// never the region an older frame's still-running completion handler
/// is reading. The +1 is the safety margin that lets the metadata
/// publish be a plain `release`/`acquire` rather than a generation
/// fence (CLAUDE rule 7: spend a few KiB to remove a race).
const REGIONS: u32 = limits.MAX_DRAWABLES + 1;

/// Total timestamps the shared sample buffer holds.
const TOTAL_SAMPLES: u32 = REGIONS * SAMPLES_PER_REGION;

comptime {
    // Region cursor wraps with `%`, not `& mask`, so REGIONS need not be
    // a power of two — but it must be at least two distinct regions or
    // the ring degenerates to clobbering itself. Asserted positively
    // (CLAUDE rule 11).
    assert(REGIONS >= 2);
    assert(SAMPLES_PER_PASS == 2);
    assert(TOTAL_SAMPLES == REGIONS * SAMPLES_PER_REGION);
}

// =============================================================================
// Objective-C Block ABI (clang libclosure) — see gpu_timer.zig header
// =============================================================================

const BLOCK_IS_GLOBAL: c_int = 1 << 28;

extern var _NSConcreteGlobalBlock: anyopaque;

const BlockDescriptor = extern struct {
    reserved: c_ulong,
    size: c_ulong,
};

/// Global block literal extended with a trailing `region` field. The
/// runtime reads only `isa`/`flags`/`invoke`/`descriptor` at their
/// fixed ABI offsets and never copies a global block, so appending our
/// own field after `descriptor` is safe — and it's the capture-free way
/// for `invoke` to learn which region it owns (the block pointer is
/// `invoke`'s first argument). `descriptor.size` must cover the whole
/// literal including `region`.
const BlockLayout = extern struct {
    isa: ?*anyopaque,
    flags: c_int,
    reserved: c_int,
    invoke: *const fn (?*anyopaque, objc.Id) callconv(.c) void,
    descriptor: *const BlockDescriptor,
    region: u32,
};

// =============================================================================
// Per-region metadata (main thread writes, completion handler reads)
// =============================================================================

const RegionMeta = struct {
    /// Pass count published for the frame using this region. Written by
    /// the main thread in `attach` with `.release`; read by the handler
    /// with `.acquire`. This is the single publish point that makes the
    /// `pass_ids` writes visible off-thread. 0 means "no timed passes"
    /// (handler no-ops).
    pass_count: std.atomic.Value(u32),

    /// `pass_ids[ordinal]` is the `pass_stats` id for the ordinal-th
    /// timed pass of the frame. Written by the main thread during
    /// `configureDescriptor`, published via the `pass_count` release.
    pass_ids: [limits.MAX_TIMED_PASSES]u32,

    /// Running count while the main thread configures this frame's
    /// passes. Main-thread-only (never read off-thread), promoted into
    /// `pass_count` at `attach`. Separate from `pass_count` so a
    /// half-configured frame can't be observed by a handler.
    count_staging: u32,
};

// =============================================================================
// Module state (single renderer — MAX_WINDOWS == 1)
// =============================================================================

/// False until `init` confirms stage-boundary sampling + a timestamp
/// counter set + a successfully created sample buffer. Every public
/// entry point short-circuits on this, so an unsupported GPU silently
/// runs without per-pass timing (Tier 1a still works).
var enabled: bool = false;

/// The shared `MTLCounterSampleBuffer` (timestamp counter set, shared
/// storage). Holds `TOTAL_SAMPLES` timestamps. Read off-thread by the
/// completion handler via `resolveCounterRange:`.
var sample_buffer: objc.Id = null;

/// Consumer ring. Written on the main thread by `bindStats`/`unbind`,
/// read on the Metal completion thread by `onCountersCompleted`.
/// Atomic so the cross-thread handoff is race-free and so `unbind`
/// during teardown is observed promptly (handler then no-ops).
var stats_ring: std.atomic.Value(?*pass_stats.PassStats) = .init(null);

/// Region the *current* frame is using. Advanced by `beginFrame`,
/// read by `configureDescriptor` + `attach`. Main-thread-only.
/// Initialised so the first `beginFrame` yields region 0.
var region_cursor: u32 = REGIONS - 1;

var region_meta: [REGIONS]RegionMeta = undefined;

/// Selectors resolved once on the main thread in `init` and read
/// read-only by the completion handler — it must never call `objc.sel`
/// (that cache is not thread-safe; see `gpu_timer.zig`).
var sel_gpu_start: objc.Sel = null;
var sel_gpu_end: objc.Sel = null;
var sel_resolve: objc.Sel = null;
var sel_bytes: objc.Sel = null;
var sel_length: objc.Sel = null;
var sel_add_completed: objc.Sel = null;

var descriptor: BlockDescriptor = .{ .reserved = 0, .size = @sizeOf(BlockLayout) };

/// One global block per region. `isa` and `region` are filled in by
/// `init` (the `isa` address is a load-time relocation).
var blocks: [REGIONS]BlockLayout = undefined;

// =============================================================================
// Pure helpers (testable without a GPU — CLAUDE rule 20)
// =============================================================================

/// Advance the region cursor with wraparound. Pure so the wrap is
/// unit-tested without a live frame.
fn nextRegion(cur: u32) u32 {
    assert(cur < REGIONS);
    const next = (cur + 1) % REGIONS;
    assert(next < REGIONS);
    return next;
}

/// First sample-buffer index for the ordinal-th timed pass in `region`.
/// The pass's start-of-vertex timestamp lands here; end-of-fragment at
/// `+ 1`.
fn regionSampleBase(region: u32, ordinal: u32) u32 {
    assert(region < REGIONS);
    assert(ordinal < limits.MAX_TIMED_PASSES);
    const base = region * SAMPLES_PER_REGION + ordinal * SAMPLES_PER_PASS;
    assert(base + 1 < TOTAL_SAMPLES);
    return base;
}

/// True when a (start, end) timestamp pair is a usable span: neither is
/// the GPU error sentinel and the end strictly follows the start. CLAUDE
/// rule 11 — the invalid space (unwritten stage, clock skew) is rejected
/// rather than fed into the ring as a saturating-underflow span.
fn validSpan(ts_start: u64, ts_end: u64) bool {
    if (ts_start == metal_api.MTL_COUNTER_ERROR_VALUE) return false;
    if (ts_end == metal_api.MTL_COUNTER_ERROR_VALUE) return false;
    return ts_end > ts_start;
}

/// Distribute `total_ns` across one pass in proportion to its tick
/// span. `span_ticks <= total_ticks` (the pass is part of the frame);
/// `total_ticks > 0` (caller drops the frame otherwise). Returns the
/// pass's share in nanoseconds. See the file header for why this
/// proportional split is the chosen ticks→ns conversion.
fn normalizedNs(total_ns: u64, total_ticks: u64, span_ticks: u64) u64 {
    assert(total_ticks > 0);
    assert(span_ticks <= total_ticks);
    const ratio: f64 = @as(f64, @floatFromInt(span_ticks)) / @as(f64, @floatFromInt(total_ticks));
    const ns: f64 = @as(f64, @floatFromInt(total_ns)) * ratio;
    return @intFromFloat(ns);
}

// =============================================================================
// API (main thread)
// =============================================================================

/// Probe the device for stage-boundary timestamp sampling and, if
/// supported, create the shared sample buffer + global blocks. Call
/// once at engine init on the main thread, after `objc` is usable.
/// Leaves `enabled` false (every hook a no-op) when unsupported.
///
/// `noinline` per CLAUDE rule 14 — touches a pile of selectors and
/// intermediate ObjC handles we don't want bloating the caller's frame.
pub noinline fn init(metal_device: objc.Id) void {
    assert(metal_device != null);

    // Resolve every selector here, on the main thread — the off-thread
    // handler reads only the cached `Sel` globals (CLAUDE rule, see
    // header). Off-thread set first so a half-init can't leave the
    // handler with a partial selector set.
    sel_gpu_start = objc.sel("GPUStartTime");
    sel_gpu_end = objc.sel("GPUEndTime");
    sel_resolve = objc.sel("resolveCounterRange:");
    sel_bytes = objc.sel("bytes");
    sel_length = objc.sel("length");
    sel_add_completed = objc.sel("addCompletedHandler:");

    if (!deviceSupportsStageBoundary(metal_device)) {
        log.note("[gfx.gpu_counters] stage-boundary counter sampling unsupported — per-pass GPU timing disabled\n", .{});
        return;
    }

    const timestamp_set = findTimestampCounterSet(metal_device) orelse {
        log.note("[gfx.gpu_counters] no 'timestamp' counter set — per-pass GPU timing disabled\n", .{});
        return;
    };

    sample_buffer = createSampleBuffer(metal_device, timestamp_set) orelse {
        // createSampleBuffer logged the NSError already.
        return;
    };

    // Wire up the per-region global blocks. The class pointer is a
    // load-time symbol address, so it can't be a comptime initialiser.
    var i: u32 = 0;
    while (i < REGIONS) : (i += 1) {
        blocks[i] = .{
            .isa = @ptrCast(&_NSConcreteGlobalBlock),
            .flags = BLOCK_IS_GLOBAL,
            .reserved = 0,
            .invoke = onCountersCompleted,
            .descriptor = &descriptor,
            .region = i,
        };
        region_meta[i].pass_count = .init(0);
        region_meta[i].count_staging = 0;
    }
    region_cursor = REGIONS - 1;

    enabled = true;
}

/// Wire the resolver to a `PassStats` ring. Call once at engine init,
/// on the main thread, after `init`. Safe to call even when disabled
/// (the handler that would read it never fires).
pub fn bindStats(stats: *pass_stats.PassStats) void {
    stats_ring.store(stats, .release);
}

/// Detach the resolver. Call during teardown *before* the `PassStats`
/// ring's backing memory goes away, so an in-flight completion handler
/// reads null and no-ops instead of touching freed memory. Mirrors
/// `gpu_timer.unbind`.
pub fn unbind() void {
    stats_ring.store(null, .release);
}

/// Begin a frame's per-pass timing: advance to the next region and
/// reset its staged pass count. Call once per frame in `encodeAndPresent`
/// after `rg.reset`, before any pass is configured. No-op when disabled.
pub fn beginFrame() void {
    if (!enabled) return;
    region_cursor = nextRegion(region_cursor);
    region_meta[region_cursor].count_staging = 0;
}

/// Decorate a render-pass descriptor so the GPU writes this pass's
/// start-of-vertex and end-of-fragment timestamps into the shared
/// sample buffer. Called from `rg.executeRun` for every encoder whose
/// first pass carries a `timing_id`. No-op when disabled.
///
/// `pass_id` is the `pass_stats` id (`PASS_OPAQUE` …) echoed back with
/// the resolved sample so the consumer folds it into the right window.
pub fn configureDescriptor(render_pass_descriptor: objc.Id, pass_id: u32) void {
    if (!enabled) return;
    assert(render_pass_descriptor != null);
    assert(pass_id < limits.MAX_TIMED_PASSES);

    const region = region_cursor;
    const meta = &region_meta[region];
    const ordinal = meta.count_staging;
    // Cap: more timed passes than `MAX_TIMED_PASSES` in one frame is a
    // code-review event (CLAUDE rule 4), not a runtime overflow.
    assert(ordinal < limits.MAX_TIMED_PASSES);

    const base = regionSampleBase(region, ordinal);

    const attachments: objc.Id = objc.msg0(
        objc.Id,
        render_pass_descriptor,
        objc.sel("sampleBufferAttachments"),
    );
    assert(attachments != null);
    const attach0: objc.Id = objc.msg(
        objc.Id,
        attachments,
        objc.sel("objectAtIndexedSubscript:"),
        .{@as(c_ulong, 0)},
    );
    assert(attach0 != null);

    objc.msg(void, attach0, objc.sel("setSampleBuffer:"), .{sample_buffer});
    // Time the full vertex-start → fragment-end span; skip the two
    // interior boundaries (CLAUDE rule 19: spell the sentinels out).
    objc.msg(void, attach0, objc.sel("setStartOfVertexSampleIndex:"), .{@as(c_ulong, base)});
    objc.msg(void, attach0, objc.sel("setEndOfVertexSampleIndex:"), .{metal_api.MTL_COUNTER_DONT_SAMPLE});
    objc.msg(void, attach0, objc.sel("setStartOfFragmentSampleIndex:"), .{metal_api.MTL_COUNTER_DONT_SAMPLE});
    objc.msg(void, attach0, objc.sel("setEndOfFragmentSampleIndex:"), .{@as(c_ulong, base + 1)});

    meta.pass_ids[ordinal] = pass_id;
    meta.count_staging = ordinal + 1;
}

/// Attach the per-region completion handler to `command_buffer` and
/// publish this frame's staged pass count/ids. Call just before
/// `commit` in `encodeAndPresent`, alongside `gpu_timer.attach`. No-op when
/// disabled or when the frame configured no timed passes.
pub fn attach(command_buffer: objc.Id) void {
    if (!enabled) return;
    assert(command_buffer != null);

    const region = region_cursor;
    const meta = &region_meta[region];
    if (meta.count_staging == 0) return; // Nothing timed this frame.

    // Publish: the `.release` store makes every `pass_ids` write above
    // visible to the handler's `.acquire` load of `pass_count`.
    meta.pass_count.store(meta.count_staging, .release);

    objc.msg(
        void,
        command_buffer,
        sel_add_completed,
        .{@as(objc.Id, @ptrCast(&blocks[region]))},
    );
}

// =============================================================================
// Capability probing + buffer creation (main thread)
// =============================================================================

fn deviceSupportsStageBoundary(metal_device: objc.Id) bool {
    assert(metal_device != null);
    const supports: objc.Bool = objc.msg(
        objc.Bool,
        metal_device,
        objc.sel("supportsCounterSampling:"),
        .{@as(c_ulong, @backingInt(metal_api.MTLCounterSamplingPoint.at_stage_boundary))},
    );
    return supports != objc.NO;
}

/// Walk `[device counterSets]` for the set whose name is "timestamp"
/// (`MTLCommonCounterSetTimestamp`). Returns the counter-set id or null.
fn findTimestampCounterSet(metal_device: objc.Id) ?objc.Id {
    assert(metal_device != null);
    const sets: objc.Id = objc.msg0(objc.Id, metal_device, objc.sel("counterSets"));
    if (sets == null) return null;

    const count: c_ulong = objc.msg0(c_ulong, sets, objc.sel("count"));
    const name_sel = objc.sel("name");
    const utf8_sel = objc.sel("UTF8String");
    const subscript_sel = objc.sel("objectAtIndexedSubscript:");

    var i: c_ulong = 0;
    while (i < count) : (i += 1) {
        const set: objc.Id = objc.msg(objc.Id, sets, subscript_sel, .{i});
        if (set == null) continue;
        const name_obj: objc.Id = objc.msg0(objc.Id, set, name_sel);
        if (name_obj == null) continue;
        const c_str: ?[*:0]const u8 = objc.msg0(?[*:0]const u8, name_obj, utf8_sel);
        if (c_str) |cs| {
            if (std.mem.eql(u8, std.mem.span(cs), "timestamp")) return set;
        }
    }
    return null;
}

/// Build the shared `MTLCounterSampleBuffer`. Returns null (and logs)
/// on failure — the caller leaves `enabled` false.
fn createSampleBuffer(metal_device: objc.Id, timestamp_set: objc.Id) ?objc.Id {
    assert(metal_device != null);
    assert(timestamp_set != null);

    const desc_cls = objc.cls("MTLCounterSampleBufferDescriptor");
    const allocated: objc.Id = objc.msg0(objc.Id, desc_cls, objc.sel("alloc"));
    assert(allocated != null);
    const desc: objc.Id = objc.msg0(objc.Id, allocated, objc.sel("init"));
    assert(desc != null);
    defer objc.msg0(void, desc, objc.sel("release"));

    objc.msg(void, desc, objc.sel("setCounterSet:"), .{timestamp_set});
    // Shared storage so the CPU-side `resolveCounterRange:` can read the
    // results back on Apple Silicon's unified memory (CLAUDE rule 19:
    // name the storage mode, don't take a default).
    objc.msg(void, desc, objc.sel("setStorageMode:"), .{
        @as(c_ulong, @backingInt(metal_api.MTLStorageMode.shared)),
    });
    objc.msg(void, desc, objc.sel("setSampleCount:"), .{@as(c_ulong, TOTAL_SAMPLES)});

    var ns_error: objc.Id = null;
    const buffer: objc.Id = objc.msg(
        objc.Id,
        metal_device,
        objc.sel("newCounterSampleBufferWithDescriptor:error:"),
        .{ desc, &ns_error },
    );
    if (buffer == null) {
        logNsError("newCounterSampleBufferWithDescriptor:error:", ns_error);
        return null;
    }
    return buffer;
}

fn logNsError(stage: []const u8, ns_error: objc.Id) void {
    if (ns_error == null) {
        std.debug.print("[gfx.gpu_counters] {s} failed (no NSError)\n", .{stage});
        return;
    }
    const desc: objc.Id = objc.msg0(objc.Id, ns_error, objc.sel("localizedDescription"));
    if (desc == null) {
        std.debug.print("[gfx.gpu_counters] {s} failed (no description)\n", .{stage});
        return;
    }
    const c_str: ?[*:0]const u8 = objc.msg0(?[*:0]const u8, desc, objc.sel("UTF8String"));
    if (c_str) |cs| {
        std.debug.print("[gfx.gpu_counters] {s} failed: {s}\n", .{ stage, cs });
    } else {
        std.debug.print("[gfx.gpu_counters] {s} failed (no UTF8 description)\n", .{stage});
    }
}

// =============================================================================
// Completion handler (Metal-owned thread)
// =============================================================================

/// The blocks' shared `invoke`. Runs off-thread when a command buffer
/// completes. Reads its region back out of the block literal, resolves
/// that region's timestamps, converts to per-pass ns, and pushes one
/// sample per pass into the bound `PassStats` ring.
fn onCountersCompleted(block: ?*anyopaque, command_buffer: objc.Id) callconv(.c) void {
    assert(block != null);
    const layout: *const BlockLayout = @ptrCast(@alignCast(block));
    const region = layout.region;
    assert(region < REGIONS);

    const stats = stats_ring.load(.acquire) orelse return;
    assert(command_buffer != null);

    const meta = &region_meta[region];
    const count = meta.pass_count.load(.acquire);
    if (count == 0) return;
    assert(count <= limits.MAX_TIMED_PASSES);

    // Snapshot the pass ids locally right after the acquire load, before
    // the (slower) resolve, to shrink the window in which the main
    // thread could begin reusing this region (the REGIONS spacing makes
    // that window empty in practice; this is belt-and-suspenders).
    var pass_ids: [limits.MAX_TIMED_PASSES]u32 = undefined;
    var k: u32 = 0;
    while (k < count) : (k += 1) pass_ids[k] = meta.pass_ids[k];

    // resolveCounterRange: returns an autoreleased NSData. The Metal
    // completion thread has no ambient autorelease pool, so wrap the
    // resolve in one or the NSData leaks every frame (CLAUDE rule 22).
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);

    // Whole-frame GPU time, in real ns — the normalization denominator.
    const gpu_start: f64 = objc.msg0(f64, command_buffer, sel_gpu_start);
    const gpu_end: f64 = objc.msg0(f64, command_buffer, sel_gpu_end);
    if (gpu_end <= gpu_start) return; // Driver didn't populate timestamps.
    const total_ns: u64 = @intFromFloat((gpu_end - gpu_start) * 1_000_000_000.0);

    const range = metal_api.NSRange{
        .location = region * SAMPLES_PER_REGION,
        .length = count * SAMPLES_PER_PASS,
    };
    const data: objc.Id = objc.msg(objc.Id, sample_buffer, sel_resolve, .{range});
    if (data == null) return;

    const byte_len: c_ulong = objc.msg0(c_ulong, data, sel_length);
    const expected: c_ulong = @as(c_ulong, count) * SAMPLES_PER_PASS * @sizeOf(u64);
    if (byte_len < expected) return; // Short resolve — drop the frame.

    const raw: ?*const anyopaque = objc.msg0(?*const anyopaque, data, sel_bytes);
    const timestamps: [*]const u64 = @ptrCast(@alignCast(raw orelse return));

    foldResolvedFrame(stats, timestamps, &pass_ids, count, total_ns);
}

/// Two-pass reduce over one frame's resolved timestamps: sum valid tick
/// spans, then push each pass's proportional ns share. Extracted as a
/// leaf over primitives (CLAUDE rule 20) so the conversion is readable
/// and the pointer arithmetic is contained.
fn foldResolvedFrame(
    stats: *pass_stats.PassStats,
    timestamps: [*]const u64,
    pass_ids: *const [limits.MAX_TIMED_PASSES]u32,
    count: u32,
    total_ns: u64,
) void {
    assert(count <= limits.MAX_TIMED_PASSES);

    // Pass 1: total valid ticks across the frame's passes.
    var total_ticks: u64 = 0;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const ts_start = timestamps[i * SAMPLES_PER_PASS];
        const ts_end = timestamps[i * SAMPLES_PER_PASS + 1];
        if (validSpan(ts_start, ts_end)) total_ticks += ts_end - ts_start;
    }
    if (total_ticks == 0) return; // No usable span this frame.

    // Pass 2: each valid pass gets its proportional share of total_ns.
    i = 0;
    while (i < count) : (i += 1) {
        const ts_start = timestamps[i * SAMPLES_PER_PASS];
        const ts_end = timestamps[i * SAMPLES_PER_PASS + 1];
        if (!validSpan(ts_start, ts_end)) continue;
        const span_ticks = ts_end - ts_start;
        const ns = normalizedNs(total_ns, total_ticks, span_ticks);
        _ = pass_stats.pushSampleNs(stats, pass_ids[i], ns);
    }
}

// =============================================================================
// Tests (CPU-only — the ObjC/GPU path needs a display, see header)
// =============================================================================

test "BlockLayout matches the documented Block ABI offsets" {
    // isa(8) + flags(4) + reserved(4) + invoke(8) + descriptor(8) = 32,
    // then our region(4) padded to 8-align = 40. Pin the load-bearing
    // offsets so a field reorder that desyncs `invoke` from the ABI is a
    // build failure (mirrors gpu_timer.zig's pin).
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(BlockLayout, "isa"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(BlockLayout, "invoke"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(BlockLayout, "descriptor"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(BlockLayout, "region"));
    // descriptor.size must cover the whole literal including `region`.
    try std.testing.expectEqual(@as(c_ulong, @sizeOf(BlockLayout)), descriptor.size);
}

test "nextRegion wraps over exactly REGIONS values" {
    var r: u32 = REGIONS - 1;
    var seen: u32 = 0;
    while (seen < REGIONS * 3) : (seen += 1) {
        const next = nextRegion(r);
        try std.testing.expect(next < REGIONS);
        try std.testing.expectEqual((r + 1) % REGIONS, next);
        r = next;
    }
}

test "regionSampleBase keeps every pass pair inside its region, no overlap" {
    var region: u32 = 0;
    while (region < REGIONS) : (region += 1) {
        var ordinal: u32 = 0;
        while (ordinal < limits.MAX_TIMED_PASSES) : (ordinal += 1) {
            const base = regionSampleBase(region, ordinal);
            // Inside this region's slice.
            try std.testing.expect(base >= region * SAMPLES_PER_REGION);
            try std.testing.expect(base + 1 < (region + 1) * SAMPLES_PER_REGION);
            // Adjacent ordinals are exactly SAMPLES_PER_PASS apart.
            if (ordinal > 0) {
                try std.testing.expectEqual(
                    regionSampleBase(region, ordinal - 1) + SAMPLES_PER_PASS,
                    base,
                );
            }
        }
    }
}

test "validSpan rejects the error sentinel and non-increasing pairs" {
    const err = metal_api.MTL_COUNTER_ERROR_VALUE;
    try std.testing.expect(validSpan(100, 250)); // normal
    try std.testing.expect(!validSpan(250, 100)); // inverted (clock skew)
    try std.testing.expect(!validSpan(100, 100)); // zero-length
    try std.testing.expect(!validSpan(err, 250)); // start unwritten
    try std.testing.expect(!validSpan(100, err)); // end unwritten
}

test "normalizedNs distributes the frame total in proportion to ticks" {
    // Two passes, 1:3 tick ratio, 4 ms frame → 1 ms / 3 ms split that
    // sums back to the frame total (the Tier 1b deliverable property).
    const total_ns: u64 = 4_000_000;
    const total_ticks: u64 = 400;
    const a = normalizedNs(total_ns, total_ticks, 100);
    const b = normalizedNs(total_ns, total_ticks, 300);
    try std.testing.expectEqual(@as(u64, 1_000_000), a);
    try std.testing.expectEqual(@as(u64, 3_000_000), b);
    try std.testing.expectEqual(total_ns, a + b);
}

test "normalizedNs gives the whole frame to a lone pass" {
    const total_ns: u64 = 2_500_000;
    try std.testing.expectEqual(total_ns, normalizedNs(total_ns, 123, 123));
}

test "foldResolvedFrame pushes one proportional sample per valid pass" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: pass_stats.PassStats = undefined;
    pass_stats.initInPlace(&stats);
    stats.report_interval_ns = std.math.maxInt(u64);

    // Three timed passes: opaque 100 ticks, fx 300 ticks, hud invalid
    // (error sentinel) — the invalid one must be skipped entirely.
    const err = metal_api.MTL_COUNTER_ERROR_VALUE;
    const timestamps = [_]u64{
        1000, 1100, // opaque: span 100
        2000, 2300, // fx:     span 300
        err, err, // hud:    invalid
    };
    var pass_ids: [limits.MAX_TIMED_PASSES]u32 = undefined;
    pass_ids[0] = pass_stats.PASS_OPAQUE;
    pass_ids[1] = pass_stats.PASS_FX;
    pass_ids[2] = pass_stats.PASS_HUD;

    foldResolvedFrame(&stats, &timestamps, &pass_ids, 3, 4_000_000);
    pass_stats.drainAndReport(&stats);

    // 400 valid ticks → opaque 1 ms, fx 3 ms; hud got nothing.
    try std.testing.expectEqual(@as(u32, 1), stats.windows[pass_stats.PASS_OPAQUE].frames);
    try std.testing.expectEqual(@as(u64, 1_000_000), stats.windows[pass_stats.PASS_OPAQUE].sum_ns);
    try std.testing.expectEqual(@as(u32, 1), stats.windows[pass_stats.PASS_FX].frames);
    try std.testing.expectEqual(@as(u64, 3_000_000), stats.windows[pass_stats.PASS_FX].sum_ns);
    try std.testing.expectEqual(@as(u32, 0), stats.windows[pass_stats.PASS_HUD].frames);
}

test "foldResolvedFrame drops a frame whose every span is invalid" {
    const clock = @import("../platform/clock.zig");
    clock.init();
    var stats: pass_stats.PassStats = undefined;
    pass_stats.initInPlace(&stats);
    stats.report_interval_ns = std.math.maxInt(u64);

    const err = metal_api.MTL_COUNTER_ERROR_VALUE;
    const timestamps = [_]u64{ err, err, 500, 400 }; // both invalid
    var pass_ids: [limits.MAX_TIMED_PASSES]u32 = undefined;
    pass_ids[0] = pass_stats.PASS_OPAQUE;
    pass_ids[1] = pass_stats.PASS_PEERS;

    foldResolvedFrame(&stats, &timestamps, &pass_ids, 2, 4_000_000);
    pass_stats.drainAndReport(&stats);

    try std.testing.expectEqual(@as(u32, 0), stats.windows[pass_stats.PASS_OPAQUE].frames);
    try std.testing.expectEqual(@as(u32, 0), stats.windows[pass_stats.PASS_PEERS].frames);
}
