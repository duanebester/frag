//! `zig build check-layers` — the source-tree layer-DAG checker.
//!
//! Lived as a custom `makeFn` step inside `build.zig` until Zig 0.17,
//! which removed custom build steps (`Step.init` no longer takes a
//! `makeFn`). It now runs as a host executable via `addRunArtifact`:
//! `check_layers <src-dir>` exits non-zero on any upward import. It
//! sits outside `src/` so it is not itself subject to the scan.

const std = @import("std");
const assert = std.debug.assert;

// =============================================================================
// Layer-DAG checker
// =============================================================================
//
// The engine has an implicit dependency layering. Lower layers are closer to
// the kernel; a file may import its own layer or any *lower* layer, but never
// a higher one. We assign each `src/` directory a numeric rank and reject any
// import that climbs:
//
//   rank 0  core                                     (leaf kernel)
//   rank 1  jobs, ecs, geom, audio                     (depend only on core)
//   rank 2  maps, guns, game, platform                 (acyclic mid-tier)
//   rank 3  sim, gfx, telemetry                         (sim core + sim-free consumers)
//   rank 4  net                                         (consumes sim)
//   rank 5  engine, launch                              (runs whatever game it is given)
//   rank 6  frag, hunt, bench, every executable's root  (the games, and what plays them)
//
// The engine sits below the games, so it cannot import one, and `isAcrossGames`
// keeps the games out of each other. The history below calls the bots `ai`;
// they are `frag/ai` now.
//
// `geom` now sits at rank 1 with `jobs`/`ecs`: it depends only on `core` +
// `limits`. It earned the promotion when the lone `geom → game` edge was cut
// — `geom/bot_proxy.zig` used to climb into `game/player.zig` for the player's
// body/head dimensions, which are pure geometry. Those constants moved to
// `geom/figure.zig` (the lowest layer the render mesh, the hit volumes, the
// FX, and the controller can all reach *downward*), so the render mesh no
// longer reaches up. This is the first concrete cut of the aspirational
// `core ← geom ← sim ← …` chain.
//
// Second cut — `game → sim` removed. `game/player.zig` was the lone edge from
// the mid-tier *down-and-back-up* into `sim`: it climbed into `sim/capsule.zig`
// for the move-and-slide sweep. But `capsule.zig` is a pure geometric primitive
// over `core/bvh.zig` + `core/math.zig` (no `sim` file even imported it), so it
// moved down to `core/capsule.zig` beside its deps and its sibling
// `core/frustum.zig`. That deleted the `sim ↔ game` cycle: `sim → game` is now
// one-way (the higher layer reaching down), which is exactly what the layering
// wants.
//
// Third cut — `audio → sim` removed, and with it the last mid-tier cycles.
// `audio` reached up into `sim` for exactly one thing: the shared wire/interp
// contract `sim/snapshot.zig` (the mixer reads `players[0]` for the listener
// pose; the SPSC ring stores `AudioEvent`, which lived in the same file). But
// the snapshot is *data*, not sim logic — its only tie to `sim` was embedding
// `components.{Transform,Velocity}`. Those two PODs moved to `core/transform.zig`
// (re-exported by `sim/components.zig` so call sites are unchanged), and the
// contract itself moved to `core/snapshot.zig`, beside the other shared
// stateful primitives (`pool`/`arena`/`bvh`). With no `sim` import left,
// `audio` depends only on `core` + `limits`, so it joins rank 1. Severing that
// single edge breaks *both* remaining cycles at once: `sim ↔ audio` is gone,
// and `platform → audio → sim → game → platform` no longer closes (the
// `audio → sim` link is the one that's cut). The whole mid-tier is now a DAG.
//
// Fourth cut — `sim` promoted to its own rank. With the mid-tier acyclic, the
// only thing keeping `sim` lumped with `maps`/`game`/`platform` was numbering:
// the consumers `net` and `ai` import `sim` *downward*, so lifting `sim` above
// the old rank 2 forced a renumber of everything above it. That renumber is
// now done, and it cost no code movement — only rank assignments changed.
// `sim` moves to rank 3; the consumers that *don't* touch it (`gfx` draws from
// `game`/`platform`, `telemetry` instruments `platform`) stay at rank 3 as its
// peers, while the two that *do* (`net`, `ai`) move to rank 4, and the
// top-level orchestration (`engine` + bench mains) follows to rank 5. The
// checker now *enforces* that nothing below `sim` reaches up into it — the
// concrete payoff of the `core ← geom ← sim ← …` chain.
//
// The rank-2 group (`maps, game, platform`) stays coarsely grouped at one
// rank: it is acyclic (`game → platform`, `game → maps`; `maps`/`platform` are
// sources that reach only *down* to rank 1), and same-rank imports are legal,
// so no cycle forces them together — only the choice not to spend further
// ranks splitting a three-node tier. `maps` (core+geom) and `platform`
// (core+audio) are each promotable below `game`, but that would introduce
// intra-rank-1 edges (`maps → geom`, `platform → audio`) and break rank 1's
// honest "depends only on core" invariant, so the finer split is deliberately
// left for a future longest-path renumber if it ever earns its keep. The
// checker enforces the boundaries that hold: the `core` kernel imports nothing
// upward, `geom`/`audio` import nothing above rank 1, `sim` sits strictly
// above the mid-tier, and `net`/`ai`/`engine` may reach down into `sim` but
// never the reverse.

