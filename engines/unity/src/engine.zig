//! Unity's engine calls the plugin uses, found by name. They're the same functions under Mono and
//! IL2CPP, since they're Unity's own. Only call them on the game's main thread.

const std = @import("std");
const sdk = @import("wraith_sdk");

const W = sdk.api.wraith;
const log = sdk.log.scoped(.unity);
const Vec3 = sdk.math.Vec3;
const Quat = sdk.math.Quat;
const Mat4 = sdk.math.Mat4;

/// A C# object, like a `Camera` or a `Transform`.
pub const Object = opaque {};

pub const Engine = struct {
    main_camera: *const fn () callconv(.c) ?*Object,
    transform: *const fn (*Object) callconv(.c) ?*Object,
    get_position: *const fn (*Object, *Vec3) callconv(.c) void,
    set_position: *const fn (*Object, *const Vec3) callconv(.c) void,
    get_rotation: *const fn (*Object, *Quat) callconv(.c) void,
    set_rotation: *const fn (*Object, *const Quat) callconv(.c) void,
    /// Vertical, in degrees
    get_fov: *const fn (*Object) callconv(.c) f32,
    set_fov: *const fn (*Object, f32) callconv(.c) void,
    frame_count: *const fn () callconv(.c) i32,
    /// Unity's, read as tuft's row-vector matrices
    world_to_camera: *const fn (*Object, *Mat4) callconv(.c) void,
    projection: *const fn (*Object, *Mat4) callconv(.c) void,
    local_to_world: *const fn (*Object, *Mat4) callconv(.c) void,

    /// Each one's class, then its names, newest first. Unity before 2019 had `INTERNAL_` ones.
    const names = .{
        .main_camera = .{ "UnityEngine.Camera", "get_main" },
        .transform = .{ "UnityEngine.Component", "get_transform" },
        .get_position = .{ "UnityEngine.Transform", "get_position_Injected", "INTERNAL_get_position" },
        .set_position = .{ "UnityEngine.Transform", "set_position_Injected", "INTERNAL_set_position" },
        .get_rotation = .{ "UnityEngine.Transform", "get_rotation_Injected", "INTERNAL_get_rotation" },
        .set_rotation = .{ "UnityEngine.Transform", "set_rotation_Injected", "INTERNAL_set_rotation" },
        .get_fov = .{ "UnityEngine.Camera", "get_fieldOfView" },
        .set_fov = .{ "UnityEngine.Camera", "set_fieldOfView" },
        .frame_count = .{ "UnityEngine.Time", "get_frameCount" },
        .world_to_camera = .{ "UnityEngine.Camera", "get_worldToCameraMatrix_Injected", "INTERNAL_get_worldToCameraMatrix" },
        .projection = .{ "UnityEngine.Camera", "get_nonJitteredProjectionMatrix_Injected", "INTERNAL_get_nonJitteredProjectionMatrix", "get_projectionMatrix_Injected", "INTERNAL_get_projectionMatrix" },
        .local_to_world = .{ "UnityEngine.Transform", "get_localToWorldMatrix_Injected", "INTERNAL_get_localToWorldMatrix" },
    };

    /// Blocks while the game's runtime looks, so not on the render thread.
    pub fn find(managed: W.Managed, missing: *[]const u8) !Engine {
        return findCalls(Engine, names, managed, missing);
    }
};

/// Fills each of `T`'s function pointer fields from `names`, which has the same fields, each the
/// class then its names, newest first. `missing` says which wasn't there. Unity 6's engine calls take
/// objects' native pointers, so there `_Injected` ones get those, and ones that aren't engine calls
/// anymore go through Unity's C# method of the name, which takes C# objects as the call did.
pub fn findCalls(comptime T: type, comptime names: anytype, managed: W.Managed, missing: *[]const u8) !T {
    const b = try bindingsOf(managed);
    var out: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field, F| {
        const want = @field(names, field);
        @field(out, field) = inline for (1..want.len) |i| {
            if (callFor(F, T, field, b, managed, want[0], want[i])) |f| break f;
        } else {
            missing.* = want[0] ++ "::" ++ want[1];
            return error.MissingEngineCall;
        };
    }
    return out;
}

/// Like `findCalls`, for `T`'s optional fields, which stay null for calls this Unity hasn't got.
pub fn findOptionalCalls(comptime T: type, comptime names: anytype, managed: W.Managed) T {
    var out: T = .{};
    const b = bindingsOf(managed) catch return out;
    inline for (@typeInfo(T).@"struct".field_names) |field| {
        const want = @field(names, field);
        const F = @typeInfo(@FieldType(T, field)).optional.child;
        @field(out, field) = inline for (1..want.len) |i| {
            if (callFor(F, T, field, b, managed, want[0], want[i])) |f| break f;
        } else null;
    }
    return out;
}

