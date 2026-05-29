# Zig 0.16 — gooey3 cheat-sheet

This is **not** a comprehensive Zig 0.16 changelog. The exhaustive notes
already exist next door in
[`../../gooey/docs/zig-0.16-changes.md`](../../gooey/docs/zig-0.16-changes.md)
(28 sections, ~1400 lines of `0.15.x → 0.16.0` migration notes that the
sibling project paid the cost to write). Read that first.

This doc captures only the parts that matter for `gooey3` — what we
adopt, what we deliberately reject, and where in the source tree each
decision shows up.

## TL;DR — what gooey3 keeps from 0.16

| Feature                                   | Use it in gooey3?                                                                                                                                 |
| ----------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| `std.Io` interface                        | **No.** Hand-rolled job system instead. See §1 below.                                                                                             |
| `Io.Threaded`, `Io.Dispatch` (schedulers) | **No.** We own our worker pool.                                                                                                                   |
| `std.Io.fiber.{Context, Switch}`          | **Yes.** Re-exported by `src/jobs/fiber.zig`. See §1.4.                                                                                           |
| `std.Io.fiber.contextSwitch`              | **No** — we own the symbol via global `asm()` to dodge three Zig 0.16 codegen bugs. Algorithm is identical. See `src/jobs/fiber.zig` doc-comment. |
| `Io.Mutex`, `Io.Condition`, `Io.Group`    | **No, in hot paths.** `std.atomic.Value` for sim/render.                                                                                          |
| `std.process.Init` "juicy main"           | **Yes.** Already wired in `src/main.zig`.                                                                                                         |
| `std.Io.Timestamp` for monotonic time     | **No.** We talk to `mach_absolute_time` directly. See §2.                                                                                         |
| `@Type` removal / split builtins          | **Yes.** Use `@Int`, `@Tuple`, etc. when reifying.                                                                                                |
| Vector runtime indexing forbidden         | **Yes.** Coerce to array first (Phase 2 math will hit).                                                                                           |
| `File.{Reader,Writer}.interface`          | **Yes.** Used by the log system and asset bake step.                                                                                              |
| `init.minimal.args.toSlice(arena)`        | **Yes.** Argv access in `main`.                                                                                                                   |
| Lock-free `ArenaAllocator`                | **N/A.** No allocations after init (CLAUDE rule 2).                                                                                               |
| `std.Thread.Pool` removed                 | **N/A.** Our worker pool is in `src/jobs/`.                                                                                                       |

The rest of this document explains the "no"s — they look surprising at
first glance.

---

## 1. Why we don't use `std.Io` for sim/render

Zig 0.16's headline feature is **I/O as an interface** — `std.Io` lets
you parameterise file system, networking, sleep, futexes, mutexes, RNG,
_and_ concurrency (`async` / `await` / `Group` / `Future`) over a vtable.
Two implementations ship today (`Io.Threaded`, `Io.Dispatch`), with
fibers (`Io.Evented`) on the experimental track.

We are not using it for the engine's hot path. Three reasons:

### 1.1 We need bit-deterministic sim (PLAN decision 11)

`std.Io.async` does not promise execution order. The contract is
explicitly "may run before `await`, may run on a different thread, may
even run on the calling thread inline." That's the right abstraction
for _I/O_ but the wrong one for a 128 Hz physics tick where two clients
must produce byte-identical snapshot blobs from the same input stream.

Our ECS query iteration order is "chunk index ascending, then entity
index within chunk" (PLAN.md §7 Phase 4). That's an invariant of _our_
job graph, not something we can negotiate with an `Io` implementation.

### 1.2 The job system in Phase 3 is the Naughty Dog model

Christian Gyrling's GDC 2015 talk _Parallelizing the Naughty Dog Engine
Using Fibers_ (PLAN reference 1) describes a shape that doesn't map onto
`std.Io`:

- Per-worker Chase–Lev work-stealing deque (`src/jobs/deque.zig`)
- Atomic-counter sync: `wait_for_zero` is a non-blocking decrement, not
  a futex (`src/jobs/counter.zig`)
