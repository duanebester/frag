//! CoreAudio AudioUnit (HAL output) bindings for gooey3 — Pass 7.5.
//!
//! Hand-rolled per CLAUDE rule 12 (zero dependencies). The macOS
//! audio API is C-only — `AudioUnit` is a typedef for `void*` —
//! so we bind it the same way `clock.zig` binds `mach_absolute_time`:
//! a thin set of `extern "c" fn` declarations and FFI-safe structs
//! that match the C ABI exactly.
//!
//! Why HAL output (`kAudioUnitSubType_HALOutput`)
//! ----------------------------------------------
//! It's the only output AU on modern macOS that supports a
//! callback-driven format we choose. `kAudioUnitSubType_DefaultOutput`
//! also works but reads device-default sample rate / format which
//! varies across hardware (USB DACs at 96 kHz, AirPods at 44.1 kHz).
//! HAL output lets us pin to 48 kHz / 256-frame buffers / interleaved
//! stereo f32 — and CoreAudio handles the on-the-fly conversion to
//! whatever the actual device wants. Phase 7 needs predictability;
//! Phase 8+ can revisit if a different output AU lowers latency.
//!
//! Threading model
//! ---------------
//! The audio render callback runs on a real-time thread the OS HAL
//! creates and owns. We never spawn it ourselves. The thread has
//! `QOS_CLASS_USER_INTERACTIVE` priority by default. The callback's
//! deadline is `AUDIO_BUFFER_FRAMES / AUDIO_SAMPLE_RATE` = 256 / 48 000
//! ≈ 5.33 ms. Missing the deadline causes an audible glitch (the
//! HAL fills the missed buffer with zero), not a crash.
//!
//! Inside the callback we:
//!   * Allocate nothing.
//!   * Take no locks.
//!   * Never call into AppKit / Metal.
//!   * Return within 5 ms even at peak voice count.
//!
//! References
//! ----------
//! * Apple "Audio Unit Programming Guide" (2014).
//! * `<AudioUnit/AudioUnit.h>` and `<AudioToolbox/AudioToolbox.h>`
//!   from the macOS SDK.
//! * `man 3 AudioUnit` — sparse but cross-checks types.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");
const audio_mixer = @import("../audio/mixer.zig");

comptime {
    assert(builtin.target.os.tag == .macos);
    assert(builtin.target.cpu.arch == .aarch64);
}

// =============================================================================
// FFI types — `<CoreAudio/AudioHardware.h>` + `<AudioUnit/AudioUnit.h>`
// =============================================================================

const OSStatus = i32;
const noErr: OSStatus = 0;

/// `AudioUnit` is a typedef for `OpaqueAudioComponentInstance *`.
/// We treat it as an opaque pointer, exactly like `objc.Id`.
const AudioUnit = ?*anyopaque;
const AudioComponent = ?*anyopaque;
const AudioComponentInstance = AudioUnit;

const FourCC = u32;

inline fn fourcc(comptime s: *const [4:0]u8) FourCC {
    // Big-endian packing — matches Apple's `'aufx'` literal style.
    return (@as(u32, s[0]) << 24) |
        (@as(u32, s[1]) << 16) |
        (@as(u32, s[2]) << 8) |
        (@as(u32, s[3]));
}

const kAudioUnitType_Output: FourCC = fourcc("auou");
const kAudioUnitSubType_HALOutput: FourCC = fourcc("ahal");
const kAudioUnitSubType_DefaultOutput: FourCC = fourcc("def ");
const kAudioUnitManufacturer_Apple: FourCC = fourcc("appl");

const kAudioOutputUnitProperty_EnableIO: u32 = 2003;
const kAudioOutputUnitProperty_CurrentDevice: u32 = 2000;
const kAudioUnitProperty_StreamFormat: u32 = 8;
const kAudioUnitProperty_SetRenderCallback: u32 = 23;
const kAudioUnitProperty_MaximumFramesPerSlice: u32 = 14;

const kAudioUnitScope_Global: u32 = 0;
const kAudioUnitScope_Input: u32 = 1;
const kAudioUnitScope_Output: u32 = 2;

const kOutputBus: u32 = 0;
const kInputBus: u32 = 1;

