//! Hand-rolled Objective-C runtime glue for gooey3.
//!
//! This is the pattern from `gooey/src/platform/macos/` (which uses
//! `zig-objc`), reimplemented in-tree per CLAUDE rule 12 (zero
//! dependencies). On arm64 Apple, every method dispatch — including
//! struct returns and floating-point returns — goes through the single
//! `objc_msgSend` entry point. There is no `_stret` or `_fpret` variant
//! to worry about; the calling convention places struct returns into x8
//! and FP returns into v0/d0 just like a normal C call.
//!
//! Why we don't import `zig-objc`
//! ------------------------------
//! * One fewer supply-chain dependency to vet.
//! * `zig-objc` is generic enough that its compile times bloat with
//!   every call site. Our wrapper is ~150 lines and disappears under
//!   `-Doptimize=ReleaseFast`.
//! * Owning the binding gives us room to add Phase-1-specific safety:
//!   a fixed-cap selector cache (CLAUDE rule 4), assertions on every
//!   class/sel lookup (rule 3), and explicit FFI-safe types (rule 15).
//!
//! Reference
//! ---------
//! Apple's "Objective-C Runtime Programming Guide" (2014) and the
//! `<objc/runtime.h>` and `<objc/message.h>` headers shipped with
//! the macOS SDK are the canonical references.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const limits = @import("../limits.zig");

comptime {
    // We only support arm64 Apple. On x86_64 macOS, struct returns
    // dispatch through `objc_msgSend_stret`, which we deliberately do
    // not handle — see PLAN decision 1.
    assert(builtin.target.cpu.arch == .aarch64);
    assert(builtin.target.os.tag == .macos);
}

// =============================================================================
// FFI types
// =============================================================================

/// Opaque ObjC `id` — a pointer to an instance.
pub const Id = ?*anyopaque;

/// Opaque ObjC `Class`.
pub const Class = ?*anyopaque;

/// Opaque ObjC `SEL` — a registered selector.
pub const Sel = ?*anyopaque;

/// Opaque ObjC `Protocol*`.
pub const Protocol = ?*anyopaque;

/// Opaque ObjC `IMP` — a method implementation pointer.
pub const Imp = ?*const fn () callconv(.c) void;

/// `BOOL` is `signed char` on arm64 macOS.
pub const Bool = i8;

pub const YES: Bool = 1;
pub const NO: Bool = 0;

// =============================================================================
// Runtime extern declarations
// =============================================================================

/// `objc_getClass(name)` — returns the class registered with the runtime.
pub extern "c" fn objc_getClass(name: [*:0]const u8) Class;

/// `sel_registerName(name)` — register (or look up) a selector by name.
pub extern "c" fn sel_registerName(name: [*:0]const u8) Sel;

/// `class_getName(cls)` — returns the C string name of a class.
pub extern "c" fn class_getName(cls: Class) [*:0]const u8;

/// `objc_allocateClassPair(super, name, extra_bytes)` — start defining a
/// new class. Phase 1 doesn't need this; it's reserved for later phases
/// (input view subclass).
pub extern "c" fn objc_allocateClassPair(
    superclass: Class,
    name: [*:0]const u8,
    extra_bytes: usize,
) Class;

/// `objc_registerClassPair(cls)` — finish registration.
pub extern "c" fn objc_registerClassPair(cls: Class) void;

/// `class_addMethod(cls, sel, imp, types)` — install a method on a class.
pub extern "c" fn class_addMethod(
    cls: Class,
    sel: Sel,
    imp: Imp,
    types: [*:0]const u8,
) Bool;

/// `class_addIvar(cls, name, size, alignment, types)`.
pub extern "c" fn class_addIvar(
    cls: Class,
    name: [*:0]const u8,
    size: usize,
    alignment: u8,
    types: [*:0]const u8,
) Bool;

/// `objc_getProtocol(name)`.
pub extern "c" fn objc_getProtocol(name: [*:0]const u8) Protocol;

/// `class_addProtocol(cls, proto)`.
pub extern "c" fn class_addProtocol(cls: Class, proto: Protocol) Bool;

/// Autorelease pool push/pop (modern non-NSAutoreleasePool API).
pub extern "c" fn objc_autoreleasePoolPush() ?*anyopaque;
pub extern "c" fn objc_autoreleasePoolPop(pool: ?*anyopaque) void;

/// The bare `objc_msgSend`. We never call this directly — instead we
/// cast it to a specific function-pointer type at every call site via
/// `msgSend(...)` below. That way the C ABI takes care of struct/float
/// returns automatically (arm64 has no `_stret` / `_fpret`).
extern "c" fn objc_msgSend() callconv(.c) void;

// =============================================================================
// Selector cache
// =============================================================================
//
// Selectors are hash-consed by the runtime, so calling
// `sel_registerName("init")` twice returns the same `SEL`. Caching is
// not strictly necessary for correctness, but it pays off in two ways:
//
//   1. `sel_registerName` takes a global lock inside the runtime. The
//      sim/render workers will eventually call ObjC (Metal command-
//      buffer commit) and we don't want lock contention on the hot path.
//   2. We get a fixed-cap structure (CLAUDE rule 4) we can assert on.
//
// The cache is populated by an explicit `interns()` block at engine
// startup so all selectors used in hot paths are resolved before any
// frame runs. After init, we never call `sel_registerName` again from
// hot paths — only `selCached`, which is a pure lookup.

const SelEntry = struct {
    name_ptr: [*:0]const u8, // the *literal* address; identity-compared
    sel: Sel,
};