- Stackful fibers — the arm64 context-switch primitive itself is
  re-exported from `std.Io.fiber` (CLAUDE rule 12 excepts the standard
  library), but the surrounding stack-pool / trampoline machinery is
  ours (`src/jobs/fiber.zig`). See §1.4 for the precise split.
- No allocation per job — jobs are inlined into a fixed-cap pool of
  `MAX_JOBS_PER_FRAME = 4096` slots (`src/limits.zig`)

`std.Io.async` allocates a closure per call (`Io.Threaded` even has an
explicit `allocator` field). That's fine for application code — it is
**not** fine for a 4096-job-per-frame budget on the sim hot path.

### 1.3 The CoreAudio render callback has no `Io`

The audio thread is owned by the OS (HAL). It runs on a real-time
thread that we never spawn. There is no way to give it an `Io`. Even
the sibling `gooey` project deliberately keeps the `CVDisplayLink`
render callback off `std.Io` for the same reason
([gooey docs/zig-0.16-io-migration.md, "Deliberately shimmed"][shim]).

`gooey3` extends the principle: the entire sim+render+audio pipeline is
real-time, so `std.Io` lives only at the edges (asset bake, optional
debug logging) where allocations are fine.

[shim]: ../../gooey/docs/zig-0.16-io-migration.md

### 1.4 What we _do_ take from `Io`

- **Inspiration.** The `Io.Threaded` worker pool is a great reference
  for thread spawning + QoS attachment. We mirror its
  `pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE)` pattern
  in `src/jobs/workers.zig`.
- **Fiber primitives.** `std.Io.fiber.Context` (sp/fp/pc on aarch64)
  and `std.Io.fiber.Switch` (the two-side switch message) are
  re-exported directly by `src/jobs/fiber.zig`. The arm64
  context-switch algorithm is the canonical Zig stdlib version.
  CLAUDE rule 12 ("zero dependencies") explicitly excepts the
  standard library; for a 30-line algorithm whose correctness depends
  on Apple Silicon's RCsc memory model, owning a hand-rolled copy in
  our tree buys nothing.

  We do _not_ call `std.Io.fiber.contextSwitch` directly, however.
  Three Zig 0.16.0 codegen bugs compound to make every simpler
  binding crash under at least one `Release*` mode while passing
  under `Debug` — (1) the `pub inline fn` form parks values in `x30`
  across the asm despite the clobber list, (2) a `noinline` Zig
  wrapper drops the bridging `mov x1, x0`, (3) `ReleaseSmall` strips
  the wrapper's `x30` save while still emitting `ret`. The fix is
  to define our own symbol via a file-level `asm()` block declared
  `extern "c" fn` — no compiler-managed prologue/epilogue means
  nothing for the optimiser to mis-trim. The asm body itself is
  byte-identical to upstream. Full bisection in `src/jobs/fiber.zig`
  doc-comment.

- **Trampoline pattern.** `src/jobs/fiber.zig`'s 3-instruction naked
  `entry` shim is mirrored from `std.Io.Dispatch.mainLoopEntry`
  verbatim — the canonical Zig idiom for delivering a parameter onto
  a freshly-initialised stack via the `fp` register.
- **Edges.** Asset bake (Phase 5) can call into `std.Io.Dir` /
  `std.Io.File` if it ever needs to load anything from disk at init
  time. Today's plan is "read the comptime blob from `.rodata`", which
  is even simpler.

**Operational rule:** if a function takes `io: Io` as a parameter, it
runs at init or during asset bake. If it's reachable from
`engine.tick()` or `engine.drawFrame()`, it does not.

---

## 2. Time

`gooey3` ignores `std.Io.Timestamp` for one specific reason:
`mach_absolute_time` is the same clock that `CVDisplayLink` reports its
`host_time` in (PLAN decision 13). Subtracting them gives render
latency directly. See `src/platform/clock.zig`.