/// How engine calls take Unity objects, and how compiled C# methods are called.
const Bindings = struct {
    /// Unity 6's: objects as native pointers.
    native_objects: bool,
    /// IL2CPP's compiled methods take their `MethodInfo` last.
    method_info: bool,
    /// Where `UnityEngine.Object` keeps its native object.
    cached_ptr: usize,
};

var bindings: ?Bindings = null;

/// Unity 6's: engine calls take objects' native pointers, and `_Injected` ones take strings as spans.
pub fn nativeObjects(managed: W.Managed) bool {
    const b = bindingsOf(managed) catch return false;
    return b.native_objects;
}
var bindings_lock: sdk.atomic.SpinLock = .{};

fn bindingsOf(managed: W.Managed) !Bindings {
    bindings_lock.lock();
    defer bindings_lock.unlock();
    if (bindings) |b| return b;
    const b: Bindings = .{
        .native_objects = if (managed.icall("UnityEngine.Camera", "get_main_Injected")) |_| true else |_| false,
        .method_info = managed.runtimeKind() == .il2cpp,
        .cached_ptr = managed.fieldOffset("UnityEngine.Object", "m_CachedPtr") catch return error.MissingEngineCall,
    };
    native_cached_ptr = b.cached_ptr;
    if (b.native_objects) log.debug("Unity 6's bindings: objects go to engine calls as native pointers, and calls that aren't the engine's anymore go through C#", .{});
    bindings = b;
    return b;
}

/// `name` as an `F`, or null if this Unity hasn't got it.
fn callFor(comptime F: type, comptime T: type, comptime field: []const u8, b: Bindings, managed: W.Managed, class: []const u8, comptime name: []const u8) ?F {
    const injected = comptime std.mem.endsWith(u8, name, "_Injected");
    if (managed.icall(class, name)) |at| {
        if (!b.native_objects or !injected) return @ptrFromInt(at);
        const A = NativeSelf(F, T, field);
        A.target = at;
        return &A.call;
    } else |_| {}
    // Before Unity 6 every call's an engine call, and an `_Injected` one has no C# method of its name
    if (!b.native_objects or injected) return null;
    const at = methodFor(F, managed, class, name) orelse return null;
    if (!b.method_info) return @ptrFromInt(at);
    const A = WithMethodInfo(F, T, field);
    A.target = at;
    return A.call();
}

/// The compiled C# method `class.name` that takes what `F` does: `F`'s first parameter is `this`
/// for an instance method.
fn methodFor(comptime F: type, managed: W.Managed, class: []const u8, name: []const u8) ?usize {
    const n = paramsOf(F).len;
    const methods = managed.methods(class) catch return null;
    const count: i32 = for (methods) |m| {
        if (!std.mem.eql(u8, m.name, name)) continue;
        if (m.is_static and m.params.len == n) break @intCast(n);
        if (!m.is_static and n > 0 and m.params.len == n - 1) break @intCast(n - 1);
    } else return null;
    return managed.findMethod(class, name, count) catch null;
}

fn paramsOf(comptime F: type) []const ?type {
    return @typeInfo(@typeInfo(F).pointer.child).@"fn".param_types;
}

fn returnOf(comptime F: type) type {
    return @typeInfo(@typeInfo(F).pointer.child).@"fn".return_type.?;
}

/// `UnityEngine.Object.m_CachedPtr`'s offset, for the adapters.
var native_cached_ptr: usize = 0;

/// An object's native pointer. 0 once Unity's destroyed it.
fn nativeOf(object: *Object) usize {
    return @as(*const usize, @ptrFromInt(@intFromPtr(object) + native_cached_ptr)).*;
}

/// A Unity 6 `_Injected` call, which takes the object's native pointer, then a struct.
fn NativeSelf(comptime F: type, comptime T: type, comptime field: []const u8) type {
    const P = paramsOf(F);
    const R = returnOf(F);
    if (P.len != 2) @compileError(@typeName(T) ++ "." ++ field ++ ": an _Injected call takes the object then a struct");
    return struct {
        // Captured, so each call gets its own struct and `target`, not one per function type
        const owner = T;
        const which = field;
        var target: usize = 0;
        const Real = *const fn (usize, P[1].?) callconv(.c) R;

        fn call(self: P[0].?, value: P[1].?) callconv(.c) R {
            const real: Real = @ptrFromInt(target);
            return real(nativeOf(self), value);
        }
    };
}

