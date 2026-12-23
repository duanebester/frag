# Platform Module Audit — frag

The per-module findings for the **rank 2 platform subsystem** (`src/platform/`),
split out of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the
findings live next to the code they describe.

This is part of the rank 2 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in platform
findings live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 2 = the `maps/`, `game/`, and `platform/` layer in `build.zig`. Every
module below is **CLEANED** (audited, with actions done or deliberately triaged).

---

## `platform/socket.zig` (635 lines, rank 2)

- **Does:** Hand-rolled UDP/IPv4 BSD socket primitives (open/bind/send/recv/close + non-blocking) over `extern "c"` libSystem calls, plus host↔network byte-order `Endpoint`/`SockaddrIn` conversion — a zero-dependency replacement for `std.posix`.
- **Interface:** `Socket` (+ `invalid_fd`), `Endpoint`, `RecvResult`, error sets `SocketError`/`RecvError`/`SendError`; fns `open`, `close_`, `bindEndpoint`, `bindAny`, `setNonBlocking`, `localEndpoint`, `send`, `recv`, plus `pub` helpers `sockaddrFromEndpoint`/`endpointFromSockaddr`; FFI types `SockaddrIn`/`InAddr`; and a bank of `pub const` syscall constants (`AF_INET`, `SOCK_DGRAM`, `F_GETFL`, `O_NONBLOCK`, `EAGAIN`, …). All functions well under the 70-line limit. Shape: `send` returns `SendError!u32` though the value is asserted to equal `bytes.len` (rule 10 — `!void` is the honest return).
- **Used by:** Imported as `socket` by `net/transport.zig`, `net/connection.zig`, `net/client.zig`, `net/server.zig`, `net/cli.zig`, `net/handshake.zig`, `net/snapshot_delta.zig`, `net/net_test.zig`, `bench/soak_peer.zig`, `bot_soak.zig`, `engine/diagnostics.zig` (named in `main.zig`'s aggregator). Hot symbols: `Endpoint` (103), `INADDR_LOOPBACK` (43), `Socket` (9), `open`/`close_` (7 each), `setNonBlocking` (6), `localEndpoint` (4).
- **Cleanup:**
  - [ ] (rule 10, M) Leaky interface — 12 `pub const` syscall constants with zero external call sites (`socklen_t`, `sa_family_t`, `in_port_t`, `in_addr_t`, `AF_INET`, `SOCK_DGRAM`, `IPPROTO_UDP`, `F_GETFL`, `F_SETFL`, `O_NONBLOCK`, `EAGAIN`, `EINTR`). grep confirms 0 `socket.X` hits elsewhere — demote to private; they are extern-wrapper implementation detail. (`INADDR_LOOPBACK`/`INADDR_ANY` are used externally — keep `pub`.)
  - [ ] (rule 10, S) `pub fn sockaddrFromEndpoint` / `endpointFromSockaddr` have no external caller (grep: 0 `socket.` refs; used only internally + by an in-file test, which reaches private fns). Drop `pub`.
  - [ ] (rule 10, S) `send` return type over-dimensioned: returns `u32` asserted equal to `bytes.len`; `SendError!void` is simpler and the dimensionality is viral through `net/transport.zig`.
  - [ ] (rule 3, S) Assertion gaps in leaf mappers `mapOpenErrno`/`mapBindErrno`/`mapSendErrno`/`mapRecvErrno` and `close_` (0 assertions); e.g. `close_` could assert the post-state `self.fd == invalid_fd`.
  - [ ] (rule 16, S) Doc drift — header speaks of "Phase 8.2's transport layer" in future tense, but `net/transport.zig` exists and imports this module.
  - Otherwise solid: `send`/`recv` assert `buffer.len <= limits.NETWORK_MTU`; sizes pinned by comptime asserts; explicit `u32`/`u16` wire fields with `usize` confined to the C `size_t` boundary.
- **Status:** CLEANED

## `platform/coreaudio.zig` (565 lines, rank 2)

- **Does:** Hand-rolled CoreAudio AudioUnit output backend — finds the default-output AU, sets interleaved-stereo-f32 stream format, installs a render callback that pulls the mixer on the OS HAL real-time thread. Audio-init failure is non-fatal (silence, recorded in `init_errors`).
- **Interface:** `AudioBackend` struct (`audio_unit`, `armed`, `mixer`, `init_errors`, `last_status`, `callback_invocations`), `initInPlace` (out-pointer, rule 13), `deinit`. Private helpers `configureFormat`/`installCallback`/`startUnit`/`renderCallback`/`routeToDefaultOutputDevice`, plus FFI structs/externs/FourCC constants. All functions under 70 lines.
- **Used by:** Imported as `coreaudio` by `engine.zig` (`AudioBackend` field + `initInPlace` + `deinit`); named in `main.zig`'s aggregator. External refs: `AudioBackend` (2), `deinit` (2), `initInPlace` (1) — the engine lifecycle.
- **Cleanup:**
  - [ ] (rule 1/10, M–L) Dead HAL-routing cluster — delete per deletion policy. `routeToDefaultOutputDevice` (L339) has zero callers (grep: only its own def); `initInPlace` uses `kAudioUnitSubType_DefaultOutput` and never calls it. Its exclusive deps are dead too: `AudioObjectGetPropertyData`, `kAudioObjectSystemObject`, `kAudioHardwarePropertyDefaultOutputDevice`, `kAudioObjectPropertyScopeGlobal`, `kAudioObjectPropertyElementMain`, `AudioObjectPropertyAddress`, `AudioDeviceID`, `kAudioOutputUnitProperty_CurrentDevice`, and the unused `kAudioUnitSubType_HALOutput`.
  - [ ] (rule 16/1, M) Header doc drift + temporary debug scaffolding. The header's "Why HAL output" rationale contradicts the shipped DefaultOutput path; the three `// BISECT:` comments in `initInPlace`/`configureFormat` are live debugging notes left in production. Resolve the bisection and rewrite the header to match the code.
  - `renderCallback` (RT thread) correctly uses early-return guards instead of asserts (logging/aborting on the audio thread is forbidden — rule 17); the apparent assertion gap is intentional, leave it. Otherwise clean: every OSStatus captured (rule 17), single-writer 64-bit `callback_invocations` counter, idempotent `deinit`.
- **Status:** CLEANED

## `platform/cocoa.zig` (554 lines, rank 2)

- **Does:** Minimal Cocoa/AppKit glue — boots `NSApplication`, creates/shows a single `NSWindow`, installs a Quit-only main menu, hands pacing to `[NSApp run]`, and provides a bounded non-blocking late-latch event pump (`pumpPendingEvents`) plus fullscreen/delegate/content-size helpers.
- **Interface:** re-exports `NSRect`/`NSSize`/`NSPoint` (= metal_api CG types); `WindowOptions`, `Window`; fns `pushAutoreleasePool`/`popAutoreleasePool`, `initApplication`, `activateApplication`, `runMainLoop`, `stopMainLoop`, `pumpPendingEvents`, `createWindow`, `showWindow`, `setContentView`, `makeFirstResponder`, `windowContentView`, `enterFullScreen`, `installMinimalMainMenu`, `setApplicationDelegate`, `setWindowDelegate`, `getContentSize`.
- **Used by:** Imported as `cocoa` by `engine.zig`, `engine/frame_loop.zig`, `engine/diagnostics.zig`, `stress_bench.zig`, `gfx/pipelines.zig`. Every public fn has ≥1 production caller; no fully-dead public symbol.
- **Cleanup:**
  - [ ] (rule 5, M) `installMinimalMainMenu` is 73 lines (L437) — over the hard limit. Extract the per-item `alloc/initWithTitle:action:keyEquivalent:` dance into a helper to drop under 70.
  - [ ] (rule 5, S) `createWindow` is 68 lines (L280) — under the cap but close; watch on next edit.
  - [ ] (rule 4, S) `installMinimalMainMenu` hard-codes `max_app_name = 64` for its stack buffer; caps belong in `limits.zig` (e.g. `MAX_APP_NAME_BYTES`). Asserted, so fails fast — low priority.
  - [ ] (rule 10, S) Re-export surface slightly wide: `NSRect`/`NSPoint` have 0 external refs (used only in-file); could stay private. `NSSize` is justified (`getContentSize`'s return type).
  - Otherwise clean and well-documented; `pumpPendingEvents` honors its `max_events` cap (rule 4) and the substantive fns are well-asserted.
- **Status:** CLEANED

## `platform/metal.zig` (542 lines, rank 2)

- **Does:** Owns the `Renderer` (Metal device, command queue, `CAMetalLayer`, depth texture, cached drawable size, refresh-rate probe); configures the layer, creates/recreates the depth texture on resize, and force-syncs drawable size after fullscreen reparent. Carries a vestigial Phase-1 clear-only frame path.
- **Interface:** `Renderer` struct; `initInPlace` (noinline out-pointer, rule 13/14), `ensureDepthTexture`, `syncDrawableSize`, `drawClearFrame`; private `probeDisplayRefreshHz`, `createDepthTexture`, `configureLayer`, `makeClearRenderPass`. The real per-frame render path lives in `gfx/frame.zig`, not here.
- **Used by:** Imported as `metal` by `engine.zig`, `engine/frame_loop.zig`, `gfx/frame.zig`. Live: `Renderer`, `initInPlace` → `engine.zig:657`, `ensureDepthTexture` → `frame_loop.zig:229`, `syncDrawableSize` → `engine.zig:1366`.
- **Cleanup:**
  - [ ] (rule 1/10, M) `drawClearFrame` is dead — delete per deletion policy. `pub` but zero production call sites (grep: only its own def + a stale `clear_color` field doc). Its only private callee `makeClearRenderPass` is reachable solely from it — both go together.
  - [ ] (rule 16, S) Header doc drift tied to the above — top doc still frames the module as "clear the drawable to hot pink … everything else deferred to Phase 6," but depth/resize/`syncDrawableSize` have landed and the clear path is dead. Refresh to the `Renderer`-state-owner role.
  - [ ] (rule 5, M) `initInPlace` is ~81 lines (L142) — over the limit. It already delegates to `configureLayer`/`createDepthTexture`/`probeDisplayRefreshHz`; push the command-queue + layer-attach block into one more helper.
  - [ ] (rule 3, S) `probeDisplayRefreshHz` has 0 assertions (only `if` fallbacks to 60.0); add an `assert(period.time_scale != 0)` before the divide (rule 11/18).
  - Strengths: ObjC helpers densely asserted, `MAX_DRAWABLES` from `limits.zig` (rule 4), explicit descriptor options (rule 19), annotated resize release/alloc ordering (rule 22).
- **Status:** CLEANED

## `platform/input.zig` (491 lines, rank 2)

- **Does:** Registers a `FragInputView` NSView subclass whose mouse/keyboard ObjC callbacks push timestamped events into a fixed-cap SPSC ring, plus an `NSTrackingArea` so `mouseMoved:` fires without a held button.
- **Interface:** event POD types `EventTag`/`KeyEvent`/`MouseMoveEvent`/`MouseButton`/`MouseButtonEvent`/`ScrollEvent`/`Event`; `EventRing` with `push(Event) void` / `pop() ?Event`; `Owner`; fns `registerInputViewClass() void`, `installTrackingArea(objc.Id) void`, `createInputView(*Owner, CGRect) objc.Id`. Clean returns (rule 10); all functions under 70 lines. The move/button/scroll PODs are reached through the `Event.data` union, not by qualified name.
- **Used by:** Imported by `game/input_state.zig`, `engine.zig`, `engine/frame_loop.zig`. `input.Event`/`input.KeyEvent` (`input_state.applyEvent`/`applyKeyDown`/`applyKeyUp`); `input.EventRing`/`input.Owner`/`registerInputViewClass`/`createInputView`/`installTrackingArea` (`engine.zig`); `input.EventTag`/`input.EventRing` + `EventRing.dropped_count` (`frame_loop.zig`).
- **Cleanup:**
  - [ ] (rule 3, S) Assertion gaps in the hot ring and leaf handlers — `EventRing.push`/`pop` carry 0 assertions; add paired write/read invariants (`assert(write_index < CAPACITY)` etc., rule 3/11). ObjC leaf handlers also lean entirely on `orelse return`.
  - [ ] (rule 1, S) Dead `Owner` fields — `is_flipped` ("cached so `mouseMoved:` doesn't query AppKit") is never read (`isFlipped()` returns hardcoded `true`); `requested_close` is "reserved for future use" with 0 readers (grep: both appear only as field defs). Delete or wire up.
  - [ ] (rule 10, M) Duplicated ObjC glue — `object_setInstanceVariable`/`object_getInstanceVariable` externs + the `addMethod` helper are copy-pasted verbatim across `input.zig`, `display_link.zig`, `app_delegate.zig`. Hoist into `objc.zig`.
  - [ ] (rule 16, S) Doc drift — heavy `Phase 1/3+/7` scaffolding language in the header. (The `PERF.md Tier 2` citation flagged here was already removed in an earlier pass; the missing-doc portion is closed under cross-cutting finding 6.)
  - Otherwise: caps correct (`limits.INPUT_RING_CAPACITY`, power-of-two asserted), explicit-width types, no allocation-after-init, no buffer bleed.
- **Status:** CLEANED

## `platform/display_link.zig` (362 lines, rank 2)

- **Does:** Registers a `FragDisplayLinkTarget` whose `step:` selector is driven by a `CADisplayLink`, running one frame per vsync on the main run loop and forwarding the scanout deadline through an opaque `Owner` callback (decoupled to avoid an `engine.zig` import cycle).
- **Interface:** `Owner` struct (`step_fn`, `context`, `ns_app`, `stopped`, `last_target_timestamp_s`); fns `registerTargetClass() void`, `createTarget(*Owner) objc.Id`, `createForView(objc.Id, objc.Id) objc.Id`, `addToMainRunLoop(objc.Id) void`, `invalidate(objc.Id) void`. Clean returns, small functions; the untestable ObjC `step` is split from the testable `dispatch` with two inline tests.
- **Used by:** Imported by `engine.zig` (as `vsync`) and aggregated in `main.zig`. `engine.zig` references all five fns plus `vsync.Owner` (L148/1397-1447). `clock.nowSeconds` used internally for a debug timebase assert.
- **Cleanup:**
  - [ ] (rule 10, M) Same duplicated `object_setInstanceVariable`/`object_getInstanceVariable` externs + `addMethod` helper as `input.zig`/`app_delegate.zig` — centralize in `objc.zig`.
  - [x] (rule 16, S) Doc drift — header cited `PERF.md lever 2 / §9` and `PERF_FINDINGS §9`; those citations were already removed in an earlier pass. Closed under cross-cutting finding 6.
  - Otherwise clean: good assertion density (`step` asserts non-null + deadline monotonicity; `dispatch` asserts monotonicity + `ns_app != null`), no caps needed (one tick/vsync), explicit `f64`/`bool`, no buffer bleed; race + monotonic invariants well-documented.
- **Status:** CLEANED

## `platform/metal_api.zig` (323 lines, rank 2)

- **Does:** Pure ABI type/enum/extern definitions mirroring `<Metal/Metal.h>` for arm64 macOS — geometry structs (`CGSize`/`CGPoint`/`CGRect`/`NSRange`), `MTLClearColor`/`MTLViewport`, the Metal enums, sentinel constants, and `MTLCreateSystemDefaultDevice`.
- **Interface:** all `pub` (a leaf type bank); no functions over a few lines except `MTLClearColor.init`. ABI guarded by comptime asserts (`@sizeOf(c_ulong) == 8`) and four layout tests.
- **Used by:** Imported as `metal_api` by `engine.zig`, `stress_bench.zig`, `cocoa.zig`, `metal.zig`, and the `gfx/` cluster (`frame`, `rg`, `buffers`, `pipelines`, `fx`, `gpu_counters`, `peers`). Every exported symbol has ≥1 external reference (e.g. `MTLPixelFormat` 28, `CGPoint` 13, `NSRange` 1 → `gpu_counters.zig:540`). No dead `pub` symbol.
- **Cleanup:**
  - Clean. No oversized file/function, no naming drift, no allocation, correct explicit-width types via `c_ulong`/`f64` matched to the C ABI (rule 15), layout proven by comptime asserts + tests.
  - (rule 1, S — optional) A few enum _variants_ aren't all exercised yet, but each enum _type_ is used; the values are stable ABI tables (not maintenance surface) and the header justifies spelling them out per rule 19. Keep as-is.
- **Status:** CLEANED

## `platform/mouse.zig` (299 lines, rank 2)

- **Does:** FPS mouse capture/release on CoreGraphics — hides the cursor, decouples it from physical motion (`CGAssociateMouseAndMouseCursorPosition(false)`), and warps it to the window centre, keeping CG's hide/show refcounts balanced via an `armed` flag.
- **Interface:** `MouseCapture` struct (one `armed: bool`); fns `initInPlace(*MouseCapture) void`, `capture(*MouseCapture, ?CGPoint) void`, `release(*MouseCapture) void`, `windowContentCentreScreen(*const cocoa.Window) CGPoint`. Clean returns; all functions under 70 lines.
- **Used by:** Imported by `engine.zig` (as `mouse`) and aggregated in `main.zig`. `engine.zig` references `MouseCapture`, `initInPlace`, `capture`, `release`, `windowContentCentreScreen` (L130/876/1116-1172).
- **Cleanup:**
  - [ ] (rule 3, S) Light assertion density — `initInPlace`/`appkitToQuartzPoint` have 0 assertions; `capture` has one. `appkitToQuartzPoint`/`windowContentCentreScreen` could assert positive screen-frame height before the flip. (`release` is a deliberately idempotent no-op.)
  - [ ] (rule 16, S) Header labels deliberately-skipped work "Pass 7.3" — doc-drift candidate if those passes are renamed/closed.
  - Otherwise clean: every CG return checked and logged, never aborts (rule 17), no allocation, explicit types; refcount pairing well-justified.
- **Status:** CLEANED

## `platform/objc.zig` (289 lines, rank 2)

- **Does:** Hand-rolled, zero-dependency Objective-C runtime glue for arm64 Apple — FFI types, runtime externs, fixed-cap selector/class caches, and comptime `msg`/`msg0` wrappers that cast the single `objc_msgSend` entry point per call site.
- **Interface:** opaque types `Id`/`Class`/`Sel`/`Protocol`/`Imp`/`Bool` + `YES`/`NO`; runtime externs (`objc_getClass`, `sel_registerName`, `class_getName`, `objc_allocateClassPair`, `objc_registerClassPair`, `class_addMethod`, `class_addIvar`, `objc_getProtocol`, `class_addProtocol`, `objc_autoreleasePoolPush`/`Pop`); fns `sel`, `cls`, `msg0`, `msg` (`FnType` private). All functions small.
- **Used by:** The most widely imported platform module — `engine.zig`, `engine/frame_loop.zig`, `stress_bench.zig`, all of `gfx/*`, and the three other platform modules. Hot: `cls`/`sel`/`msg0`/`msg`, the class-pair/ivar/method externs, `YES` (6), `Bool` (2), `objc_autoreleasePoolPush`/`Pop`.
- **Cleanup:**
  - [ ] (rule 1/10, S) Dead exports (deletion policy) — grep confirms zero non-`objc.zig` references to `objc_getProtocol`, `class_addProtocol`, `class_getName`, and the `Protocol` type (which exists only to type those two protocol fns). The header notes protocols are informal; `app_delegate.zig` registers delegate roles without them. Delete all four.
  - [ ] (rule 10, S) `Imp` is `pub` but referenced only internally (the `class_addMethod` `imp:` param) — make non-`pub`.
  - [ ] (rule 16, S) Doc drift — the `objc_allocateClassPair` comment says "Phase 1 doesn't need this; reserved for later phases," but `input.zig`/`display_link.zig`/`app_delegate.zig` all call it now.
  - `msg0`/`msg` carry no assertions (intentional hot inline dispatch); `sel`/`cls` well-asserted. Caps correct (`MAX_CACHED_SELECTORS=256`, `MAX_CACHED_CLASSES=64` from `limits.zig`, bound-asserted on insert); `usize` matches the C `size_t` ABI; no allocation-after-init.
- **Status:** CLEANED

## `platform/app_delegate.zig` (233 lines, rank 2)

- **Does:** Registers a single `FragAppDelegate` serving both `NSApplicationDelegate` and `NSWindowDelegate` roles, vetoing the OS exit (`applicationShouldTerminate:`/`windowShouldClose:`) by flipping a shared `running` flag, plus a `windowDidEnterFullScreen:` hook fired through an opaque callback.
- **Interface:** `Owner` struct (`running: *bool`, optional `entered_fullscreen_fn` + `entered_fullscreen_context`); fns `registerDelegateClass() void`, `createDelegate(*Owner) objc.Id`. Clean returns; small functions. The three ObjC callbacks are private.
- **Used by:** Imported only by `engine.zig` (as `app_delegate`). References `app_delegate.Owner` (`quit_owner`, L137), `registerDelegateClass`, `createDelegate` (L611-612); `engine.zig:1323` wires a thunk into `entered_fullscreen_fn`.
- **Cleanup:**
  - [ ] (rule 10, M) Same triplicated `object_setInstanceVariable`/`object_getInstanceVariable` externs + `addMethod` helper as `input.zig`/`display_link.zig` — centralize in `objc.zig`.
  - [ ] (rule 16, S) Doc drift — "Phase 1/6" scaffolding language in the `entered_fullscreen_fn`/`windowDidEnterFullScreen` docs. (The `PERF.md lever 3` citation flagged here was already removed in an earlier pass; the missing-doc portion is closed under cross-cutting finding 6.)
  - [ ] (rule 3, S) Callbacks lean on `orelse return` for negative space rather than assertions; `setOwnerIvar`/`createDelegate`/`registerDelegateClass` are well-asserted.
  - Otherwise clean: `NS_TERMINATE_*` constants explicit, `c_ulong`/`bool` returns match the ObjC ABI, no caps needed, no buffer bleed; single-class-for-two-informal-protocols rationale well-documented. `NS_TERMINATE_LATER` is an unused local const kept for documentation — borderline rule-1, harmless.
- **Status:** CLEANED

## `platform/clock.zig` (108 lines, rank 2)

- **Does:** Monotonic clock sourced from `mach_absolute_time`, with the `mach_timebase_info` ratio queried once at init; exposes nanosecond and seconds reads on the same timebase `CADisplayLink` reports.
- **Interface:** fns `init() void`, `nowNanoseconds() u64`, `nowSeconds() f64`. Simplest possible returns; tiny functions. Module state (`timebase`, `initialized`) private.
- **Used by:** The most broadly imported timing primitive — `engine.zig`, `engine/frame_loop.zig`, `engine/diagnostics.zig`, all of `telemetry/*`, much of `gfx/*`, `display_link.zig`, and the bench/soak binaries. `init` at each binary's startup; `nowNanoseconds`/`nowSeconds` are the timing reads throughout.
- **Cleanup:**
  - Clean module. Assertion density meets rule 3: `init` asserts `rc == 0` and both timebase fields non-zero; `nowNanoseconds` asserts `initialized` and a pre-multiply overflow bound (`ticks <= maxInt(u64)/numer`, rule 11/18). `nowSeconds` delegates and inherits those asserts.
  - Explicit-width types throughout (`u64`/`u32`/`f64`, `extern struct` with `u32` fields — rule 15), idempotent `init`, no allocation, no caps needed, no buffer bleed.
  - [ ] (rule 16, info) Header frames latency correlation as "a Phase 6 concern" while `display_link.zig`/`latency_stats.zig` already consume this clock for that purpose — mildly stale.
- **Status:** CLEANED

## `platform/coretext.zig` (rank 2)

- **Does:** The parts of CoreText and CoreGraphics that draw letters and simple shapes into gray memory. The approach comes from Gooey's CoreText backend.
- **Interface:** `Font` (`open`, `close`, `shapeOf`), `Bitmap` (`open`, `close`, `setInk`, `drawGlyph`, `fillRect`, `fillEllipse`), `Shape`, `Rect`.
- **Used by:** `gfx/glyphs.zig` only.