`std.Io.Timestamp.now(io, .awake)` _also_ uses `CLOCK_UPTIME_RAW` on
macOS (which is mach time under the hood), but it's wrapped in an `Io`
abstraction we don't want at the call site. Our `clock.zig` is 100
lines and asserts heavily.

We will _not_ keep wall-clock time at all in v1 — there is no save
file, no replay timestamp, no leaderboard. Net code in Phase 8 uses
tick numbers, never seconds.

---

## 3. "Juicy Main"

`pub fn main(init: std.process.Init) !void` is the new shape. We use it
because it gives us a free `arena: *ArenaAllocator` (for permanent
state at startup) and a free `gpa: Allocator` (for transient init-time
work) without us hand-rolling allocators in Phase 1.

After init, **no allocator is touched** (CLAUDE rule 2). The sentinel
allocator pattern (Phase 2) wraps `init.gpa` so that any post-init use
aborts.

```zig
pub fn main(init: std.process.Init) !void {
    // Phase 1: hand init.arena into the engine's one-shot setup; never
    // touch init.gpa from sim/render code paths. Phase 2 will wrap it
    // in a sentinel allocator that asserts unused after init.
    var engine: gooey3.Engine = undefined;
    try engine.initInPlace(init.arena.allocator());
    engine.run();
}
```

`init.minimal.args.toSlice(init.arena.allocator())` is the new
`std.os.argv` (`std.os.argv` was removed in 0.16, see
[changelog §10][changelog-10]).

[changelog-10]: ../../gooey/docs/zig-0.16-changes.md#10-environment-variables-and-cli-args-become-non-global

---

## 4. `@Type` is gone — use the new typed builtins

Zig 0.16 split `@Type` into eight typed builtins
([changelog §20][changelog-20]):

- `@Int(.unsigned, 10)` instead of `@Type(.{ .int = .{ ... } })`
- `@Fn(param_types, attrs, R, fn_attrs)` instead of `@Type(.{ .@"fn" = .{ ... } })`
- `@Struct`, `@Union`, `@Enum`, `@Tuple`, `@Pointer`, `@EnumLiteral`
- `@Array`, `@Optional`, `@ErrorUnion`, `@ErrorSet` are _not_ added —
  use plain syntax (`[N]T`, `?T`, `E!T`, `error{...}`).

[changelog-20]: ../../gooey/docs/zig-0.16-changes.md#20-type-split-into-individual-builtins

**Where this hits gooey3 in Phase 1**: `src/platform/objc.zig` builds a
function-pointer type from a comptime tuple of arg types so we can cast
`objc_msgSend` to the right C-ABI signature at every call site. The
0.16-correct way is `@Fn(...)`. As of Zig `0.16.0` (the version we're
targeting), the _old_ `@Type(.{.@"fn" = ...})` shape still compiles — the
typed builtins are an addition, not a replacement, in this release. We
use the older `@Type` form in `objc.zig` because it predates the
builtins and is what the standard library itself still uses internally.

If a future Zig version removes the old form, the migration is
mechanical:

```zig
return *const @Fn(
    &.{ Id, Sel } ++ field_types,
    &@splat(.{}),
    R,
    .{ .callconv = .c },
);
```

For now: keep `@Type` working, audit at every Zig upgrade.

---

## 5. Vectors

Two changes that affect Phase 2's `core/math.zig`:

- **Runtime vector indexing is forbidden.** `vec[i]` for runtime `i`
  must coerce to an array first. Our `Vec3` / `Vec4` types use
  `@Vector(4, f32)` internally; we expose `x`, `y`, `z`, `w` accessors
  and never index.
- **No in-memory coercion between vectors and arrays.** We never
  `@ptrCast` between them. The only safe coercion is the value-level
  `const a: [4]f32 = vector;`.

See [changelog §21][changelog-21].

[changelog-21]: ../../gooey/docs/zig-0.16-changes.md#21-language-switch-packed-vectors-etc