/// Layer rank for a directory directly under `src/`. Returns null for an
/// unrecognised directory so the checker fails loudly — a new top-level module
/// must be classified here before it can build, which is the point: the
/// failure forces a deliberate layering decision (CLAUDE rule 4 / 11).
fn rankForDir(dir: []const u8) ?u8 {
    const table = [_]struct { name: []const u8, rank: u8 }{
        .{ .name = "core", .rank = 0 },
        .{ .name = "jobs", .rank = 1 },
        .{ .name = "ecs", .rank = 1 },
        // `geom` is pure comptime mesh/figure geometry over `core` only, so it
        // ranks with the other core-only utility layers (item 7's first cut;
        // see the rank table above for why it left the mid-tier).
        .{ .name = "geom", .rank = 1 },
        // `audio` is the synth/mixer/SPSC-ring stack; after the wire contract
        // (`snapshot.zig`) moved down to `core`, it imports only `core` +
        // `limits` (third cut — see the rank table above), so it joins the
        // core-only utility layers at rank 1.
        .{ .name = "audio", .rank = 1 },
        .{ .name = "maps", .rank = 2 },
        .{ .name = "guns", .rank = 2 },
        .{ .name = "game", .rank = 2 },
        .{ .name = "platform", .rank = 2 },
        // `sim` is the simulation core (tick, snapshot interp, broadphase).
        // With the mid-tier acyclic it earns its own rank above
        // `maps`/`game`/`platform` (fourth cut — see the rank table above), so
        // the checker enforces that nothing below `sim` reaches up into it.
        .{ .name = "sim", .rank = 3 },
        // `gfx` draws from `game`/`platform`; `telemetry` is the instrumentation
        // layer (frame_stats today; GpuStats / click-to-photon / hitch-counter
        // land here) over platform/clock. Both are sim-free, so
        // they sit at rank 3 as `sim`'s peers, not above it.
        .{ .name = "gfx", .rank = 3 },
        .{ .name = "telemetry", .rank = 3 },
        // `net` (snapshot replication) imports `sim` downward.
        .{ .name = "net", .rank = 4 },
        .{ .name = "engine", .rank = 5 },
        // One game each: what it alone knows, so nothing shared may import it.
        .{ .name = "frag", .rank = 6 },
        .{ .name = "hunt", .rank = 6 },
        // The harnesses play frag, with its bots on its maps.
        .{ .name = "bench", .rank = 6 },
    };
    for (table) |row| {
        if (std.mem.eql(u8, dir, row.name)) return row.rank;
    }
    return null;
}