/// An IL2CPP compiled method, which takes its `MethodInfo` after the rest. Null does for these.
fn WithMethodInfo(comptime F: type, comptime T: type, comptime field: []const u8) type {
    const P = paramsOf(F);
    const R = returnOf(F);
    const Info = ?*const anyopaque;
    return struct {
        // Captured, so each call gets its own struct and `target`, not one per function type
        const owner = T;
        const which = field;
        var target: usize = 0;

        fn arg(comptime i: usize) type {
            return P[i].?;
        }

        fn call() F {
            return switch (P.len) {
                0 => &struct {
                    fn f() callconv(.c) R {
                        return @as(*const fn (Info) callconv(.c) R, @ptrFromInt(target))(null);
                    }
                }.f,
                1 => &struct {
                    fn f(a: arg(0)) callconv(.c) R {
                        return @as(*const fn (arg(0), Info) callconv(.c) R, @ptrFromInt(target))(a, null);
                    }
                }.f,
                2 => &struct {
                    fn f(a: arg(0), b: arg(1)) callconv(.c) R {
                        return @as(*const fn (arg(0), arg(1), Info) callconv(.c) R, @ptrFromInt(target))(a, b, null);
                    }
                }.f,
                3 => &struct {
                    fn f(a: arg(0), b: arg(1), c: arg(2)) callconv(.c) R {
                        return @as(*const fn (arg(0), arg(1), arg(2), Info) callconv(.c) R, @ptrFromInt(target))(a, b, c, null);
                    }
                }.f,
                4 => &struct {
                    fn f(a: arg(0), b: arg(1), c: arg(2), d: arg(3)) callconv(.c) R {
                        return @as(*const fn (arg(0), arg(1), arg(2), arg(3), Info) callconv(.c) R, @ptrFromInt(target))(a, b, c, d, null);
                    }
                }.f,
                7 => &struct {
                    fn f(a: arg(0), b: arg(1), c: arg(2), d: arg(3), e: arg(4), g: arg(5), h: arg(6)) callconv(.c) R {
                        return @as(*const fn (arg(0), arg(1), arg(2), arg(3), arg(4), arg(5), arg(6), Info) callconv(.c) R, @ptrFromInt(target))(a, b, c, d, e, g, h, null);
                    }
                }.f,
                else => @compileError("add an adapter for this many parameters"),
            };
        }
    };
}

const testing = std.testing;

/// A C# object: header, then `m_CachedPtr`.
const FakeObject = extern struct { header: [2]usize = .{ 0, 0 }, native: usize };

const Seen = struct {
    var last_native: usize = 0;
    var last_info: ?*const anyopaque = @ptrFromInt(1);

    fn getPosition(native: usize, out: *Vec3) callconv(.c) void {
        out.* = .{ .x = 1 };
        last_native = native;
    }

    fn getLocalPosition(native: usize, out: *Vec3) callconv(.c) void {
        out.* = .{ .x = 2 };
        last_native = native;
    }

    fn childCount(_: *Object, info: ?*const anyopaque) callconv(.c) i32 {
        last_info = info;
        return 3;
    }
};

test "each call gets its own adapter, handing on the object's native pointer" {
    native_cached_ptr = @offsetOf(FakeObject, "native");
    const F = *const fn (*Object, *Vec3) callconv(.c) void;
    const Position = NativeSelf(F, Engine, "get_position");
    const Local = NativeSelf(F, Engine, "get_local_position");
    // The same function type, but not one shared `target`
    try testing.expect(Position != Local);
    Position.target = @intFromPtr(&Seen.getPosition);
    Local.target = @intFromPtr(&Seen.getLocalPosition);

    var object: FakeObject = .{ .native = 0x1234 };
    var v: Vec3 = .{};
    Position.call(@ptrCast(&object), &v);
    try testing.expectEqual(1, v.x);
    try testing.expectEqual(0x1234, Seen.last_native);
    Local.call(@ptrCast(&object), &v);
    try testing.expectEqual(2, v.x);
}

test "IL2CPP methods get a null MethodInfo" {
    const F = *const fn (*Object) callconv(.c) i32;
    const A = WithMethodInfo(F, Engine, "child_count");
    A.target = @intFromPtr(&Seen.childCount);
    var object: FakeObject = .{ .native = 1 };
    try testing.expectEqual(3, A.call()(@ptrCast(&object)));
    try testing.expectEqual(null, Seen.last_info);
}
