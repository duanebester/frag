# Engineering Notes — frag

These rules govern every line of code in `frag`. They were invented and proven
by AAA engine teams (Naughty Dog, id Software, Bungie, Frostbite, TigerBeetle)
and they're the difference between an engine that "runs" and an engine that
_sprints_ — sub-millisecond GPU frames, deterministic frame times, no hitches,
no allocator jitter.

`frag` is an Apple-Silicon-only Metal-only first-person shooter engine in
pure Zig. No third-party dependencies. The whole game lives in `.rodata` plus
a few pre-allocated pools. See `docs/ROADMAP.md` for where it is
going and `docs/PITFALLS.md` before changing something unfamiliar.

### 1. **Zero Technical Debt Policy**

_Solve problems correctly the first time._ When you encounter a potential
latency spike, allocator hiccup, or algorithmic issue, fix it now — don't
defer. The second pass may never come, and an FPS at 120 Hz has 8.33 ms of
total budget. There is no "we'll optimize later" — it's optimized now or it
never will be.

### 2. **Static Memory Allocation**

This is the bedrock of the engine:

- **No dynamic allocation after initialization.** Period.
- Pre-allocate pools for entities, projectiles, decals, draw calls, audio
  voices, network snapshots at startup.
- Use fixed-capacity arrays/pools. Never `ArrayList.append` during a frame.

For `frag`, this means: ECS chunks, render-graph passes, decal ring buffers,
hitscan history buffers, audio mixer voices, and command buffers all have
fixed upper bounds allocated at init time. This eliminates allocation jitter
during sim and frame rendering. A sentinel allocator that aborts on any
post-init use proves the property at runtime.

### 3. **Assertion Density**

**Minimum 2 assertions per function.** For `frag`:

- Assert entity handles are alive before dereferencing
- Assert ray length, capsule radius, plane normal magnitude before physics
- Assert vertex/index counts before GPU buffer write AND before draw
- **Pair assertions**: assert data validity when writing to a GPU buffer AND
  when the next pass reads it back
- Assert compile-time constants (`comptime { assert(@sizeOf(Vertex) == 32); }`)
- **Split compound assertions**: prefer `assert(a); assert(b);` over
  `assert(a and b);` — the former is simpler to read and provides more precise
  information if the condition fails
- Use single-line `if` to assert an implication: `if (a) assert(b);`
- On occasion, use a blatantly true assertion instead of a comment as
  stronger documentation where the condition is critical and surprising

### 4. **Put a Limit on Everything**

Every loop, every queue, every buffer needs a hard cap. All caps live in
`src/limits.zig`:

```example.zig
pub const MAX_PLAYERS: u32          = 32;
pub const MAX_PROJECTILES: u32      = 1024;
pub const MAX_DECALS: u32           = 512;
pub const MAX_DRAW_CALLS: u32       = 256;
pub const MAX_PASSES_PER_FRAME: u32 = 32;
pub const SIM_HZ: u32               = 128;
pub const MAX_SUBSTEPS_PER_FRAME: u32 = 4;
```

This prevents infinite loops and tail latency spikes. If you hit a limit,
**fail fast** — `unreachable` or `@panic` in debug, abort in release. We
_want_ the crash, because it tells us the cap is wrong, not that the data is
wrong.

### 5. **70-Line Function Limit**

Hard limit. Split large sim/render functions by:

- Keeping control flow (switches, ifs) in parent functions
- Moving pure computation to helpers
- "Push ifs up, fors down"
- **Good function shape** is the inverse of an hourglass: a few parameters,
  a simple return type, and a lot of meaty logic between the braces
- **Centralize state manipulation**: let the parent function keep all
  relevant state in local variables, and use helpers to compute what needs
  to change rather than applying the change directly. Keep leaf functions
  pure

### 6. **Explicit Control Flow**

- No recursion (important for the BVH traversal — use explicit stacks)
- Minimize abstractions ("abstractions are never zero cost")
- Avoid `async`/suspend patterns that hide control flow
- **Split compound conditions**: split complex `else if` chains into nested
  `else { if {} }` trees. Consider whether a single `if` also needs a
  matching `else` branch to ensure positive and negative spaces are handled
  or asserted
- **Functions must run to completion** without suspending, so that
  precondition assertions remain true throughout the lifetime of the
  function