/// Layer rank for a file living directly in `src/` (no sub-directory). The
/// three load-bearing files plus the two bench mains. `frame_stats.zig` moved
/// to `telemetry/` in item 5; the bench mains stay at root because they are
/// executable module roots — a Zig module's `@import` sandbox is the directory
/// of its root source file, so a bench main in `src/bench/` could not reach up
/// into `sim/`, `core/`, `net/`, … the way its helpers already do (item 5).
fn rankForRootFile(name: []const u8) ?u8 {
    const table = [_]struct { name: []const u8, rank: u8 }{
        .{ .name = "limits.zig", .rank = 0 }, // pure caps, imported everywhere
        .{ .name = "engine.zig", .rank = 5 },
        .{ .name = "main.zig", .rank = 6 },
        .{ .name = "hunt.zig", .rank = 6 },
        .{ .name = "launch.zig", .rank = 5 },
        .{ .name = "bot_soak.zig", .rank = 6 },
        .{ .name = "vopr.zig", .rank = 6 },
        .{ .name = "map_score.zig", .rank = 6 },
        .{ .name = "dedicated_server.zig", .rank = 6 },
        .{ .name = "parallel_for_bench.zig", .rank = 6 },
        .{ .name = "stress_bench.zig", .rank = 6 },
        .{ .name = "latency_bench.zig", .rank = 6 },
    };
    for (table) |row| {
        if (std.mem.eql(u8, name, row.name)) return row.rank;
    }
    return null;
}

/// Rank for a `src/`-relative path. A path with a slash is keyed on its first
/// component (the layer directory); a bare filename is a root file. This keys
/// on the *first* component so a future `sim/systems/movement.zig` (item 3)
/// inherits `sim`'s rank automatically.
fn rankForPath(src_rel: []const u8) ?u8 {
    assert(src_rel.len > 0);
    if (std.mem.indexOfScalar(u8, src_rel, '/')) |slash| {
        assert(slash > 0);
        return rankForDir(src_rel[0..slash]);
    } else {
        return rankForRootFile(src_rel);
    }
}

/// Whether one game reaches into the other. They rank the same, so the ranks
/// alone would allow it. Each game's root file counts as part of it.
fn isAcrossGames(importer_rel: []const u8, target_rel: []const u8) bool {
    assert(importer_rel.len > 0);
    assert(target_rel.len > 0);
    const hunts = std.mem.startsWith(u8, importer_rel, "hunt/") or std.mem.eql(u8, importer_rel, "hunt.zig");
    if (hunts) return std.mem.startsWith(u8, target_rel, "frag/");
    const frags = std.mem.startsWith(u8, importer_rel, "frag/") or std.mem.eql(u8, importer_rel, "main.zig");
    return frags and std.mem.startsWith(u8, target_rel, "hunt/");
}

/// The `src/`-relative directory containing `src_rel`, or "" for a root file.
fn dirOf(src_rel: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, src_rel, '/')) |slash| return src_rel[0..slash];
    return "";
}

/// Known, deliberate upward edges that are *not* rot. Each entry is
/// `.{ importer, target }` in `src/`-relative form and must carry a reason in a
/// comment (CLAUDE rule 16: always say why).
fn isAllowedException(importer_rel: []const u8, target_rel: []const u8) bool {
    const exceptions = [_][2][]const u8{
        // core/bvh.zig's *tests* bake fixture meshes via geom.bake(). This is a
        // test-only edge: production bvh never imports geom, so the kernel stays
        // pure at runtime (see core/mesh.zig's header, which states the rule).
        .{ "core/bvh.zig", "geom/comptime.zig" },
        // core/capsule.zig's *tests* build a fixture BVH from the frozen test
        // arena to exercise move-and-slide against real walls/floor. Test-only
        // edge, same shape as the bvh one above: production capsule imports
        // only core/bvh.zig + core/math.zig (see core/capsule.zig's header).
        .{ "core/capsule.zig", "maps/test_arena.zig" },
    };
    for (exceptions) |pair| {
        const importer_match = std.mem.eql(u8, importer_rel, pair[0]);
        const target_match = std.mem.eql(u8, target_rel, pair[1]);
        if (importer_match and target_match) return true;
    }
    return false;
}