// HAL system-object properties used to discover the default output
// device. HALOutput is *not* auto-routed (unlike DefaultOutput);
// without a `CurrentDevice` set, `AudioOutputUnitStart` returns
// `noErr` but no thread is ever attached and our render callback
// never fires — the silent-failure mode that produced this fix.
//
// `kAudioObjectSystemObject` is a magic AudioObjectID (== 1) that
// owns process-wide HAL settings. The `Default Output Device`
// property on it is the system-default output, which is what the
// user expects "play sound" to mean.
const kAudioObjectSystemObject: u32 = 1;
const kAudioHardwarePropertyDefaultOutputDevice: FourCC = fourcc("dOut");
const kAudioObjectPropertyScopeGlobal: FourCC = fourcc("glob");
// `kAudioObjectPropertyElementMain` (== 0) was renamed from
// `kAudioObjectPropertyElementMaster` in macOS 12; both have value
// 0, so plain `0` is forward+backward compatible.
const kAudioObjectPropertyElementMain: u32 = 0;

const AudioDeviceID = u32;

/// `AudioObjectPropertyAddress` — the (selector, scope, element)
/// triple that names a HAL property. Layout pinned by the C ABI;
/// `AudioObjectGetPropertyData` reads four bytes for each field.
const AudioObjectPropertyAddress = extern struct {
    mSelector: FourCC,
    mScope: FourCC,
    mElement: u32,
};

/// `AudioComponentDescription` — the lookup key for `AudioComponentFindNext`.
const AudioComponentDescription = extern struct {
    componentType: FourCC,
    componentSubType: FourCC,
    componentManufacturer: FourCC,
    componentFlags: u32,
    componentFlagsMask: u32,
};

/// `AudioStreamBasicDescription` — the format descriptor passed to
/// `AudioUnitSetProperty(StreamFormat)`. Layout pinned by the C ABI.
const AudioStreamBasicDescription = extern struct {
    mSampleRate: f64,
    mFormatID: FourCC,
    mFormatFlags: u32,
    mBytesPerPacket: u32,
    mFramesPerPacket: u32,
    mBytesPerFrame: u32,
    mChannelsPerFrame: u32,
    mBitsPerChannel: u32,
    mReserved: u32,
};

const kAudioFormatLinearPCM: FourCC = fourcc("lpcm");
const kAudioFormatFlagIsFloat: u32 = 1 << 0;
const kAudioFormatFlagIsPacked: u32 = 1 << 3;
const kAudioFormatFlagsNativeEndian: u32 = 0; // little-endian on arm64.

/// `AudioTimeStamp` — passed to the render callback. We only inspect
/// `mSampleTime` and `mHostTime`; the rest is ignored by v1's mixer.
const AudioTimeStamp = extern struct {
    mSampleTime: f64,
    mHostTime: u64,
    mRateScalar: f64,
    mWordClockTime: u64,
    mSMPTETime: [16]u8, // SMPTETime is 16 bytes; we don't decode it.
    mFlags: u32,
    mReserved: u32,
};

/// `AudioBuffer` — one channel buffer in an `AudioBufferList`.
const AudioBuffer = extern struct {
    mNumberChannels: u32,
    mDataByteSize: u32,
    mData: ?*anyopaque,
};

/// `AudioBufferList` — variable-length tail. CoreAudio passes a
/// pointer to one of these to the render callback; we only ever
/// see one buffer (interleaved stereo means one channel-pair
/// buffer with `mNumberChannels = 2`).
const AudioBufferList = extern struct {
    mNumberBuffers: u32,
    // `mBuffers[1]` declared as a 1-element array; the caller has
    // already allocated for `mNumberBuffers` entries. v1 only
    // reads `mBuffers[0]`.
    mBuffers: [1]AudioBuffer,
};

/// `AURenderCallback` — the function pointer the AU invokes per
/// pull. C ABI; called from the audio thread.
const AURenderCallback = *const fn (
    inRefCon: ?*anyopaque,
    ioActionFlags: ?*u32,
    inTimeStamp: ?*const AudioTimeStamp,
    inBusNumber: u32,
    inNumberFrames: u32,
    ioData: ?*AudioBufferList,
) callconv(.c) OSStatus;

const AURenderCallbackStruct = extern struct {
    inputProc: AURenderCallback,
    inputProcRefCon: ?*anyopaque,
};

// =============================================================================
// FFI extern declarations
// =============================================================================

extern "c" fn AudioComponentFindNext(
    inComponent: AudioComponent,
    inDesc: *const AudioComponentDescription,
) AudioComponent;

extern "c" fn AudioComponentInstanceNew(
    inComponent: AudioComponent,
    outInstance: *AudioComponentInstance,
) OSStatus;