### 7. **Back-of-Envelope Performance Sketches**

Before implementing, sketch resource usage:

- How many vertices per frame? (GPU bandwidth)
- How many draw calls per frame? (Metal command-encoder cost)
- How many BVH ray tests per tick? (CPU/cache locality)
- How many bytes per network snapshot? (MTU = 1500 bytes is the budget)

Optimize for **network → disk → memory → CPU** (slowest first), adjusted for
frequency. A memory cache miss may be as expensive as a disk fsync if it
happens many times more often.

### 8. **Batching as Religion**

The whole engine is built around it:

- Don't react to events directly — batch them onto frame queues
- Amortize costs across frames
- Let the CPU sprint on large chunks, not zig-zag on tiny tasks
- **Distinguish control plane from data plane**: a clear delineation through
  batching enables a high level of assertion safety without losing
  performance. Assert heavily on the control plane (one-time setup,
  validation); batch tightly on the data plane (per-frame, per-vertex,
  per-sample)

### 9. **Naming Discipline**

- Units/qualifiers last: `offset_meters_x`, `latency_ms_max`, `tick_index`,
  `frame_index`
- Same-length related names for visual alignment: `source`/`target` not
  `src`/`dest`; `world`/`local` not `w`/`l`
- Callbacks go last in parameter lists
- **Do not abbreviate** variable names (unless the variable is a primitive
  integer in a sort function or matrix calculation)
- **Infuse names with meaning**: `gpa: Allocator` and `frame_arena: Allocator`
  are better than `allocator: Allocator` — they inform the reader about
  lifetime and `deinit` responsibility
- **Don't overload names** with multiple meanings that are context-dependent
- **Think of how names read outside the code** — in docs or conversation.
  Nouns compose better than adjectives or participles: `pipeline` over
  `preparing`
- **Named arguments via `options: struct`** pattern when arguments can be
  mixed up. A function taking two `f32`s for `min` and `max` must use an
  options struct
- **Struct field ordering**: fields first, then types, then methods.
  Important things near the top. `main` goes first in a file
- **Descriptive commit messages** that inform and delight the reader. PR
  descriptions are not stored in git history and are invisible in
  `git blame` — they are not a replacement for commit messages
- **Never suffix an import with `_mod`.** An `@import` binding is the
  domain noun for the module, and the bare noun is the default
  (`const network = @import("net/net.zig")`). The `_mod` escape hatch
  existed only to dodge a same-named struct field or parameter
  (`net: *network.NetState`) — but `_mod` is meaningless and overloads
  every reader's eye, so it is banned. When the bare noun would shadow a
  field/param, pick a distinct domain noun instead: a synonym for
  singular-concept modules (`bvh.zig` → `accel`, `rng.zig` → `random`,
  `health.zig` → `vitals`, `game/player.zig` → `pawn`), or the
  **singular module / plural instance** split for collection modules
  (`sim/decal_ring.zig` → `decal`, used to build `decals: *decal.DecalRing`;
  likewise `tracer`, `audio_event`). The collision is real — a module that
  exports free functions needs its namespace _and_ the instance live in
  the same scope (`decal.push(decals, ...)`), so they cannot share a name.

### 10. **Shrink Scope Aggressively**

- Declare variables at smallest possible scope
- Calculate/check values close to use (avoid POCPOU bugs)
- Don't leave variables around after they're needed
- **Don't duplicate variables or take aliases** — this reduces the
  probability that state gets out of sync. Especially important for the
  triple-buffered snapshot: never alias `snapshot_curr` and `snapshot_next`
  in the same scope
- **Simpler return types reduce dimensionality**: `void` > `bool` > `u64` >
  `?u64` > `!u64`. Simpler signatures mean fewer branches at call sites,
  and this dimensionality is **viral** through call chains

### 11. **Handle the Negative Space**

For every valid state you handle, assert the invalid states too:

```example.zig
if (entity_index < entity_count) {
    // Valid - operate on the entity
} else {
    unreachable; // Assert we never get here
}
```

**State invariants positively.** Negations are error-prone. This form is
easy to get right:

```example.zig
if (index < length) {
    // The invariant holds.
} else {
    // The invariant doesn't hold.
}
```

This form is harder, and goes against the grain of how `index` is typically
compared to `length`:

```example.zig
if (index >= length) {
    // It's not true that the invariant holds.
}
```

Prefer the positive form.

### 12. **Zero Dependencies**

This is a **hard rule** for `frag`, not a "spirit of." We use Zig and
system frameworks (Metal, Cocoa, IOKit, CoreAudio, libobjc) — that's it.
**No third-party Zig packages.** No `vulkan-zig`, no `zmath`, no `zphysics`,
no `mach-*`, no `zigimg`, no SDL. `build.zig.zon` has no `.dependencies`
block. Period.

The patterns from `gooey/src/platform/macos/` (objc_msgSend glue, Metal
type definitions, AppKit window management) are _patterns to copy_, not
modules to import. Each dependency is a supply chain risk and a foothold
for accidental complexity.

### 13. **In-Place Initialization**

For large structs (Engine, Renderer, World), use out-pointers:

```example.zig
pub fn init(self: *Engine) void {
    self.* = .{ ... };  // No stack copy
}
```

This avoids stack growth and copy-move allocations. In-place initializations
are **viral** — if any field is initialized in-place, the entire container
struct should be initialized in-place as well.

**Pass large args as `*const`**: if an argument type is more than 16 bytes
(e.g. `Mat4` is 64 bytes) and you don't intend for it to be copied, pass it
as `*const`. This catches bugs where the caller makes an accidental copy on
the stack before calling the function.

### 14. **Stack Budget on macOS**

The default thread stack on macOS is 8 MB for the main thread, 512 KB for
secondary threads. We pin worker threads to performance cores via
`pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE)` and explicitly
size their stacks via `pthread_attr_setstacksize`.

Hard rules:

- **Heap-allocate structs >50 KB**: use `gpa.create(T)` + `initInPlace()`.
  The `Engine`, `Renderer`, and `World` structs are all in this category.
- **Mark `init` functions `noinline`** when they touch large state, to
  prevent ReleaseFast from combining stack frames.
- **Avoid struct literals for large types**: `self.* = .{ ... }` creates a
  stack temp — use field-by-field init instead.
- **Fiber stacks are explicit**: 64 KB default, 512 KB for jobs that touch
  the BVH or do recursion-heavy work (rare — see rule 6).

```example.zig
const engine = try gpa.create(Engine);
engine.initInPlace(gpa);

// initInPlace must be noinline to prevent stack accumulation
pub noinline fn initInPlace(self: *Engine, gpa: Allocator) void {
    self.frame_index = 0;  // Field-by-field, no struct literal
    self.world.initInPlace(gpa);
    // ...
}
```

### 15. **Explicitly-Sized Types**

Use explicitly-sized types like `u32` for everything. Avoid
architecture-specific `usize` unless interfacing with Zig's standard library
or slice indexing that requires it. Explicit sizes make overflow behavior,
memory layout, and serialization (network snapshots!) predictable and
deterministic.

For network deltas, this is critical: a `usize` width difference between
client and server would silently break the protocol.

### 16. **Always Say Why**

Code alone is not documentation.

- **Never forget to say why.** If you explain the rationale for a decision,
  it increases the reader's understanding and shares criteria with which to
  evaluate the decision and its importance
- Comments are sentences: space after the slash, capital letter, full stop
  (or a colon if they relate to something that follows)
- Comments after the end of a line _can_ be phrases, with no punctuation
- When writing a test, describe the goal and methodology at the top — help
  the reader get up to speed or skip over sections without forcing them to
  dive in
- For shaders (MSL), comments above each pass explain _why_ this layout
  (memoryless? tile? deferred?), not just _what_ it does

### 17. **All Errors Must Be Handled**

