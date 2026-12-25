# Audio Module Audit — frag

The per-module findings for the **rank 1 audio subsystem** (`src/audio/`), split
out of [`../../docs/MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md) so the findings
live next to the code they describe.

This is part of the rank 1 slice of the whole-tree audit. The methodology,
lenses, investigation commands, and progress tracker stay in the parent
[`MODULE_AUDIT.md`](../../docs/MODULE_AUDIT.md); only the filled-in audio findings
live here. Cleanup is graded against the 24 rules in
[`../../CLAUDE.md`](../../CLAUDE.md); when a finding cites a rule, use its number
(e.g. "rule 5: 70-line function limit").

Rank 1 = the layer directly above the rank 0 core kernel in `build.zig`. Every
module below is **CLEANED** (audited, with actions done or deliberately triaged).

---

## `audio/mixer.zig` (947 lines, rank 1)

- **Does:** Real-time stereo mixer driven by the CoreAudio render callback. Each
  callback it refreshes the listener pose from the latest published snapshot,
  drains the SPSC `event_ring` into a fixed 64-slot voice pool (with
  priority-based voice stealing), mixes every active voice's `.rodata` PCM into
  an interleaved f32 buffer, and hard-clips the result.
- **Interface:** Pub consts `MAX_HEAR_DIST_M` (32.0), `PER_VOICE_GAIN_CEILING`
  (0.9). Pub `Voice` extern struct, layout-pinned by a `comptime` `@sizeOf == 16`
  / `@alignOf == 4` block (L133). Pub `Mixer` struct (voice pool + borrowed
  `*const Snapshots` + `*AudioEventRing` + diagnostic counters). Pub fns:
  `initInPlace` (L215–243, `void`, `noinline` per rule 14), `process` (L260–270,
  `void`), `activeVoiceCount` (L541–548, `u32`). All private helpers return
  simple types — `allocVoice` (`?u32`, justified "found a slot"),
  `voicePanFromEvent`→private `PanGain{l,r}`, `voiceDistanceFromEvent` (`f32`).
  No function exceeds the rule-5 70-line cap (largest is `voicePanFromEvent` ~34,
  `startVoice` ~31).
- **Used by:** `platform/coreaudio.zig` (`audio_mixer.process` in
  `renderCallback`, `Mixer` type, wired via `coreaudio.initInPlace`); `engine.zig`
  (`Mixer`, `initInPlace`); `engine/diagnostics.zig` (`activeVoiceCount` plus
  direct reads of `events_by_sound_id`/`last_voice_*`); `main.zig` test
  aggregator. `Voice`, `MAX_HEAR_DIST_M`, and `PER_VOICE_GAIN_CEILING` have no
  external importer.
- **Cleanup:**
  - [x] (rule 3, M) **Broad assertion-density gap across the helper fan-out.**
        `initInPlace` (L215), `updateListener` (L284), `drainEvents` (L308),
        `voiceDistanceFromEvent` (L362), `allocVoice` (L378), `voicePanFromEvent`
        (L417), `limitOutput` (L523), and `activeVoiceCount` (L541) carry **zero**
        runtime asserts; `startVoice` (L325) and `mixVoices` (L474) carry one.
        Only `process` and `mixOneVoice` meet the 2-assert floor. Add post-state
        asserts (e.g. `initInPlace`: all voices `VOICE_FREE` + counters zero;
        `allocVoice`: returned `idx < MAX_SOUND_VOICES`; `activeVoiceCount`:
        `n <= MAX_SOUND_VOICES`). **Done:** added post-state/bound asserts to
        `initInPlace`, `updateListener`, `drainEvents`, `voiceDistanceFromEvent`,
        `allocVoice`, `limitOutput`, and `activeVoiceCount`.
  - [x] (rule 11, S) `voicePanFromEvent` (L417) clamps `azimuth_dot` to `[-1,1]`
        and `dist_gain` to `[0,∞)` but never asserts the post-conditions; add
        `assert(azimuth_dot >= -1.0); assert(azimuth_dot <= 1.0); assert(dist_gain >= 0.0)`
        to pin the invariant the equal-power refinement will later depend on.
        **Done:** added the three post-clamp asserts.
  - [x] (rule 3/11, S) `mixOneVoice` (L487) reads `pcm[cursor + i]` for
        `i < to_mix` but only asserts `cursor <= pcm_len`; add the paired
        read-side bound `assert(cursor + to_mix <= sound.pcm_len)` before the
        loop to match the `cursor = 0` write in `startVoice`. **Done:** added the
        paired read-side bound.
  - [x] (rule 11, S) `startVoice`'s `if (ev.sound_id < limits.MAX_SOUND_IDS)`
        (L349) has no `else` — the diagnostic increment is silently skipped for
        an out-of-range id while `sounds.lookup` still resolves it to silence.
        Assert the negative space (the producer should never emit
        `sound_id >= MAX_SOUND_IDS`) rather than leaving it implicit.
        **Done:** replaced the bare `if` guard with a positive-form
        `assert(ev.sound_id < MAX_SOUND_IDS)`.
  - [x] (rule 10, S) Drop `pub` from `Voice`, `MAX_HEAR_DIST_M`, and
        `PER_VOICE_GAIN_CEILING` — none is imported outside this file (only the
        inline ABI test names `Voice`). Confirms the public surface is `Mixer` +
        `initInPlace` + `process` + `activeVoiceCount`. **Done:** grep-confirmed
        no external importer; dropped `pub` from all three.
  - [x] (rule 16, S) Header reads "Phase 7 Pass 7.5 (refactored 7.5.1)" and a
        test is named "…(the 7.5.1 fix)" (L850); these roadmap-relative phase tags
        will drift. Reword the header to describe what the module _exports_ and
        _does_, not which pass produced it. **Done:** retitled the header and the
        "7.5.1 fix" test name. (`mixVoices` still carries one assert — not on the
        audit list, noted for a future pass.)
  - (Note OK: rule 20) The hot mix loop is already a textbook rule-20 leaf:
    `mixOneVoice` takes primitives (`*Voice`, `[*]f32`, `u32`) and hoists
    `gl`/`gr`/`pcm`/`cursor` into locals before the inner `while`;
    `zeroOutput`/`limitOutput` are `inline` leaves. No extraction needed.
  - (Note OK: rule 2/4/21) Zero allocation on the callback path; every loop
    bound is `MAX_SOUND_VOICES`, `frames`, or `out.len` (asserted
    `== frames*2 <= AUDIO_BUFFER_FRAMES*2`). `zeroOutput` `@memset`s the whole
    buffer before additive mixing, so unfilled tail frames stay silent (no
    buffer bleed).
  - (Note OK: rule 24) ~595 production lines — **under** the split threshold; no
    `*_test.zig` split needed.
- **Status:** CLEANED

## `audio/event_ring.zig` (478 lines, rank 1)

- **Does:** Lock-free single-producer/single-consumer ring that decouples the
  sim tick (producer) from the CoreAudio callback (consumer). Uses two monotonic
  `u64` sequence counters (`write_seq`/`read_seq`, each on its own 64-byte cache
  line) so `write_seq - read_seq` is the exact pending count and `seq & Mask` is
  the slot index.
- **Interface:** Pub consts `Capacity` (= `limits.AUDIO_EVENT_RING_CAPACITY`),
  `Mask` (= `Capacity - 1`), both with a `comptime` power-of-two assert (L96).
  Pub `AudioEventRing` struct, size-pinned by a `comptime` range assert +
  `@alignOf >= 64` (L144). Pub fns: `initInPlace` (L165–182, `void`, `noinline`),
  `push` (L197–215, `bool` — drop signal, callers may ignore), `pendingCount`
  (L220–225, `u64`), `drain` (L245–272, `u32`, comptime callback last per rule 9),
  `tryConsume` (L278–286, `?AudioEvent`). All bodies well under the 70-line cap.
- **Used by:** `engine.zig` (`AudioEventRing`, `initInPlace`); `sim/tick.zig`
  (`push` in `pushAudioEvents`); `audio/mixer.zig` (`AudioEventRing`, `drain`);
  `engine/diagnostics.zig` (`Capacity`, `pendingCount`, `overruns_total` field);
  `bench/soak_peer.zig` (`AudioEventRing`, `initInPlace`, `Capacity`,
  `tryConsume`); `sim/replay.zig` and `sim/tick_test.zig` (`AudioEventRing`,
  `initInPlace`); `main.zig` test aggregator.
- **Cleanup:**
  - [x] (rule 10, S) `Mask` is `pub` but has no external importer — only
        `push`/`drain`/`tryConsume` inside this file consume it. Demote to a
        private const (`Capacity` _is_ used externally, so keep it `pub`).
        **Done:** grep-confirmed in-file only; demoted `Mask` to private.
  - [x] (rule 3, S) `push` (L197), `pendingCount` (L220), and `tryConsume`
        (L278) each carry exactly one runtime assert (`w >= r`), one short of the
        rule-3 floor. Add a paired bound — e.g. in `push`,
        `assert((w & Mask) < Capacity)` documenting the slot index is in-range
        before the store; in `tryConsume`, the same on the read. **Done:** added
        slot-index/pending bounds to `push`, `pendingCount`, and `tryConsume`.
  - [x] (rule 16, S) Header "What this fixes" narrates "Pass 7.5 stored audio
        events directly inside `WorldSnapshot`…" — a changelog of a dead phase
        rather than a statement of the module's contract. Keep the (excellent)
        SPSC/ordering rationale; trim the pass-number archaeology per rule 16.
        **Done:** retitled the section and stripped the pass-number archaeology;
        kept the SPSC/ordering rationale and diagram.
  - (Note OK: rule 3/11) The **head/tail SPSC invariant is well covered**:
    `w >= r` is asserted on every entry point (`push`, `pendingCount`, `drain`,
    `tryConsume`), `initInPlace` asserts both counters are 0 post-init, and
    `drain` bounds its loop with `assert(n < Capacity)` (rule 4) stated
    positively. The `.acquire`/`.release` pairing is correct and documented at
    each store/load.
  - (Note OK: rule 21) `initInPlace` explicitly `std.mem.zeroes`-fills every slot
    so a (SPSC-impossible) torn read returns the `sound_id == 0` silence
    sentinel, not garbage.
  - (Note OK: rule 15) `u64` counters are a deliberate, documented choice (never
    wrap at any plausible event rate); slot index narrows via
    `@intCast(seq & Mask)`. No `usize` on the cross-thread path.
  - (Note OK: rule 24) ~314 production lines — **under** threshold; no split
    needed.
- **Status:** CLEANED

## `audio/synth.zig` (393 lines, rank 1)

- **Does:** `comptime`-only PCM synthesis primitives. Oscillators
  (`square`/`sine`/`noise`), a linear AD `envelope`, and the `mix`
  combinator all return fixed-size `[N]i16` arrays that land in `.rodata`, so
  "loading" a sound at runtime costs nothing. All outputs are pure functions of
  comptime inputs (deterministic, byte-identical across builds per PLAN decision
  11). (Post-cleanup: the unused `concat` combinator was deleted.)
- **Interface:** Pub fns: `samplesFor` (`u32`), `square`, `sine`, `noise`,
  `envelope`, `mix` — the oscillator/combinator set returns
  `[samplesFor(d)]i16` / `[a.len]i16`. Pub `EnvelopeOpts` struct
  (ms-suffixed times + `[0,1]` gains, with defaults). Private
  `inline envelopeGain` (L240–257) leaf. All under the 70-line cap (largest
  `envelope` ~43).
- **Used by:** `audio/sounds.zig` only (`samplesFor`, `square`, `sine`, `noise`,
  `mix`, `envelope`, `EnvelopeOpts`); `main.zig` test aggregator.
- **Cleanup:**
  - [x] (rule 1/10, S) `concat` (L266) has **zero production callers** — only its
        own inline test exercises it (`sounds.zig` layers via `mix`, never
        `concat`). **Done (deleted):** removed `concat` and its inline test per
        the user directive "if it's not called, we delete it."
  - [x] (rule 16, S) Header is tagged "Phase 7 Pass 7.5"; the "Why mono i16…" /
        "Why i16 not i8" rationale is great and should stay, but the pass number
        will drift — restate as the module's standing contract. **Done:** stripped
        the pass tag from the title; the rationale sections were already standing
        contract and were kept.
  - [x] (rule 3, S) `envelopeGain` (L240) is a branch-heavy leaf with no asserts.
        Given it is pure comptime gain math this is borderline, but a
        `assert(attack_frames <= decay_start)` (the precondition `envelope`
        already computes at L222) restated here would document the surprising
        ordering invariant per rule 3. **Done:** added
        `assert(attack_frames <= decay_start)` and a peak-gain bound.
  - (Note OK: rule 2) Everything is `comptime` producing `.rodata` — no runtime
    allocation possible; init-time-only by construction.
  - (Note OK: rule 3/21) Input validation is dense and comptime: `samplesFor`
    asserts duration `>0`, `<=2.0s`, and `<= MAX_SOUND_DURATION_SAMPLES`;
    `square`/`sine`/`noise`/`envelope` assert `freq < Nyquist` and gains in
    `[0,1]`; `square`/`noise`/`envelope`/`mix` all saturate to
    `±32767`/`-32768` rather than wrapping (rule 21). `@setEvalBranchQuota` is
    set on every loop.
  - (Note OK: rule 19) `EnvelopeOpts` has field defaults but every call site in
    `sounds.zig` spells out all four fields explicitly.
  - (Note OK: rule 24) ~303 production lines — **under** threshold.
- **Status:** CLEANED

## `audio/sounds.zig` (339 lines, rank 1)

- **Does:** The comptime-baked sound table indexed by `SOUND_ID_*`. Bakes five
  PCM blobs (silence, fire, impact, hit-body, hit-head) into `.rodata` via
  `synth`, wraps each in a `Sound{pcm_ptr, pcm_len, gain}` row, and exposes a
  bounds-checked `lookup` that falls back to the slot-0 silence sentinel for any
  out-of-range id.
- **Interface:** Pub `Sound` extern struct (ABI-pinned by `comptime`
  `@sizeOf == 16` / `@alignOf == 8`). Pub `sounds: [MAX_SOUND_IDS]Sound` table.
  Pub `lookup` (`inline fn`, `*const Sound`) — hot path, returns silence on OOB.
  Pub `totalBytes` (`u32`, init/banner-time scan). No function near the 70-line
  cap.
- **Used by:** `audio/mixer.zig` (`lookup`, and `Sound` via its return) on the
  per-voice hot path; `engine/diagnostics.zig` (`totalBytes` in the startup
  banner); `main.zig` test aggregator. The `sounds` table itself has no external
  importer (internal + tests only).
- **Cleanup:**
  - [x] (rule 3, S) `lookup` (the one hot-path export, called per voice in
        `startVoice`/`mixOneVoice`) handles its negative space with an early
        `return &sounds[0]` but carries no assert. Add the positive counterpart
        of `assert(sound_id < limits.MAX_SOUND_IDS)` as a paired post-condition
        (e.g. `assert(result.pcm_len > 0)`) so a future zero-length blob trips
        here rather than in the mixer's `remaining` subtraction. **Done:**
        rewrote `lookup` to positive form with `assert(index < MAX_SOUND_IDS)`
        and the paired post-condition `assert(result.pcm_len > 0)`.
  - [x] (rule 10, S) `sounds` is `pub` but only read inside this file and its
        tests (consumers go through `lookup`/`totalBytes`). Consider demoting to
        private unless the table is intentionally exposed for tooling.
        **Done:** grep-confirmed in-file/tests only; demoted `sounds` to private.
  - [x] (rule 16, S) Header tagged "Phase 7 Pass 7.5" and the body references
        "Hit-feedback #2", "Phase 8 may stream…", and
        `weapons.retargetHostHitConfirm` plumbing — the domain rationale is
        valuable but the phase/pass tags will drift (rule 16). **Done:** stripped
        the phase/pass tags and the "Hit-feedback #2"/"Phase 8 may stream" tags;
        kept the domain rationale and the reserved silence slots 5–7.
  - (Note OK: rule 1/4) Reserved slots 5–7 are silence placeholders for
    step/jump/death cues, explicitly documented as forward scaffolding sized by
    `MAX_SOUND_IDS = 8`; not dead code. `MAX_SOUND_DURATION_SAMPLES` gates every
    blob's `.rodata` cost at comptime via `samplesFor`.
  - (Note OK: rule 2/21) All PCM is comptime `.rodata` (no runtime alloc/IO);
    slot 0 = silence guarantees a torn/OOB read is audibly silent, not
    catastrophic. `Sound` ABI is pinned for the documented future wire-streaming
    case.
  - (Note OK: rule 24) ~229 production lines — **under** threshold.
- **Status:** CLEANED

## `audio/steps.zig` (rank 1)

- **Does:** Works out footsteps, jumps, landings and lift rides from the snapshots a machine draws, and pushes them to the mixer's ring. Nothing crosses the network, so clients hear everyone they see. Own steps have a separate, quieter sound.
- **Interface:** `Steps` with `initInPlace` and `listen(world, updrafts, ring)`, called once a frame on the simulation's thread.
- **Used by:** `engine.zig` and `engine/frame_loop.zig`.

The mixer varies the pitch of shots, impacts and steps a little on every playing (`sounds.pitchSpread`). Tones with a meaning, such as a headshot, never vary.