extern "c" fn AudioComponentInstanceDispose(
    inInstance: AudioComponentInstance,
) OSStatus;

extern "c" fn AudioUnitInitialize(inUnit: AudioUnit) OSStatus;
extern "c" fn AudioUnitUninitialize(inUnit: AudioUnit) OSStatus;

extern "c" fn AudioUnitSetProperty(
    inUnit: AudioUnit,
    inID: u32,
    inScope: u32,
    inElement: u32,
    inData: ?*const anyopaque,
    inDataSize: u32,
) OSStatus;

extern "c" fn AudioOutputUnitStart(ci: AudioUnit) OSStatus;
extern "c" fn AudioOutputUnitStop(ci: AudioUnit) OSStatus;

extern "c" fn AudioObjectGetPropertyData(
    inObjectID: u32,
    inAddress: *const AudioObjectPropertyAddress,
    inQualifierDataSize: u32,
    inQualifierData: ?*const anyopaque,
    ioDataSize: *u32,
    outData: *anyopaque,
) OSStatus;

// =============================================================================
// Backend
// =============================================================================

/// Initialisation outcome. `armed` is true iff the AU is fully
/// configured and `start` has succeeded; everything else means the
/// engine should continue with audio disabled (silence is the fail
/// mode — no panic on a missing audio device).
pub const AudioBackend = struct {
    /// AU instance handle. `null` until `initInPlace` succeeds.
    audio_unit: AudioUnit,
    /// True iff the unit started without an OSStatus error.
    armed: bool,
    /// Mixer pointer borrowed from the engine. Only the audio
    /// callback writes to mixer state; the main thread reads
    /// diagnostic counters with no synchronisation (single-writer
    /// monotonic counters).
    mixer: *audio_mixer.Mixer,
    /// Diagnostic — number of OSStatus errors seen at init. The
    /// engine's banner reports this so a "no audio on this device"
    /// regression doesn't disappear silently.
    init_errors: u32,
    /// Last OSStatus returned by AudioOutputUnitStart, for the
    /// banner. 0 (`noErr`) on the success path.
    last_status: OSStatus,
    /// Diagnostic — incremented on every entry into
    /// `renderCallback`, *before* any work happens. The main
    /// thread reads it once per second to prove that CoreAudio is
    /// actually pulling on us. If this stays at 0 after start, the
    /// AU is silently misconfigured (no thread attached). Single
    /// writer (audio thread); 64-bit aligned so torn reads are
    /// impossible on aarch64.
    callback_invocations: u64,
};

/// Initialise the backend in place. Out-pointer per CLAUDE rule
/// 13. Audio init failures are *non-fatal* — the function returns
/// successfully but with `armed = false`, and the engine plays no
/// sound. CLAUDE rule 17 (handle every error) is honoured by
/// recording the failing OSStatus into `init_errors` rather than
/// silently dropping it.
pub fn initInPlace(self: *AudioBackend, mixer: *audio_mixer.Mixer) void {
    self.* = .{
        .audio_unit = null,
        .armed = false,
        .mixer = mixer,
        .init_errors = 0,
        .last_status = noErr,
        .callback_invocations = 0,
    };

    // BISECT: temporarily using DefaultOutput instead of HALOutput
    // to pin down whether the AU pipeline is silent because of HAL
    // routing/EnableIO requirements or something deeper. DefaultOutput
    // auto-binds to the system's default device and auto-enables its
    // single output bus — simpler and known to "just work". If audio
    // plays under DefaultOutput we'll re-introduce HAL with the
    // missing EnableIO + ordering fix.
    var desc: AudioComponentDescription = .{
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_DefaultOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
        .componentFlags = 0,
        .componentFlagsMask = 0,
    };
    const comp = AudioComponentFindNext(null, &desc);
    if (comp == null) {
        std.debug.print("[audio] AudioComponentFindNext returned null; audio disabled.\n", .{});
        self.init_errors += 1;
        return;
    }

    var au: AudioUnit = null;
    self.last_status = AudioComponentInstanceNew(comp, &au);
    if (self.last_status != noErr or au == null) {
        std.debug.print("[audio] AudioComponentInstanceNew failed (status={d}); audio disabled.\n", .{self.last_status});
        self.init_errors += 1;
        return;
    }
    self.audio_unit = au;

    // BISECT step 2: re-enable StreamFormat (interleaved stereo f32),
    // still skip MaxFramesPerSlice. If the callback stops firing
    // again, StreamFormat itself is the problem and we need to
    // either query the device format and adapt, or set the format
    // differently.
    if (!configureFormat(self)) return;
    if (!installCallback(self)) return;
    if (!startUnit(self)) return;
}

