//! Unity's engine calls the plugin uses, found by name. Objects are `Handle`s, which each call's adapter
//! hands over the way this Unity wants. Main thread only.

const std = @import("std");
const sdk = @import("wraith_sdk");
const thunk = sdk.salamander.rt.thunk;

const W = sdk.api.wraith;
const log = sdk.log.scoped(.unity);
const Vec3 = sdk.math.Vec3;
const Quat = sdk.math.Quat;
const Mat4 = sdk.math.Mat4;
const local = sdk.mem.Memory.local;
const word = @sizeOf(usize);
const array_length = 3 * word;
const array_items = 4 * word;

/// A Unity object: its C# object before Unity 7, which doesn't move, else its `EntityId`.
pub const Handle = enum(u64) { none = 0, _ };

/// A class as engine calls take it: its `System.Type` before Unity 7, its type handle from it.
pub const TypeArg = enum(usize) { none = 0, _ };

pub const Generation = enum {
    /// Before Unity 6: C# objects
    classic,
    /// Unity 6: native objects to `_Injected` calls, C# objects to C# methods
    native,
    /// Unity 7: `EntityId`s
    entity,
};

pub const Engine = struct {
    main_camera: *const fn () callconv(.c) Handle,
    transform: *const fn (Handle) callconv(.c) Handle,
    get_position: *const fn (Handle, *Vec3) callconv(.c) void,
    set_position: *const fn (Handle, *const Vec3) callconv(.c) void,
    get_rotation: *const fn (Handle, *Quat) callconv(.c) void,
    set_rotation: *const fn (Handle, *const Quat) callconv(.c) void,
    /// Vertical, in degrees
    get_fov: *const fn (Handle) callconv(.c) f32,
    set_fov: *const fn (Handle, f32) callconv(.c) void,
    frame_count: *const fn () callconv(.c) i32,
    /// Unity's, read as tuft's row-vector matrices
    world_to_camera: *const fn (Handle, *Mat4) callconv(.c) void,
    projection: *const fn (Handle, *Mat4) callconv(.c) void,
    local_to_world: *const fn (Handle, *Mat4) callconv(.c) void,

    /// Each one's class, then its names, newest first. Unity before 2019 had `INTERNAL_` ones.
    const names = .{
        .main_camera = .{ "UnityEngine.Camera", "get_main" },
        .transform = .{ "UnityEngine.Component", "get_transform", "GetTransform" },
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

/// Every object of a class Unity has, through whichever call this Unity has for it.
pub const Finder = struct {
    of_type: ?*const fn (TypeArg, bool) callconv(.c) List = null,
    /// `FindObjectsInactive`, then `FindObjectsSortMode`
    by_type: ?*const fn (TypeArg, i32, i32) callconv(.c) List = null,

    const names = .{
        .of_type = .{ "UnityEngine.Object", "FindObjectsOfType" },
        .by_type = .{ "UnityEngine.Object", "FindObjectsByType" },
    };
    /// IL2CPP's, for when it's stripped their metadata
    pub const lists = .{ .of_type = Back.array, .by_type = Back.array };

    pub fn find(managed: W.Managed, missing: *[]const u8) !Finder {
        const f = findOptionalCalls(Finder, names, managed);
        if (f.of_type == null and f.by_type == null) {
            missing.* = "UnityEngine.Object::FindObjectsOfType";
            return error.MissingEngineCall;
        }
        return f;
    }

    /// Main thread. `deinit` what it gives.
    pub fn objects(f: Finder, t: TypeArg, include_inactive: bool) List {
        if (f.of_type) |call| return call(t, include_inactive);
        return f.by_type.?(t, @intFromBool(include_inactive), 0);
    }
};

/// Null for none.
pub fn some(h: Handle) ?Handle {
    return if (h == .none) null else h;
}

/// The game runtime's lookups, waited for. Off the game and render threads. Lists and their text go in `a`.
pub const lookup = struct {
    const rt = sdk.salamander.rt;

    /// What a lookup gave back, text and all. Its own is freed once this thread takes another.
    fn kept(comptime T: type, a: std.mem.Allocator, w: anytype) !T {
        return copied(T, a, try rt.fromWire(T, a, w));
    }

    fn copied(comptime T: type, a: std.mem.Allocator, v: T) !T {
        switch (@typeInfo(T)) {
            .pointer => |p| {
                if (p.size != .slice) return v;
                const out = try a.alloc(p.child, v.len);
                for (v, out) |x, *o| o.* = try copied(p.child, a, x);
                return out;
            },
            .@"struct" => {
                var out = v;
                inline for (@typeInfo(T).@"struct".field_names) |n| @field(out, n) = try copied(@FieldType(T, n), a, @field(v, n));
                return out;
            },
            else => return v,
        }
    }

    pub fn icall(managed: W.Managed, class: []const u8, name: []const u8) !usize {
        return sdk.tasks.wait(managed.icall(class, name));
    }

    pub fn fieldOffset(managed: W.Managed, class: []const u8, field: []const u8) !usize {
        return sdk.tasks.wait(managed.fieldOffset(class, field));
    }

    pub fn findMethod(managed: W.Managed, class: []const u8, name: []const u8, params: i32) !usize {
        return sdk.tasks.wait(managed.findMethod(class, name, params));
    }

    pub fn typeObject(managed: W.Managed, class: []const u8) !usize {
        return sdk.tasks.wait(managed.typeObject(class));
    }

    pub fn typeHandle(managed: W.Managed, class: []const u8) !usize {
        return sdk.tasks.wait(managed.typeHandle(class));
    }

    pub fn callNative(managed: W.Managed, function: usize) !usize {
        return sdk.tasks.wait(managed.callNative(function));
    }

    pub fn find(a: std.mem.Allocator, managed: W.Managed, class: []const u8) !W.Managed.Class {
        return kept(W.Managed.Class, a, try sdk.tasks.wait(managed.find(class)));
    }

    pub fn fields(a: std.mem.Allocator, managed: W.Managed, class: []const u8) ![]const W.Managed.Field {
        return kept([]const W.Managed.Field, a, try sdk.tasks.wait(managed.fields(class)));
    }

    pub fn methods(a: std.mem.Allocator, managed: W.Managed, class: []const u8) ![]const W.Managed.Method {
        return kept([]const W.Managed.Method, a, try sdk.tasks.wait(managed.methods(class)));
    }

    pub fn images(a: std.mem.Allocator, managed: W.Managed) ![]const []const u8 {
        return kept([]const []const u8, a, try sdk.tasks.wait(managed.images()));
    }
};

/// The class engine calls take, for `class_name`.
pub fn typeArg(managed: W.Managed, class_name: []const u8) !TypeArg {
    const b = try bindingsOf(managed, null);
    return @fromBackingInt(@intCast(if (b.gen == .entity) try lookup.typeHandle(managed, class_name) else try lookup.typeObject(managed, class_name)));
}

/// Unity 6 and up's arrays and strings, which Unity allocates and the caller frees by `owner`.
pub const MarshalledArray = extern struct {
    data: ?*anyopaque = null,
    size: i32 = 0,
    capacity: i32 = 0,
    owner: i32 = 0,

    pub fn items(a: MarshalledArray) ?*anyopaque {
        return itemsOf(a.data, a.owner);
    }

    pub fn deinit(a: MarshalledArray) void {
        freeOwned(a.data, a.owner);
    }
};

/// Unity's own memory is a `NativeOwnedMemory`, whose first field is the data.
fn itemsOf(data: ?*anyopaque, owner: i32) ?*anyopaque {
    const at = data orelse return null;
    if (owner != native_owned) return at;
    return @as(*const ?*anyopaque, @ptrCast(@alignCast(at))).*;
}

/// `MarshalledArray`'s owners, and ours for what needs no freeing.
const temp_allocated = 1;
const temp_allocated_cleanup = 2;
const native_owned = 4;
const not_owned = -1;

fn freeOwned(data: ?*const anyopaque, owner: i32) void {
    const at = data orelse return;
    const b = bindings orelse return;
    switch (owner) {
        temp_allocated, temp_allocated_cleanup => if (b.free) |f| f(at),
        native_owned => if (b.free_native) |f| f(at),
        else => {},
    }
}

/// A string an engine call gave back. `deinit` it once it's read.
pub const Text = extern struct {
    chars: ?[*]const u16 = null,
    len: i32 = 0,
    owner: i32 = not_owned,

    /// A C# string: its header, its length, then UTF-16.
    pub fn ofString(at: usize) Text {
        if (at == 0) return .{};
        const len: *align(1) const i32 = @ptrFromInt(at + 2 * word);
        return .{ .chars = @ptrFromInt(at + 2 * word + 4), .len = len.* };
    }

    /// As UTF-8 in `buf`, cut short to fit.
    pub fn read(t: Text, buf: []u8) []const u8 {
        const chars: [*]const u16 = @ptrCast(@alignCast(itemsOf(@constCast(t.chars), t.owner) orelse return ""));
        const n: usize = @min(@as(usize, @intCast(@max(t.len, 0))), buf.len / 3);
        return buf[0..std.unicode.wtf16LeToWtf8(buf, chars[0..n])];
    }

    pub fn deinit(t: Text) void {
        freeOwned(t.chars, t.owner);
    }
};

/// Objects an engine call gave back. `deinit` it once it's read.
pub const List = extern struct {
    kind: Kind = .none,
    owner: i32 = not_owned,
    at: usize = 0,
    len: i32 = 0,

    pub const Kind = enum(u32) {
        none,
        /// A C# array of objects, which the stack keeps till they're held
        objects,
        /// `EntityId`s Unity allocated
        ids,
        /// One of the game's handles on a C# array of objects
        game_array,
    };

    /// Up to `max` of them into `out`, leaving out nulls.
    pub fn read(l: List, a: std.mem.Allocator, out: *std.ArrayList(Handle), max: usize) !void {
        switch (l.kind) {
            .none => {},
            .objects => {
                const b = bindings orelse return;
                // From Unity 7, IL2CPP's, whose objects have their ids
                try readArray(l.at, if (b.gen == .entity) b.offset else null, b.coreclr, a, out, max);
            },
            .ids => {
                const ids: [*]const u64 = @ptrCast(@alignCast(itemsOf(@ptrFromInt(l.at), l.owner) orelse return));
                const n = @min(@as(usize, @intCast(@max(l.len, 0))), max);
                try out.ensureUnusedCapacity(a, n);
                for (ids[0..n]) |id| if (id != 0) out.appendAssumeCapacity(@fromBackingInt(@intCast(id)));
            },
            .game_array => {
                const b = bindings orelse return;
                const array = pinGame(b, l.at);
                defer array.release();
                try readArray(array.at, b.offset, b.coreclr, a, out, max);
            },
        }
    }

    /// A C# array Unity's just made, read plainly. `id` is where each item keeps its `EntityId`.
    fn readArray(array: usize, id: ?usize, coreclr: bool, a: std.mem.Allocator, out: *std.ArrayList(Handle), max: usize) !void {
        if (array == 0) return;
        const len: usize = if (coreclr) @as(*const u32, @ptrFromInt(array + word)).* else @as(*const usize, @ptrFromInt(array + array_length)).*;
        const n = @min(len, max);
        const items: [*]const usize = @ptrFromInt(array + @as(usize, if (coreclr) 2 * word else array_items));
        try out.ensureUnusedCapacity(a, n);
        for (items[0..n]) |item| {
            if (item == 0) continue;
            const h: Handle = if (id) |o| @fromBackingInt(@intCast(@as(*const u64, @ptrFromInt(item + o)).*)) else @fromBackingInt(@intCast(item));
            if (h != .none) out.appendAssumeCapacity(h);
        }
    }

    /// Keeps a C# array and what's in it from the collector, till it's released. 0 if there's no need.
    pub fn hold(l: List, managed: W.Managed) u32 {
        return if (l.kind == .objects and l.at != 0) managed.hold(l.at) catch 0 else 0;
    }

    pub fn deinit(l: List) void {
        switch (l.kind) {
            .ids => freeOwned(@ptrFromInt(l.at), l.owner),
            .game_array => if (bindings) |b| if (l.at != 0) b.managed.freeGameHandle(l.at),
            else => {},
        }
    }
};

/// A C# array's items, laid out the runtime's way. Main thread, before anything can collect or move it.
pub fn arrayItems(array: usize) []const usize {
    if (array == 0) return &.{};
    const b = bindings orelse return &.{};
    const len: usize = if (b.coreclr) @as(*const u32, @ptrFromInt(array + word)).* else @as(*const usize, @ptrFromInt(array + array_length)).*;
    const items: [*]const usize = @ptrFromInt(array + @as(usize, if (b.coreclr) 2 * word else array_items));
    return items[0..len];
}

/// A C# array of plain structs, like a `Matrix4x4[]`. Main thread, before anything can collect or move it.
pub fn arrayOf(comptime T: type, array: usize) []align(1) const T {
    if (array == 0) return &.{};
    const b = bindings orelse return &.{};
    const len: usize = if (b.coreclr) @as(*const u32, @ptrFromInt(array + word)).* else @as(*const usize, @ptrFromInt(array + array_length)).*;
    const items: [*]align(1) const T = @ptrFromInt(array + @as(usize, if (b.coreclr) 2 * word else array_items));
    return items[0..len];
}

/// A C# `byte[]`'s bytes. Main thread, before anything can collect or move it.
pub fn arrayBytes(array: usize) []const u8 {
    if (array == 0) return &.{};
    const b = bindings orelse return &.{};
    const len: usize = if (b.coreclr) @as(*const u32, @ptrFromInt(array + word)).* else @as(*const usize, @ptrFromInt(array + array_length)).*;
    const bytes: [*]const u8 = @ptrFromInt(array + @as(usize, if (b.coreclr) 2 * word else array_items));
    return bytes[0..len];
}

/// How this Unity hands objects to engine calls, found once.
const Bindings = struct {
    gen: Generation,
    managed: W.Managed,
    /// IL2CPP's compiled methods take their `MethodInfo` last.
    method_info: bool,
    /// Its arrays are laid out CoreCLR's way
    coreclr: bool = false,
    /// In `UnityEngine.Object`: its native object's before Unity 7, its `EntityId`'s from 7
    offset: usize,
    /// From Unity 7, by `EntityId`
    exists: ?*const fn (*const u64) callconv(.c) bool = null,
    /// CoreCLR gives one of its handles on the C# object, for us to free; IL2CPP the object
    find_object: ?*const fn (*const u64) callconv(.c) usize = null,
    /// Unity 6 and up's frees for what its calls allocate
    free: ?*const fn (*const anyopaque) callconv(.c) void = null,
    free_native: ?*const fn (*const anyopaque) callconv(.c) void = null,
};

var bindings: ?Bindings = null;
var bindings_lock: sdk.atomic.SpinLock = .{};

/// Which way this Unity's engine calls take objects.
pub fn generation(managed: W.Managed) !Generation {
    return (try bindingsOf(managed, null)).gen;
}

fn bindingsOf(managed: W.Managed, missing: ?*[]const u8) !Bindings {
    bindings_lock.lock();
    defer bindings_lock.unlock();
    if (bindings) |b| return b;
    const object = "UnityEngine.Object";
    var b: Bindings = if (lookup.fieldOffset(managed, object, "m_EntityId")) |offset| .{
        .gen = .entity,
        .managed = managed,
        .method_info = false,
        .coreclr = managed.runtimeKind() == .coreclr,
        .offset = offset,
    } else |_| .{
        .gen = if (lookup.icall(managed, "UnityEngine.Camera", "get_main_Injected")) |_| .native else |_| .classic,
        .managed = managed,
        .method_info = managed.runtimeKind() == .il2cpp,
        .offset = lookup.fieldOffset(managed, object, "m_CachedPtr") catch {
            if (missing) |m| m.* = "UnityEngine.Object::m_CachedPtr";
            return error.MissingEngineCall;
        },
    };
    if (b.gen == .entity) {
        b.exists = @ptrFromInt(lookup.icall(managed, object, "DoesObjectWithEntityIdExist_Injected") catch 0);
        b.find_object = @ptrFromInt(lookup.icall(managed, object, "FindObjectFromEntityIdThreadSafe_Injected") catch {
            if (missing) |m| m.* = "UnityEngine.Object::FindObjectFromEntityIdThreadSafe_Injected";
            return error.MissingEngineCall;
        });
    }
    if (b.gen != .classic) {
        const allocator = "UnityEngine.Bindings.BindingsAllocator";
        b.free = @ptrFromInt(lookup.icall(managed, allocator, "Free_Injected") catch lookup.icall(managed, allocator, "Free") catch 0);
        b.free_native = @ptrFromInt(lookup.icall(managed, allocator, "FreeNativeOwnedMemory_Injected") catch lookup.icall(managed, allocator, "FreeNativeOwnedMemory") catch 0);
        if (b.free == null) log.debug("No BindingsAllocator.Free, so names Unity hands over aren't freed", .{});
    }
    log.debug("Unity's engine calls take {s}", .{switch (b.gen) {
        .classic => "C# objects",
        .native => "native objects, Unity 6's, and the rest go through C#",
        .entity => "EntityIds, Unity 7's",
    }});
    bindings = b;
    return b;
}

/// A C# object that can't move till `release`d.
pub const Pinned = struct {
    at: usize = 0,
    /// Only CoreCLR's move, so only they're held
    hold: u32 = 0,

    pub fn release(p: Pinned) void {
        if (p.hold != 0) if (bindings) |b| b.managed.release(p.hold);
    }
};

/// `h`'s C# object, pinned for reading its fields or passing it to C#. `at` is 0 if it's gone.
pub fn pin(h: Handle) Pinned {
    if (h == .none) return .{};
    const b = bindings orelse return .{};
    if (b.gen != .entity) return .{ .at = @intCast(@backingInt(h)) };
    const id: u64 = @backingInt(h);
    const got = b.find_object.?(&id);
    // IL2CPP's is the object, which doesn't move
    if (got == 0 or !b.coreclr) return .{ .at = got };
    defer b.managed.freeGameHandle(got);
    return pinGame(b, got);
}

/// What one of the game's handles holds, pinned.
fn pinGame(b: Bindings, gc: usize) Pinned {
    if (gc == 0) return .{};
    if (!b.coreclr) return .{ .at = b.managed.gameHandleTarget(gc) catch 0 };
    const held = b.managed.holdGameHandle(gc) catch return .{};
    const at = b.managed.heldAt(held) catch {
        b.managed.release(held);
        return .{};
    };
    return .{ .at = at, .hold = held };
}

/// Calls a C# method on `h`'s object, pinned through the call.
pub fn invoke(managed: W.Managed, class: []const u8, method: []const u8, h: Handle, args: []const W.Managed.Value) !W.Managed.Value {
    const p = pin(h);
    defer p.release();
    if (p.at == 0) return error.NotFound;
    return managed.invoke(class, method, p.at, args);
}

/// `h`'s C# object, held and pinned till `managed.release`.
pub fn holdObject(managed: W.Managed, h: Handle) !u32 {
    const p = pin(h);
    if (p.at == 0) return error.NotFound;
    return if (p.hold != 0) p.hold else managed.hold(p.at);
}

/// The C# object for `h`, or 0 if it's gone. CoreCLR moves them, so `pin` it to use it for long.
pub fn objectOf(h: Handle) usize {
    if (h == .none) return 0;
    const b = bindings orelse return 0;
    if (b.gen != .entity) return @intCast(@backingInt(h));
    const id: u64 = @backingInt(h);
    const got = b.find_object.?(&id);
    // IL2CPP's is the object
    if (got == 0 or !b.coreclr) return got;
    defer b.managed.freeGameHandle(got);
    return b.managed.gameHandleTarget(got) catch 0;
}

/// The handle for a C# object of Unity's, as the game's runtime has it right now.
pub fn handleOf(object: usize) Handle {
    if (object == 0) return .none;
    const b = bindings orelse return .none;
    if (b.gen != .entity) return @fromBackingInt(@intCast(object));
    return @fromBackingInt(@intCast(@as(*const u64, @ptrFromInt(object + b.offset)).*));
}

/// Not destroyed. Before Unity 7 a plain read, so only for held objects.
pub fn alive(h: Handle) bool {
    if (h == .none) return false;
    const b = bindings orelse return false;
    if (b.gen != .entity) return nativeOf(@intCast(@backingInt(h))) != 0;
    if (b.exists) |exists| {
        const id: u64 = @backingInt(h);
        return exists(&id);
    }
    return objectOf(h) != 0;
}

/// Not destroyed, for one that may not be held, so before Unity 7 it checks the memory's there.
pub fn aliveChecked(h: Handle) bool {
    if (h == .none) return false;
    const b = bindings orelse return false;
    if (b.gen == .entity) return alive(h);
    return (local.load(usize, @as(usize, @intCast(@backingInt(h))) + b.offset) catch return false) != 0;
}

/// What tells it's still the same object later: its native object before Unity 7, else the handle.
pub fn stampOf(h: Handle) usize {
    const b = bindings orelse return 0;
    if (h == .none) return 0;
    return if (b.gen == .entity) 1 else nativeOf(@intCast(@backingInt(h)));
}

/// Still `stamp`'s object, and alive. Checks the memory first, since it may be long gone.
pub fn same(h: Handle, stamp: usize) bool {
    if (h == .none or stamp == 0) return false;
    const b = bindings orelse return false;
    if (b.gen == .entity) return alive(h);
    return (local.load(usize, @as(usize, @intCast(@backingInt(h))) + b.offset) catch return false) == stamp;
}

/// Keeps it from the collector till `release`, before Unity 7. 0 when there's no need.
pub fn hold(managed: W.Managed, h: Handle) u32 {
    const b = bindings orelse return 0;
    if (h == .none or b.gen == .entity) return 0;
    return managed.hold(@intCast(@backingInt(h))) catch 0;
}

pub fn release(managed: W.Managed, held: u32) void {
    if (held != 0) managed.release(held);
}

/// A C# object's native one. 0 once Unity's destroyed it. A plain read.
fn nativeOf(object: usize) usize {
    const b = bindings orelse return 0;
    return @as(*const usize, @ptrFromInt(object + b.offset)).*;
}

/// Fills each of `T`'s function pointer fields from `names`, which has the same fields, each the
/// class then its names, newest first. `missing` says which wasn't there.
pub fn findCalls(comptime T: type, comptime names: anytype, managed: W.Managed, missing: *[]const u8) !T {
    const b = try bindingsOf(managed, missing);
    var out: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field, F| {
        const want = @field(names, field);
        @field(out, field) = inline for (1..want.len) |i| {
            if (callFor(F, T, field, &b, managed, want[0], want[i])) |f| break f;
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
    const b = bindingsOf(managed, null) catch return out;
    inline for (@typeInfo(T).@"struct".field_names) |field| {
        const want = @field(names, field);
        const F = @typeInfo(@FieldType(T, field)).optional.child;
        @field(out, field) = inline for (1..want.len) |i| {
            if (callFor(F, T, field, &b, managed, want[0], want[i])) |f| break f;
        } else null;
    }
    return out;
}

/// `name` as an `F`, or null if this Unity hasn't got it.
fn callFor(comptime F: type, comptime T: type, comptime field: []const u8, b: *const Bindings, managed: W.Managed, class: []const u8, comptime name: []const u8) ?F {
    const injected = comptime std.mem.endsWith(u8, name, "_Injected");
    switch (b.gen) {
        .classic => {
            const at = lookup.icall(managed, class, name) catch return null;
            return use(F, T, field, .{ .kind = .object }, at);
        },
        .native => {
            if (lookup.icall(managed, class, name)) |at| {
                return if (injected) use(F, T, field, .{ .kind = .native }, at) else use(F, T, field, .{ .kind = .object }, at);
            } else |_| {}
            // An `_Injected` one has no C# method of its name
            if (injected) return null;
            const at = methodFor(F, managed, class, name) orelse return null;
            return if (b.method_info) use(F, T, field, .{ .kind = .object, .info = true }, at) else use(F, T, field, .{ .kind = .object }, at);
        },
        .entity => {
            // Unity 7's calls on objects are all `_Injected`, but some static ones keep their name
            const tries = if (injected) .{name} else .{ name ++ "_Injected", name };
            inline for (tries) |n| {
                if (lookup.icall(managed, class, n)) |at| {
                    if (layoutOf(F, managed, class, n)) |l| return pick(F, T, field, l, at);
                    // IL2CPP strips what the game doesn't call, metadata and all
                    if (!b.coreclr and takesPending(managed, class, n) == null) if (comptime unsureBack(F, T, field)) |back|
                        return use(F, T, field, .{ .kind = .entity, .pending = paramsOf(F).len, .unsure = true, .back = back }, at);
                    log.debug("{s}::{s} isn't laid out the way it's called", .{ class, n });
                } else |_| {}
            }
            return null;
        },
    }
}

/// The compiled C# method `class.name` that takes what `F` does: `F`'s first parameter is `this`
/// for an instance method.
fn methodFor(comptime F: type, managed: W.Managed, class: []const u8, name: []const u8) ?usize {
    const n = paramsOf(F).len;
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const methods = lookup.methods(arena.allocator(), managed, class) catch return null;
    const count: i32 = for (methods) |m| {
        if (!std.mem.eql(u8, m.name, name)) continue;
        if (m.is_static and m.params.len == n) break @intCast(n);
        if (!m.is_static and n > 0 and m.params.len == n - 1) break @intCast(n - 1);
    } else return null;
    return lookup.findMethod(managed, class, name, count) catch null;
}

/// How a call without metadata gives back lists, from `T`'s `lists`, since they're not guessed.
fn unsureBack(comptime F: type, comptime T: type, comptime field: []const u8) ?Back {
    if (outOf(returnOf(F)) != .list) return .ref;
    if (!@hasDecl(T, "lists") or !@hasField(@TypeOf(T.lists), field)) return null;
    return @field(T.lists, field);
}

/// Whether Unity 7's `class::name` takes `has_pending_exception`. Null without metadata.
pub fn takesPending(managed: W.Managed, class: []const u8, name: []const u8) ?bool {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const methods = lookup.methods(arena.allocator(), managed, class) catch return null;
    for (methods) |m| {
        if (!std.mem.eql(u8, m.name, name)) continue;
        for (m.params) |p| if (std.mem.eql(u8, p, "System.Byte*")) return true;
        return false;
    }
    return null;
}

/// Where a Unity 7 call's extras go, from its metadata.
const Layout = struct {
    pending: ?usize,
    drop: bool,
    back: Back,
};

/// How a Unity 7 call hands back a list.
pub const Back = enum {
    /// In a last `ref` parameter
    ref,
    /// A game handle on a C# array, CoreCLR's
    handle,
    /// The C# array itself, IL2CPP's
    array,
};

fn layoutOf(comptime F: type, managed: W.Managed, class: []const u8, name: []const u8) ?Layout {
    const P = paramsOf(F);
    const out = outOf(returnOf(F));
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const methods = lookup.methods(arena.allocator(), managed, class) catch return null;
    for (methods) |m| {
        if (!std.mem.eql(u8, m.name, name) or !m.is_static) continue;
        var l: Layout = .{ .pending = null, .drop = false, .back = .ref };
        for (m.params, 0..) |p, i| if (std.mem.eql(u8, p, "System.Byte*")) {
            l.pending = i;
        };
        const void_return = std.mem.eql(u8, m.return_type, "System.Void");
        // CoreCLR's give a GC handle; IL2CPP's give the array itself
        if (out == .list and !void_return) l.back = if (std.mem.eql(u8, m.return_type, "System.IntPtr")) .handle else .array;
        // What it gives back goes in a last `ref` parameter, unless it's a game handle
        const ret: usize = @intFromBool(out != .plain and void_return);
        const inputs = m.params.len -| (@intFromBool(l.pending != null) + ret);
        if (inputs + 1 == P.len and out == .list) l.drop = true else if (inputs != P.len) continue;
        if (l.pending) |at| if (at > inputs) continue;
        return l;
    }
    return null;
}

/// The adapter for `l`, from the ones that could be.
fn pick(comptime F: type, comptime T: type, comptime field: []const u8, l: Layout, at: usize) ?F {
    const len = comptime paramsOf(F).len;
    const lists = comptime outOf(returnOf(F)) == .list;
    inline for (0..len + 2) |i| {
        const pending: ?usize = comptime if (i == len + 1) null else i;
        if (l.pending == pending) {
            inline for (.{ false, true }) |drop| inline for (.{ Back.ref, Back.handle, Back.array }) |back| {
                const fits = (lists or (!drop and back == .ref)) and !(drop and pending != null and pending.? >= len);
                if (fits and l.drop == drop and l.back == back)
                    return use(F, T, field, .{ .kind = .entity, .pending = pending, .drop = drop, .back = back }, at);
            };
        }
    }
    return null;
}

/// How an adapter hands over its arguments and gets back what it gives.
const Shape = struct {
    kind: enum { object, native, entity },
    /// IL2CPP's compiled C# methods take their `MethodInfo` last
    info: bool = false,
    /// Unity 7's: where `has_pending_exception` goes among the arguments
    pending: ?usize = null,
    /// Unity 7's: the call doesn't take `F`'s last argument
    drop: bool = false,
    /// Unity 7's: how a list comes back
    back: Back = .ref,
    /// Unity 7's without metadata: `has_pending_exception` points at the result, so either way works,
    /// but whether it threw can't be told.
    unsure: bool = false,
};

/// What a call gives back: a plain value, or one the adapter makes.
const Out = enum { plain, handle, text, list };

fn outOf(comptime R: type) Out {
    return if (R == Handle) .handle else if (R == Text) .text else if (R == List) .list else .plain;
}

fn use(comptime F: type, comptime T: type, comptime field: []const u8, comptime s: Shape, at: usize) F {
    const A = Adapter(F, T, field, s);
    A.target = at;
    return A.call;
}

/// One call's adapter, from `F`, the way the plugin calls it, to Unity's.
fn Adapter(comptime F: type, comptime T: type, comptime field: []const u8, comptime s: Shape) type {
    const P = paramsOf(F);
    const R = returnOf(F);
    const out = outOf(R);
    const n = if (s.drop) P.len -| 1 else P.len;
    const by_ref = s.kind == .entity and out != .plain and !(out == .list and s.back != .ref);
    const real = comptime blk: {
        var ps: [P.len + 3]type = undefined;
        var len: usize = 0;
        for (0..n + 1) |i| {
            if (s.pending == i) {
                ps[len] = *u8;
                len += 1;
            }
            if (i < n) {
                ps[len] = argOf(P[i], s.kind);
                len += 1;
            }
        }
        if (by_ref) {
            ps[len] = if (out == .handle) *u64 else *MarshalledArray;
            len += 1;
        }
        if (s.info) {
            ps[len] = ?*const anyopaque;
            len += 1;
        }
        const final = ps[0..len].*;
        break :blk final;
    };
    const RealR = if (out == .plain) R else if (by_ref) void else usize;
    return struct {
        // Captured, so each call gets its own struct and `target`, not one per function type
        const owner = T;
        const which = field;
        var target: usize = 0;
        const call: F = thunk.make(P, R, .c, body);

        fn body(args: @Tuple(P)) R {
            var raw: @Tuple(&real) = undefined;
            var pending: u8 = 0;
            var id: u64 = 0;
            var array: MarshalledArray = .{};
            comptime var r = 0;
            inline for (0..n + 1) |i| {
                if (s.pending == i) {
                    raw[r] = if (!s.unsure) &pending else if (by_ref) (if (out == .handle) @ptrCast(&id) else @ptrCast(&array)) else if (n > 0 and @typeInfo(P[n - 1]) == .pointer) @ptrCast(@constCast(args[n - 1])) else &pending;
                    r += 1;
                }
                if (i < n) {
                    raw[r] = lower(P[i], s.kind, args[i]);
                    r += 1;
                }
            }
            if (by_ref) {
                raw[r] = if (out == .handle) &id else &array;
                r += 1;
            }
            if (s.info) raw[r] = null;
            const f: *const thunk.Raw(&real, RealR, .c) = @ptrFromInt(target);
            const got = @call(.auto, f, raw);
            if (!s.unsure and pending != 0) {
                threw(owner, which);
                if (out == .text or out == .list) freeOwned(array.data, array.owner);
                if (out == .list and s.back == .handle and got != 0) if (bindings) |b| b.managed.freeGameHandle(got);
                return std.mem.zeroes(R);
            }
            return switch (out) {
                .plain => got,
                .handle => switch (s.kind) {
                    .entity => @fromBackingInt(@intCast(id)),
                    .object => @fromBackingInt(@intCast(got)),
                    .native => .none,
                },
                .text => switch (s.kind) {
                    .entity => .{ .chars = @ptrCast(@alignCast(array.data)), .len = array.size, .owner = array.owner },
                    .object => Text.ofString(got),
                    .native => .{},
                },
                .list => switch (s.kind) {
                    .entity => switch (s.back) {
                        .handle => .{ .kind = .game_array, .at = got },
                        .array => .{ .kind = .objects, .at = got },
                        .ref => .{ .kind = .ids, .at = @intFromPtr(array.data), .len = array.size, .owner = array.owner },
                    },
                    .object => .{ .kind = .objects, .at = got },
                    .native => .{},
                },
            };
        }
    };
}

/// How an argument of `P` goes to Unity.
fn argOf(comptime P: type, comptime kind: @FieldType(Shape, "kind")) type {
    if (P == Handle) return if (kind == .entity) u64 else usize;
    if (P == TypeArg) return usize;
    return P;
}

fn lower(comptime P: type, comptime kind: @FieldType(Shape, "kind"), v: P) argOf(P, kind) {
    if (P == TypeArg) return @backingInt(v);
    if (P != Handle) return v;
    return switch (kind) {
        .entity => @backingInt(v),
        .object => @intCast(@backingInt(v)),
        .native => if (v == .none) 0 else nativeOf(@intCast(@backingInt(v))),
    };
}

var threw_logged: sdk.atomic.Value(bool) = .init(false);

/// Unity 7 says it threw, which it'd rethrow in C#. Ours just gets nothing back.
fn threw(comptime T: type, comptime field: []const u8) void {
    if (!threw_logged.swap(true, .monotonic)) log.debug("Unity's {s}.{s} threw, so it gave nothing back. Only the first's said", .{ @typeName(T), field });
}

fn paramsOf(comptime F: type) []const type {
    return comptime blk: {
        const ps = @typeInfo(@typeInfo(F).pointer.child).@"fn".param_types;
        var out: [ps.len]type = undefined;
        for (ps, &out) |p, *o| o.* = p.?;
        const final = out;
        break :blk &final;
    };
}

fn returnOf(comptime F: type) type {
    return @typeInfo(@typeInfo(F).pointer.child).@"fn".return_type.?;
}

/// For tests: objects as C# objects with their native at `offset`, like before Unity 6.
pub fn testClassic(offset: usize) void {
    bindings = .{ .gen = .classic, .managed = .{}, .method_info = false, .offset = offset };
}

const testing = std.testing;

/// A C# object: header, then `m_CachedPtr`.
const FakeObject = extern struct { header: [2]usize = .{ 0, 0 }, native: usize };

const Seen = struct {
    var last_native: usize = 0;
    var last_id: u64 = 0;
    var last_info: ?*const anyopaque = @ptrFromInt(1);
    var throw: u8 = 0;

    fn getPosition(native: usize, out: *Vec3) callconv(.c) void {
        out.* = .{ .x = 1 };
        last_native = native;
    }

    fn getLocalPosition(native: usize, out: *Vec3) callconv(.c) void {
        out.* = .{ .x = 2 };
        last_native = native;
    }

    fn childCount(_: usize, info: ?*const anyopaque) callconv(.c) i32 {
        last_info = info;
        return 3;
    }

    /// Like Unity 7's `GetChild_Injected(EntityId, int, byte*, EntityId&)`
    fn child(self: u64, index: i32, pending: *u8, ret: *u64) callconv(.c) void {
        last_id = self;
        pending.* = throw;
        ret.* = self + @as(u64, @intCast(index));
    }

    /// Like Unity 7's `get_position_Injected(EntityId, byte*, Vector3&)`
    fn position(self: u64, pending: *u8, ret: *Vec3) callconv(.c) void {
        last_id = self;
        pending.* = 0;
        ret.* = .{ .y = 5 };
    }
};

test "each call gets its own adapter, handing on the object's native pointer" {
    testClassic(@offsetOf(FakeObject, "native"));
    const F = *const fn (Handle, *Vec3) callconv(.c) void;
    const Position = Adapter(F, Engine, "get_position", .{ .kind = .native });
    const Local = Adapter(F, Engine, "get_local_position", .{ .kind = .native });
    // The same function type, but not one shared `target`
    try testing.expect(Position != Local);
    Position.target = @intFromPtr(&Seen.getPosition);
    Local.target = @intFromPtr(&Seen.getLocalPosition);

    var object: FakeObject = .{ .native = 0x1234 };
    var v: Vec3 = .{};
    Position.call(@fromBackingInt(@intCast(@intFromPtr(&object))), &v);
    try testing.expectEqual(1, v.x);
    try testing.expectEqual(0x1234, Seen.last_native);
    Local.call(@fromBackingInt(@intCast(@intFromPtr(&object))), &v);
    try testing.expectEqual(2, v.x);
}

test "IL2CPP methods get a null MethodInfo" {
    const F = *const fn (Handle) callconv(.c) i32;
    const A = Adapter(F, Engine, "child_count", .{ .kind = .object, .info = true });
    A.target = @intFromPtr(&Seen.childCount);
    var object: FakeObject = .{ .native = 1 };
    try testing.expectEqual(3, A.call(@fromBackingInt(@intCast(@intFromPtr(&object)))));
    try testing.expectEqual(null, Seen.last_info);
}

test "Unity 7's calls take EntityIds, with the pending flag where it goes and objects back by ref" {
    const Child = Adapter(*const fn (Handle, i32) callconv(.c) Handle, Engine, "child", .{ .kind = .entity, .pending = 2 });
    Child.target = @intFromPtr(&Seen.child);
    Seen.throw = 0;
    try testing.expectEqual(@as(Handle, @fromBackingInt(@intCast(0x105))), Child.call(@fromBackingInt(@intCast(0x100)), 5));
    try testing.expectEqual(0x100, Seen.last_id);
    // One that threw gives nothing back
    Seen.throw = 1;
    try testing.expectEqual(Handle.none, Child.call(@fromBackingInt(@intCast(0x100)), 5));

    // A struct's still the caller's, after the flag
    const Position = Adapter(*const fn (Handle, *Vec3) callconv(.c) void, Engine, "get_position", .{ .kind = .entity, .pending = 1 });
    Position.target = @intFromPtr(&Seen.position);
    var v: Vec3 = .{};
    Position.call(@fromBackingInt(@intCast(7)), &v);
    try testing.expectEqual(5, v.y);
    try testing.expectEqual(7, Seen.last_id);
}

test "C# strings and arrays read the same as Unity 7's" {
    const Str = extern struct { head: [2]usize = .{ 0, 0 }, len: i32, chars: [5]u16 };
    const s: Str = .{ .len = 5, .chars = .{ 'H', 'i', 'p', 0xe9, 's' } };
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("Hip\u{e9}s", Text.ofString(@intFromPtr(&s)).read(&buf));
    var small: [6]u8 = undefined;
    try testing.expectEqualStrings("Hi", Text.ofString(@intFromPtr(&s)).read(&small));

    const Array = extern struct { head: [3]usize = .{ 0, 0, 0 }, len: usize, items: [3]usize };
    const array: Array = .{ .len = 3, .items = .{ 0x10, 0, 0x30 } };
    var out: std.ArrayList(Handle) = .empty;
    defer out.deinit(testing.allocator);
    try (List{ .kind = .objects, .at = @intFromPtr(&array) }).read(testing.allocator, &out, 10);
    try testing.expectEqualSlices(Handle, &.{ @fromBackingInt(@intCast(0x10)), @fromBackingInt(@intCast(0x30)) }, out.items);

    out.clearRetainingCapacity();
    const ids = [_]u64{ 7, 0, 9 };
    try (List{ .kind = .ids, .at = @intFromPtr(&ids), .len = 3 }).read(testing.allocator, &out, 2);
    try testing.expectEqualSlices(Handle, &.{@fromBackingInt(@intCast(7))}, out.items);
}