92% of catastrophic failures in distributed data-intensive systems are the
result of incorrect handling of non-fatal errors explicitly signaled in
software ([OSDI'14](https://www.usenix.org/system/files/conference/osdi14/osdi14-paper-yuan.pdf)).
Every error return must be handled — no silent discards, no blind
`catch unreachable` without justification.

For `frag`: Metal errors during init are abort-the-process; errors during
a frame are _recovered_ (skip the frame, log, continue). Network packet
parsing errors are _dropped_ (log, increment counter, continue) — never
crash the server because of a malformed packet.

### 18. **Off-By-One Discipline**

The usual suspects for off-by-one errors are casual interactions between an
`index`, a `count`, and a `size`. Treat them as distinct conceptual types
with clear conversion rules:

- `index` → `count`: add one (indexes are 0-based, counts are 1-based)
- `count` → `size`: multiply by the unit (byte size, vertex stride, etc.)

Show division intent explicitly: use `@divExact()`, `@divFloor()`, or
`div_ceil()` to prove to the reader you've thought through rounding
scenarios. Especially for things like "how many threadgroups for N items"
in compute dispatches.

### 19. **Explicit Options at Call Sites**

Explicitly pass options to functions at the call site instead of relying on
defaults:

```example.zig
// Prefer:
@prefetch(vertices, .{ .cache = .data, .rw = .read, .locality = 3 });

// Over:
@prefetch(vertices, .{});
```

This improves readability and avoids latent, potentially catastrophic bugs
if defaults ever change. Especially relevant for Metal pipeline state
descriptors — _always_ spell out blend mode, depth/stencil state, sample
count, even if they're the "obvious" values.

### 20. **Hot Loop Extraction**

Extract hot loops into standalone functions with primitive arguments — no
`self`. This way the compiler doesn't need to prove it can cache struct
fields in registers, and a human reader can spot redundant computations
more easily.

```example.zig
// Instead of a method that accesses self.field in a tight loop:
fn integrate_motion(
    pos: [*]Vec3,
    vel: [*]const Vec3,
    count: u32,
    dt: f32,
) void {
    for (0..count) |i| pos[i] = pos[i].add(vel[i].scale(dt));
}
```

This rule applies to: physics integration, BVH ray traversal, AABB sweep,
audio mix, vertex transform, decal expiry, hitscan, snapshot quantization.
Anything that runs more than ~100 times per frame.

### 21. **Buffer Bleeds**

The inverse of a buffer overflow: a buffer underflow where a buffer is not
fully utilized and padding is not zeroed correctly. This can break
deterministic guarantees in network snapshots (delta would compare against
uninitialized memory) and waste bandwidth.

When writing to GPU buffers, network snapshot buffers, or audio frames,
zero-fill any padding between used regions. Use `@memset(slice, 0)`
explicitly.

### 22. **Resource Allocation Grouping**

Use newlines to **group resource allocation and deallocation** — place a
blank line before the allocation and after the corresponding `defer`
statement. This makes leaks visually obvious:

```example.zig
const command_buffer = queue.commandBuffer();
defer command_buffer.release();

const encoder = command_buffer.renderEncoder(pass_descriptor);
defer encoder.endEncoding();

// ... use command_buffer and encoder ...
```

For Metal objects, `release()` is an `objc_msgSend` to the `release` selector
— it's reference counting, and forgetting it is a leak that valgrind won't
catch.

### 23. **Compiler Warnings**

Treat **all compiler warnings at the compiler's strictest setting** as bug
reports. Never suppress them — fix the underlying issue. Build with
`-Doptimize=ReleaseFast` regularly to catch warnings that only fire under
optimization.

For MSL shader compilation, treat `metal -Wall -Werror` as the standard.
Warnings in shaders are even more dangerous because they often indicate
undefined behavior on a specific GPU family.

### 24. **Test File Organization**

Inline `test` blocks are the Zig default and keep tests next to the code
they exercise — but a few thousand lines of tests in front of an
orchestrator turns navigation into a scroll hunt. Pin one rule so the tree
doesn't drift into 4000-line files:

- **Keep inline tests** for leaf modules (`core/`, and any file under
  **~1000 production lines**). Tests next to code is idiomatic and works
  well at that size.
- **Split** the suite into a sibling `*_test.zig` once a file crosses
  **~1000 production lines**, wired with `test { _ = @import("foo_test.zig"); }`
  at the bottom of `foo.zig`. The orchestrator stays readable; the tests
  stay runnable under the same `zig build test`.

Why a line threshold and not "always split": splitting a 200-line leaf
module scatters context for no benefit, while _not_ splitting a god-file
buries the production logic. ~1000 production lines is the point where the
scroll cost outweighs the locality. This is CLAUDE rule 10 (shrink scope)
applied at file granularity. Count _production_ lines, not total — a file
that is 800 logic + 2000 tests has already crossed the line.