/// Query the HAL for the system's default output device, then
/// bind our AU to it via `kAudioOutputUnitProperty_CurrentDevice`.
/// Required for `kAudioUnitSubType_HALOutput`; not required for
/// `DefaultOutput` (which auto-binds at the cost of format control).
///
/// Failures are non-fatal — they bump `init_errors` and leave the
/// backend disarmed (silence), per CLAUDE rule 17.
fn routeToDefaultOutputDevice(self: *AudioBackend) bool {
    assert(self.audio_unit != null);

    var device_id: AudioDeviceID = 0;
    var data_size: u32 = @sizeOf(AudioDeviceID);
    const addr: AudioObjectPropertyAddress = .{
        .mSelector = kAudioHardwarePropertyDefaultOutputDevice,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain,
    };
    self.last_status = AudioObjectGetPropertyData(
        kAudioObjectSystemObject,
        &addr,
        0,
        null,
        &data_size,
        &device_id,
    );
    if (self.last_status != noErr) {
        std.debug.print("[audio] GetPropertyData(DefaultOutputDevice) failed (status={d}); audio disabled.\n", .{self.last_status});
        self.init_errors += 1;
        return false;
    }
    // A zero device ID means "no default output configured" — a
    // legitimate state on a headless server with no audio HW. Treat
    // it as silence rather than an error.
    if (device_id == 0) {
        std.debug.print("[audio] no default output device on this system; audio disabled.\n", .{});
        return false;
    }

    self.last_status = AudioUnitSetProperty(
        self.audio_unit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &device_id,
        @sizeOf(AudioDeviceID),
    );
    if (self.last_status != noErr) {
        std.debug.print("[audio] SetProperty(CurrentDevice) failed (status={d}); audio disabled.\n", .{self.last_status});
        self.init_errors += 1;
        return false;
    }
    return true;
}