---

## 6. Builders, packages, and the build system

Two things to know:

- **`build.zig.zon` has no `.dependencies` block.** Hard rule per PLAN
  decision 3. Nothing about 0.16's package manager (project-local
  package overrides, fetched-into-`.zig-cache`) applies to us — we have
  no third-party packages.
- **`@cImport` is deprecated.** Use `addTranslateC` from `build.zig` if
  we ever need C interop. We don't — Phase 1's "C interop" is hand-
  written `extern "c" fn ...` declarations, which are not deprecated.

See [changelog §25–26][changelog-25].

[changelog-25]: ../../gooey/docs/zig-0.16-changes.md#25-build-system

---

## 7. Where to look in the gooey1 sibling

The neighbouring `gooey/` project has paid the migration cost on
several macOS-specific patterns that gooey3 reuses (in spirit, never
imports). Read these when designing:

| gooey3 phase / file               | Reference in `../gooey/`                                         |
| --------------------------------- | ---------------------------------------------------------------- |
| `src/platform/objc.zig` (Phase 1) | `src/platform/macos/window.zig` — `objc_msgSend` patterns        |
| `src/platform/cocoa.zig`          | `src/platform/macos/platform.zig` — `NSApplication.run` loop     |
| `src/platform/metal_api.zig`      | `src/platform/macos/metal/api.zig` — clean MTL type defs         |
| `src/platform/metal.zig`          | `src/platform/macos/metal/renderer.zig` — device + queue + layer |
| `src/platform/input.zig`          | `src/platform/macos/input_view.zig` — `NSView` subclass          |
| Phase 6 render graph              | `src/platform/macos/metal/render_pass.zig` (single pass for now) |
| Display-link discussion           | `src/platform/macos/display_link.zig` — `CVDisplayLink` notes    |
| iOS variations (informational)    | `gooey/docs/IPAD_SUPPORT.md` — UIKit equivalents                 |
| Allocator + Io discussion         | `gooey/docs/zig-0.16-io-migration.md`                            |
| Multi-window discussion           | `gooey/docs/multi-window.md` (we are deliberately single-window) |

The patterns that we are **not** copying:

- `gooey` uses `zig-objc` from `mitchellh/zig-objc`. We do not.
- `gooey` uses `std.Io.Mutex` for atlas locks. We have no atlases.
- `gooey` uses `std.heap.ArenaAllocator` per layout pass. We have no
  retained-mode UI; sim and render are one-shot per frame.

---

## 8. Open questions / future revisits

- **`Io.Evented` (fibers) on macOS.** When it stabilises, it would let
  us A/B test our hand-rolled fibers against the standard library's
  context-switch implementation. This is purely informational; we
  ship our own.
- **`Io.Dispatch` for asset bake.** If/when we add a content pipeline
  step that loads resources from disk at build time (Phase 5 expansion),
  it would be the natural fit. v1 reads everything from `.rodata`.
- **WASM.** Deferred forever (PLAN decision 1: macOS-only).

---

## References

- [Zig 0.16.0 release notes](https://ziglang.org/download/0.16.0/release-notes.html)
- [`../../gooey/docs/zig-0.16-changes.md`](../../gooey/docs/zig-0.16-changes.md) — comprehensive 0.15→0.16 changelog
- [`../../gooey/docs/zig-0.16-io-migration.md`](../../gooey/docs/zig-0.16-io-migration.md) — sibling project's `std.Io` adoption
- [`../../gooey/docs/IPAD_SUPPORT.md`](../../gooey/docs/IPAD_SUPPORT.md) — UIKit equivalents for our AppKit patterns (informational only)
- [Naughty Dog fibers, GDC 2015](https://www.gdcvault.com/play/1022186/Parallelizing-the-Naughty-Dog-Engine) — PLAN reference 1
- [`PLAN.md`](./PLAN.md) — locked decisions for gooey3
- [`../CLAUDE.md`](../CLAUDE.md) — engineering rules