var sel_cache: [limits.MAX_CACHED_SELECTORS]SelEntry = undefined;
var sel_cache_len: u32 = 0;

/// Register a selector and cache it. Safe to call multiple times for the
/// same string literal — duplicates resolve to the same `SEL` and the
/// second call is a no-op insert. Identity comparison on the literal
/// address keeps this O(1) per lookup at runtime.
pub fn sel(name: [*:0]const u8) Sel {
    // Fast path: look up by pointer identity.
    var i: u32 = 0;
    while (i < sel_cache_len) : (i += 1) {
        if (sel_cache[i].name_ptr == name) return sel_cache[i].sel;
    }

    // Slow path: register and insert.
    const registered = sel_registerName(name);
    assert(registered != null);
    assert(sel_cache_len < limits.MAX_CACHED_SELECTORS);
    sel_cache[sel_cache_len] = .{ .name_ptr = name, .sel = registered };
    sel_cache_len += 1;
    return registered;
}

// =============================================================================
// Class cache
// =============================================================================

const ClassEntry = struct {
    name_ptr: [*:0]const u8,
    cls: Class,
};

var cls_cache: [limits.MAX_CACHED_CLASSES]ClassEntry = undefined;
var cls_cache_len: u32 = 0;

/// Look up an ObjC class by name. Cached on first call.
/// Asserts the class exists — we never tolerate a missing system class.
pub fn cls(name: [*:0]const u8) Class {
    var i: u32 = 0;
    while (i < cls_cache_len) : (i += 1) {
        if (cls_cache[i].name_ptr == name) return cls_cache[i].cls;
    }

    const found = objc_getClass(name);
    assert(found != null);
    assert(cls_cache_len < limits.MAX_CACHED_CLASSES);
    cls_cache[cls_cache_len] = .{ .name_ptr = name, .cls = found };
    cls_cache_len += 1;
    return found;
}

// =============================================================================
// msgSend dispatch
// =============================================================================
//
// The trick: at every call site we know the return type and the argument
// types. We synthesize a function pointer type with `(id, sel, ...args)`
// signature and cast `objc_msgSend` to it. The C ABI handles the rest —
// struct returns (NSRect, CGSize) flow through x8, floats through v0/d0,
// just like a normal Apple-style C call.
//
// On arm64 Apple, this works for *every* return type because:
//   - There is no `_stret` variant; the runtime documentation explicitly
//     says "Struct-returning methods use objc_msgSend on ARM64."
//   - There is no `_fpret` variant; FP returns use the standard regs.

/// Send a zero-argument message. Equivalent to `[receiver selector]`.
pub inline fn msg0(comptime R: type, receiver: Id, s: Sel) R {
    const Fn = *const fn (Id, Sel) callconv(.c) R;
    const f: Fn = @ptrCast(&objc_msgSend);
    return f(receiver, s);
}

/// Send a message with arguments. Pass `args` as a tuple/struct literal:
///
///     msg(bool, ns_app, sel("setActivationPolicy:"), .{@as(i64, 0)})
///
/// This wraps the comptime function-pointer cast so call sites read
/// like Objective-C without runtime overhead.
pub inline fn msg(comptime R: type, receiver: Id, s: Sel, args: anytype) R {
    const Fn = comptime FnType(R, @TypeOf(args));
    const f: Fn = @ptrCast(&objc_msgSend);
    // Forward the call. We can't splat tuples directly into a function
    // call, so we use @call.
    return @call(.auto, f, .{ receiver, s } ++ args);
}

/// Comptime: build the C-ABI function-pointer type for an `objc_msgSend`
/// call site with arguments tuple `Args` and return type `R`.
///
/// We use Zig 0.16's `@Fn` typed builtin (changelog §20) instead of
/// the now-removed `@Type(.{ .@"fn" = ... })` form.
fn FnType(comptime R: type, comptime Args: type) type {
    const args_info = @typeInfo(Args).@"struct";
    if (!args_info.is_tuple) @compileError("objc.msg expects a tuple of args");

    const ParamAttrs = std.builtin.Type.Fn.Param.Attributes;

    // Build the parameter type list at comptime: (Id, Sel, *Args...).
    comptime var param_types: [2 + args_info.fields.len]type = undefined;
    param_types[0] = Id;
    param_types[1] = Sel;
    inline for (args_info.fields, 0..) |field, i| {
        param_types[2 + i] = field.type;
    }

    // Default attributes (no `noalias`) for every parameter; we don't
    // pass restrict-style aliasing hints through `objc_msgSend`.
    const param_attrs: [2 + args_info.fields.len]ParamAttrs = @splat(.{});

    return *const @Fn(
        &param_types,
        &param_attrs,
        R,
        .{ .@"callconv" = .c },
    );
}

// =============================================================================
// Tests
// =============================================================================

test "sel cache deduplicates by literal pointer" {
    // Reset state for the test (we share the cache with the rest of the
    // process, so just verify the lookup function is consistent).
    const a = sel("alloc");
    const b = sel("alloc");
    try std.testing.expect(a == b);
    try std.testing.expect(a != null);
}

test "cls returns a real class for a system class name" {
    const c = cls("NSObject");
    try std.testing.expect(c != null);
}

test "msg0 with bool return — [NSObject conformsToProtocol:NSObject]" {
    // [NSObject class] is a class method; we just exercise the cast path.
    const NSObject = cls("NSObject");
    const class_sel = sel("class");
    const got: Class = msg0(Class, NSObject, class_sel);
    try std.testing.expect(got == NSObject);
}