/// Configure the AU's stream format on the input scope of the
/// output bus (which is what the AU pulls from). Interleaved
/// stereo f32 at the engine's pinned sample rate.
fn configureFormat(self: *AudioBackend) bool {
    assert(self.audio_unit != null);

    const fs: f64 = @floatFromInt(limits.AUDIO_SAMPLE_RATE);
    var fmt: AudioStreamBasicDescription = .{
        .mSampleRate = fs,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat |
            kAudioFormatFlagIsPacked |
            kAudioFormatFlagsNativeEndian,
        .mBytesPerPacket = 2 * @sizeOf(f32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 2 * @sizeOf(f32),
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32,
        .mReserved = 0,
    };

    self.last_status = AudioUnitSetProperty(
        self.audio_unit,
        kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Input,
        kOutputBus,
        &fmt,
        @sizeOf(AudioStreamBasicDescription),
    );
    if (self.last_status != noErr) {
        std.debug.print("[audio] SetProperty(StreamFormat) failed (status={d}); audio disabled.\n", .{self.last_status});
        self.init_errors += 1;
        return false;
    }

    // BISECT: skip MaxFramesPerSlice for now. We'll re-add it
    // after the callback is verified to fire — then verify it
    // still fires with the cap in place.
    return true;
}

/// Install the render callback. The callback's `inRefCon` is set
/// to the backend pointer so the callback can find the mixer.
fn installCallback(self: *AudioBackend) bool {
    assert(self.audio_unit != null);

    const cb_struct: AURenderCallbackStruct = .{
        .inputProc = renderCallback,
        .inputProcRefCon = @ptrCast(self),
    };
    self.last_status = AudioUnitSetProperty(
        self.audio_unit,
        kAudioUnitProperty_SetRenderCallback,
        kAudioUnitScope_Input,
        kOutputBus,
        &cb_struct,
        @sizeOf(AURenderCallbackStruct),
    );
    if (self.last_status != noErr) {
        std.debug.print("[audio] SetProperty(RenderCallback) failed (status={d}); audio disabled.\n", .{self.last_status});
        self.init_errors += 1;
        return false;
    }
    return true;
}

/// Initialise + start the AU. Once `Start` returns, the OS HAL
/// thread begins pulling on the callback at the buffer cadence.
fn startUnit(self: *AudioBackend) bool {
    assert(self.audio_unit != null);

    self.last_status = AudioUnitInitialize(self.audio_unit);
    if (self.last_status != noErr) {
        std.debug.print("[audio] AudioUnitInitialize failed (status={d}); audio disabled.\n", .{self.last_status});
        self.init_errors += 1;
        return false;
    }
    self.last_status = AudioOutputUnitStart(self.audio_unit);
    if (self.last_status != noErr) {
        std.debug.print("[audio] AudioOutputUnitStart failed (status={d}); audio disabled.\n", .{self.last_status});
        self.init_errors += 1;
        // Roll back the Initialize so resources are freed.
        _ = AudioUnitUninitialize(self.audio_unit);
        return false;
    }
    self.armed = true;
    return true;
}

/// Stop + dispose the AU. Idempotent through the `armed` flag and
/// `audio_unit == null` check, so a never-armed backend (init
/// failed) tears down safely.
pub fn deinit(self: *AudioBackend) void {
    if (self.armed) {
        _ = AudioOutputUnitStop(self.audio_unit);
        _ = AudioUnitUninitialize(self.audio_unit);
        self.armed = false;
    }
    if (self.audio_unit != null) {
        _ = AudioComponentInstanceDispose(self.audio_unit);
        self.audio_unit = null;
    }
}

// =============================================================================
// Render callback (real-time thread)
// =============================================================================

/// AU render callback. Bridges from the OS-owned audio thread into
/// the mixer. Must:
///   * Allocate nothing.
///   * Take no locks.
///   * Never log (a `print` here would block on stderr's mutex and
///     miss the 5.3 ms deadline). The diagnostic counters in
///     `mixer.events_drained_total` etc. are the audio thread's
///     only output channel for debugging.
///   * Return `noErr`.
///
/// `ioData.mBuffers[0]` is the only buffer for stereo interleaved
/// f32; the format we set in `configureFormat` makes that explicit.
fn renderCallback(
    inRefCon: ?*anyopaque,
    ioActionFlags: ?*u32,
    inTimeStamp: ?*const AudioTimeStamp,
    inBusNumber: u32,
    inNumberFrames: u32,
    ioData: ?*AudioBufferList,
) callconv(.c) OSStatus {
    _ = ioActionFlags;
    _ = inTimeStamp;
    _ = inBusNumber;

    const backend: *AudioBackend = @ptrCast(@alignCast(inRefCon orelse return noErr));
    // First thing: prove the callback ran at all. Bump *before*
    // any other work so a buggy mixer can't mask the diagnostic.
    backend.callback_invocations += 1;

    const list = ioData orelse return noErr;
    if (list.mNumberBuffers == 0) return noErr;

    const buf = &list.mBuffers[0];
    const data_ptr = buf.mData orelse return noErr;
    // Interleaved stereo f32: 2 channels per frame.
    if (buf.mNumberChannels != 2) return noErr;
    const expected_bytes: u32 = inNumberFrames * 2 * @sizeOf(f32);
    if (buf.mDataByteSize < expected_bytes) return noErr;

    // Cast the C buffer to a typed Zig slice. `mDataByteSize` is the
    // byte count CoreAudio reserved for us; we treat it as exactly
    // `inNumberFrames * 2` floats (the stream format guarantees it).
    const samples_ptr: [*]f32 = @ptrCast(@alignCast(data_ptr));
    const samples = samples_ptr[0 .. inNumberFrames * 2];

    audio_mixer.process(backend.mixer, samples, inNumberFrames);
    return noErr;
}

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "fourcc packs ASCII into a u32 in big-endian order" {
    try testing.expectEqual(@as(u32, 0x6175_6F75), fourcc("auou")); // 'auou'
    try testing.expectEqual(@as(u32, 0x6168_616C), fourcc("ahal")); // 'ahal'
    try testing.expectEqual(@as(u32, 0x6170_706C), fourcc("appl")); // 'appl'
    try testing.expectEqual(@as(u32, 0x6C70_636D), fourcc("lpcm")); // 'lpcm'
}

test "AudioStreamBasicDescription ABI is wire-compatible (40 bytes)" {
    // Apple's header pins ASBD at exactly 40 bytes on every Apple
    // platform we ship to. A silent layout drift would break the
    // SetProperty call with a kAudioUnitErr_InvalidPropertyValue.
    try testing.expectEqual(@as(usize, 40), @sizeOf(AudioStreamBasicDescription));
}

test "AudioComponentDescription ABI is wire-compatible (20 bytes)" {
    try testing.expectEqual(@as(usize, 20), @sizeOf(AudioComponentDescription));
}