/// Resolve an `@import` path string against the importer's directory, folding
/// `.` and `..` segments, into a `src/`-relative path. Pure string work — no
/// filesystem touch, so it cannot depend on cwd.
fn resolveImport(
    gpa: std.mem.Allocator,
    importer_dir: []const u8,
    import_path: []const u8,
) ![]u8 {
    assert(import_path.len > 0);
    var comps: [32][]const u8 = undefined;
    var count: u32 = 0;

    var base_it = std.mem.tokenizeScalar(u8, importer_dir, '/');
    while (base_it.next()) |segment| {
        assert(count < comps.len);
        comps[count] = segment;
        count += 1;
    }
    var import_it = std.mem.tokenizeScalar(u8, import_path, '/');
    while (import_it.next()) |segment| {
        if (std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (count > 0) count -= 1;
            continue;
        }
        assert(count < comps.len);
        comps[count] = segment;
        count += 1;
    }
    return std.mem.join(gpa, "/", comps[0..count]);
}

/// True if the `@import` token at `hit` sits behind a `//` line comment. Cheap
/// guard so a path mentioned in a comment cannot trip a false violation.
fn isCommented(content: []const u8, hit: usize) bool {
    assert(hit <= content.len);
    var line_start = hit;
    while (line_start > 0 and content[line_start - 1] != '\n') line_start -= 1;
    assert(line_start <= hit);
    return std.mem.indexOf(u8, content[line_start..hit], "//") != null;
}

/// Scan one file's source for `@import("….zig")` edges and report any that
/// climb to a higher rank. Returns the violation count; pushes a precise
/// message per violation to stderr. Pure leaf over primitives so the loop
/// reads cleanly (CLAUDE rule 20).
fn scanImports(
    gpa: std.mem.Allocator,
    importer_rel: []const u8,
    importer_dir: []const u8,
    importer_rank: u8,
    content: []const u8,
) !u32 {
    assert(importer_rel.len > 0);
    assert(importer_rank <= 6);
    const needle = "@import(\"";
    var violations: u32 = 0;
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, content, search_from, needle)) |hit| {
        const path_start = hit + needle.len;
        const close = std.mem.indexOfScalarPos(u8, content, path_start, '"') orelse break;
        const import_str = content[path_start..close];
        search_from = close + 1;

        if (!std.mem.endsWith(u8, import_str, ".zig")) continue; // std / builtin
        if (isCommented(content, hit)) continue;

        const target_rel = try resolveImport(gpa, importer_dir, import_str);
        const target_rank = rankForPath(target_rel) orelse continue; // out of tree
        if (isAcrossGames(importer_rel, target_rel)) {
            std.debug.print("layer violation: {s} imports {s} — one game must not import another\n", .{ importer_rel, target_rel });
            violations += 1;
            continue;
        }
        if (target_rank <= importer_rank) continue; // same or lower layer: fine
        if (isAllowedException(importer_rel, target_rel)) continue;

        std.debug.print(
            "layer violation: {s} (rank {d}) imports {s} (rank {d}) — a lower layer must not import a higher one\n",
            .{ importer_rel, importer_rank, target_rel, target_rank },
        );
        violations += 1;
    }
    return violations;
}

/// Walk `src_path`, classify each `.zig` file's rank, and scan its imports.
/// Exits 1 on the first unclassified file or on any upward import, so the
/// `addRunArtifact` step fails the build.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    assert(args.len == 2); // check_layers <src-dir>, wired only by build.zig

    var src_dir = try std.Io.Dir.cwd().openDir(io, args[1], .{ .iterate = true });
    defer src_dir.close(io);

    var walker = try src_dir.walk(gpa);
    defer walker.deinit();

    var violations: u32 = 0;
    var files_scanned: u32 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;

        // `entry.path` is `src/`-relative and valid only until the next
        // `walker.next`; everything below consumes it synchronously.
        const importer_rel = entry.path;
        const importer_rank = rankForPath(importer_rel) orelse {
            std.debug.print("unclassified source '{s}' — add its directory to rankForDir/rankForRootFile in tools/check_layers.zig\n", .{importer_rel});
            std.process.exit(1);
        };

        const content = try src_dir.readFileAlloc(io, importer_rel, gpa, .limited(8 << 20));
        violations += try scanImports(gpa, importer_rel, dirOf(importer_rel), importer_rank, content);
        files_scanned += 1;
    }

    assert(files_scanned > 0); // src/ is never empty
    if (violations > 0) {
        std.debug.print("layer DAG: {d} upward import(s) found (see errors above)\n", .{violations});
        std.process.exit(1);
    }
}
