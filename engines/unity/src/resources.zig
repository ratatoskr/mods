//! What the game loads, for Wraith's Resources: asset bundles, their assets, `Resources.Load` and
//! scenes, from Unity's own engine calls. Before Unity 6 they take C# strings and objects; Unity 6's
//! `_Injected` ones take strings as spans and objects as native pointers.

const std = @import("std");
const sdk = @import("wraith_sdk");

const engine_ = @import("engine.zig");

const W = sdk.api.wraith;
const R = W.Resources;
const log = sdk.log.scoped(.unity);
const gpa = std.heap.smp_allocator;
const word = @sizeOf(usize);

/// Unity 6's string arguments: UTF-16, not null-terminated.
pub const Span = extern struct { begin: ?[*]const u16, length: i32 };

/// Characters kept of a path or name.
const max_chars = 240;
/// Bundles and types remembered before starting over.
const max_known = 4096;

const Name = struct {
    buf: [96]u8 = undefined,
    len: u8 = 0,

    fn init(s: []const u8) Name {
        var n: Name = .{ .len = @intCast(@min(s.len, 96)) };
        @memcpy(n.buf[0..n.len], s[0..n.len]);
        return n;
    }

    fn get(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
};

pub const Loads = struct {
    managed: W.Managed = undefined,
    feed: ?R.Feed = null,
    hooks: std.ArrayList(W.Hook) = .empty,
    lock: sdk.atomic.SpinLock = .{},
    /// Bundles, and requests for them, by their object, to name the bundle an asset's from
    bundles: std.AutoHashMapUnmanaged(usize, Name) = .empty,
    /// `System.Type`s' full names, by object
    types: std.AutoHashMapUnmanaged(usize, Name) = .empty,
    /// For bundles loaded before we were watching
    names: Names = .{},

    /// Blocks while the game's runtime looks, so not on the render thread.
    pub fn start(self: *Loads, wraith: W.Api, managed: W.Managed) void {
        self.managed = managed;
        self.feed = wraith.resources().addFeed() catch |err| return log.warn("No feeding Wraith what Unity loads: {t}", .{err});
        const injected = engine_.nativeObjects(managed);
        self.names = .find(managed, injected);
        if (injected) self.hookAll(true) else self.hookAll(false);
        log.debug("Watching {d} of Unity's loading calls", .{self.hooks.items.len});
    }

    pub fn stop(self: *Loads) void {
        for (self.hooks.items) |h| h.destroy();
        self.hooks.deinit(gpa);
        self.hooks = .empty;
        if (self.feed) |f| f.remove();
        self.feed = null;
        self.bundles.deinit(gpa);
        self.types.deinit(gpa);
    }

    fn hookAll(self: *Loads, comptime injected: bool) void {
        const sfx = if (injected) "_Injected" else "";
        const ab = "UnityEngine.AssetBundle";
        self.hook(Bundle(injected, false), ab, "LoadFromFile_Internal" ++ sfx);
        self.hook(Bundle(injected, true), ab, "LoadFromFileAsync_Internal" ++ sfx);
        self.hook(Memory(injected, false), ab, "LoadFromMemory_Internal" ++ sfx);
        self.hook(Memory(injected, true), ab, "LoadFromMemoryAsync_Internal" ++ sfx);
        self.hook(Stream(false), ab, "LoadFromStreamInternal" ++ sfx);
        self.hook(Stream(true), ab, "LoadFromStreamAsyncInternal" ++ sfx);
        self.hook(Asset(injected, false), ab, "LoadAsset_Internal" ++ sfx);
        self.hook(Asset(injected, true), ab, "LoadAssetAsync_Internal" ++ sfx);
        self.hook(Asset(injected, false), ab, "LoadAssetWithSubAssets_Internal" ++ sfx);
        self.hook(Asset(injected, true), ab, "LoadAssetWithSubAssetsAsync_Internal" ++ sfx);
        self.hook(Request, "UnityEngine.AssetBundleCreateRequest", "get_assetBundle" ++ sfx);
        // Newer Unity has them in ResourcesAPIInternal, older in Resources
        const load = if (injected) "Load_Injected" else "Load";
        if (!self.tryHook(Resource(injected, false), "UnityEngine.ResourcesAPIInternal", load)) self.hook(Resource(injected, false), "UnityEngine.Resources", load);
        if (!self.tryHook(Resource(injected, true), "UnityEngine.ResourcesAPIInternal", "LoadAsyncInternal" ++ sfx)) self.hook(Resource(injected, true), "UnityEngine.Resources", "LoadAsyncInternal" ++ sfx);
        // `_Injected` in every version, for its struct, but its string's a span only in Unity 6
        self.hook(Scene(injected), "UnityEngine.SceneManagement.SceneManagerAPIInternal", "LoadSceneAsyncNameIndexInternal_Injected");
    }

    fn hook(self: *Loads, comptime H: type, class: []const u8, name: []const u8) void {
        _ = self.tryHook(H, class, name);
    }

    /// False if this Unity hasn't got it, or it couldn't be hooked.
    fn tryHook(self: *Loads, comptime H: type, class: []const u8, name: []const u8) bool {
        const at = self.managed.icall(class, name) catch return false;
        const h = sdk.hooks.createFnWith(H.Fn, at, H.detour, self, .{ .enabled = true }) catch |err| {
            log.debug("Can't watch {s}::{s}: {t}", .{ class, name, err });
            return false;
        };
        self.hooks.append(gpa, h.object) catch {
            h.destroy();
            return false;
        };
        return true;
    }

    fn report(self: *Loads, kind: R.Kind, ids: []const R.Id, type_name: []const u8, outcome: R.Outcome) void {
        const f = self.feed orelse return;
        f.report(.{ .kind = kind, .ids = ids, .type = type_name, .outcome = outcome });
    }

    fn remember(self: *Loads, object: usize, name: []const u8) void {
        if (object == 0) return;
        self.lock.lock();
        defer self.lock.unlock();
        if (self.bundles.count() >= max_known) self.bundles.clearRetainingCapacity();
        self.bundles.put(gpa, object, .init(name)) catch {};
    }

    /// Asks Unity for a bundle not seen loading. On the game's thread.
    fn bundleOf(self: *Loads, comptime injected: bool, object: usize) Name {
        if (self.knownBundle(object)) |n| return n;
        if (object == 0) return .{};
        var buf: [max_chars * 3]u8 = undefined;
        const n: Name = .init(self.names.ask(injected, object, &buf));
        self.remember(object, n.get());
        return n;
    }

    fn knownBundle(self: *Loads, object: usize) ?Name {
        self.lock.lock();
        defer self.lock.unlock();
        return self.bundles.get(object);
    }

    /// A type's full name, asked of the runtime once per type.
    fn typeName(self: *Loads, type_object: usize) Name {
        if (type_object == 0) return .{};
        {
            self.lock.lock();
            defer self.lock.unlock();
            if (self.types.get(type_object)) |n| return n;
        }
        const v = self.managed.invoke("System.Type", "get_FullName", type_object, &.{}) catch return .{};
        const n: Name = .init(shortType(v.text));
        self.lock.lock();
        defer self.lock.unlock();
        if (self.types.count() >= max_known) self.types.clearRetainingCapacity();
        self.types.put(gpa, type_object, n) catch {};
        return n;
    }
};

/// `Object.GetName`: on the C# object before Unity 6, the native one from it, as a span Unity
/// allocates for us to free.
const Names = struct {
    managed: ?*const fn (usize) callconv(.c) usize = null,
    native: ?*const fn (usize, *Span) callconv(.c) void = null,
    free: ?*const fn (?*const anyopaque) callconv(.c) void = null,

    fn find(m: W.Managed, injected: bool) Names {
        if (!injected) return .{ .managed = @ptrFromInt(m.icall("UnityEngine.Object", "GetName") catch 0) };
        const native = m.icall("UnityEngine.Object", "GetName_Injected") catch 0;
        const free = m.icall("UnityEngine.Bindings.BindingsAllocator", "Free") catch 0;
        if (native == 0 or free == 0) return .{};
        return .{ .native = @ptrFromInt(native), .free = @ptrFromInt(free) };
    }

    fn ask(n: Names, comptime injected: bool, object: usize, buf: *[max_chars * 3]u8) []const u8 {
        if (!injected) return textOf(false, (n.managed orelse return "")(object), buf);
        var span: Span = .{ .begin = null, .length = 0 };
        (n.native orelse return "")(object, &span);
        defer if (span.begin) |b| n.free.?(b);
        return textOf(true, &span, buf);
    }
};

/// `UnityEngine.Texture2D` as `Texture2D`.
fn shortType(full: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, full, '.') orelse return full;
    return full[dot + 1 ..];
}

/// A string argument: a C# string's address before Unity 6, a span from it.
fn Text(comptime injected: bool) type {
    return if (injected) ?*const Span else usize;
}

/// A string argument as UTF-8 in `buf`.
fn textOf(comptime injected: bool, t: Text(injected), buf: *[max_chars * 3]u8) []const u8 {
    if (injected) {
        const s = t orelse return "";
        const chars = s.begin orelse return "";
        return utf8(chars[0..@intCast(std.math.clamp(s.length, 0, max_chars))], buf);
    }
    if (t == 0) return "";
    // A C# string: the header, its length, then UTF-16
    const len: *align(1) const i32 = @ptrFromInt(t + 2 * word);
    const chars: [*]align(1) const u16 = @ptrFromInt(t + 2 * word + 4);
    var copy: [max_chars]u16 = undefined;
    const n: usize = @intCast(std.math.clamp(len.*, 0, max_chars));
    for (copy[0..n], chars[0..n]) |*c, ch| c.* = ch;
    return utf8(copy[0..n], buf);
}

fn utf8(chars: []const u16, buf: *[max_chars * 3]u8) []const u8 {
    const n = std.unicode.wtf16LeToWtf8(buf, chars);
    return buf[0..n];
}

fn outcomeOf(comptime later: bool, got: usize) R.Outcome {
    if (later) return .asked;
    return if (got != 0) .loaded else .missing;
}

/// A bundle from a file.
fn Bundle(comptime injected: bool, comptime later: bool) type {
    return struct {
        pub const Fn = fn (Text(injected), u32, u64) callconv(.c) usize;

        fn detour(self: *Loads, hook: sdk.hooks.FnHook(Fn), path: Text(injected), crc: u32, offset: u64) usize {
            const got = hook.original()(path, crc, offset);
            var buf: [max_chars * 3]u8 = undefined;
            const p = textOf(injected, path, &buf);
            self.remember(got, std.fs.path.basename(p));
            self.report(.bundle, &.{.{ .form = .path, .scope = "", .text = p, .value = 0 }}, "", outcomeOf(later, got));
            return got;
        }
    };
}

/// A bundle from bytes, a C# `byte[]` before Unity 6, a span from it.
fn Memory(comptime injected: bool, comptime later: bool) type {
    const Bytes = if (injected) ?*const Span else usize;
    return struct {
        pub const Fn = fn (Bytes, u32) callconv(.c) usize;

        fn detour(self: *Loads, hook: sdk.hooks.FnHook(Fn), bytes: Bytes, crc: u32) usize {
            const got = hook.original()(bytes, crc);
            const len: u64 = if (injected)
                (if (bytes) |s| @intCast(@max(s.length, 0)) else 0)
            else if (bytes != 0) @as(*align(1) const usize, @ptrFromInt(bytes + 3 * word)).* else 0;
            var buf: [48]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d} bytes", .{len}) catch "";
            self.remember(got, "memory");
            self.report(.bundle, &.{.{ .form = .number, .scope = "memory", .text = text, .value = len }}, "", outcomeOf(later, got));
            return got;
        }
    };
}

/// A bundle from a C# `Stream`.
fn Stream(comptime later: bool) type {
    return struct {
        pub const Fn = fn (usize, u32, u32) callconv(.c) usize;

        fn detour(self: *Loads, hook: sdk.hooks.FnHook(Fn), stream: usize, crc: u32, size: u32) usize {
            const got = hook.original()(stream, crc, size);
            self.remember(got, "stream");
            self.report(.bundle, &.{.{ .form = .name, .scope = "", .text = "stream", .value = 0 }}, "", outcomeOf(later, got));
            return got;
        }
    };
}

/// An asset from a bundle, by name, with the type it's loaded as.
fn Asset(comptime injected: bool, comptime later: bool) type {
    return struct {
        pub const Fn = fn (usize, Text(injected), usize) callconv(.c) usize;

        fn detour(self: *Loads, hook: sdk.hooks.FnHook(Fn), bundle: usize, name: Text(injected), type_object: usize) usize {
            const got = hook.original()(bundle, name, type_object);
            var buf: [max_chars * 3]u8 = undefined;
            const from = self.bundleOf(injected, bundle);
            const t = self.typeName(type_object);
            self.report(.asset, &.{.{ .form = .name, .scope = from.get(), .text = textOf(injected, name, &buf), .value = 0 }}, t.get(), outcomeOf(later, got));
            return got;
        }
    };
}

/// An async bundle load's bundle, once it's there, named after what was asked for.
const Request = struct {
    pub const Fn = fn (usize) callconv(.c) usize;

    fn detour(self: *Loads, hook: sdk.hooks.FnHook(Fn), request: usize) usize {
        const got = hook.original()(request);
        if (got != 0) if (self.knownBundle(request)) |n| self.remember(got, n.get());
        return got;
    }
};

/// `Resources.Load`, by path, with the type it's loaded as.
fn Resource(comptime injected: bool, comptime later: bool) type {
    return struct {
        pub const Fn = fn (Text(injected), usize) callconv(.c) usize;

        fn detour(self: *Loads, hook: sdk.hooks.FnHook(Fn), path: Text(injected), type_object: usize) usize {
            const got = hook.original()(path, type_object);
            var buf: [max_chars * 3]u8 = undefined;
            const t = self.typeName(type_object);
            self.report(.asset, &.{.{ .form = .path, .scope = "Resources", .text = textOf(injected, path, &buf), .value = 0 }}, t.get(), outcomeOf(later, got));
            return got;
        }
    };
}

/// A scene, by name or build index. Always async underneath.
fn Scene(comptime injected: bool) type {
    return struct {
        pub const Fn = fn (Text(injected), i32, usize, bool) callconv(.c) usize;

        fn detour(self: *Loads, hook: sdk.hooks.FnHook(Fn), name: Text(injected), index: i32, params: usize, now: bool) usize {
            const got = hook.original()(name, index, params, now);
            var buf: [max_chars * 3]u8 = undefined;
            const n = textOf(injected, name, &buf);
            if (n.len > 0) {
                self.report(.scene, &.{.{ .form = .name, .scope = "", .text = n, .value = 0 }}, "", .asked);
            } else {
                var num: [16]u8 = undefined;
                const text = std.fmt.bufPrint(&num, "{d}", .{index}) catch "";
                self.report(.scene, &.{.{ .form = .number, .scope = "build", .text = text, .value = @intCast(@max(index, 0)) }}, "", .asked);
            }
            return got;
        }
    };
}

const testing = std.testing;

test "strings come as C# strings before Unity 6, and spans from it" {
    var buf: [max_chars * 3]u8 = undefined;
    const Str = extern struct { head: [2]usize = .{ 0, 0 }, len: i32, chars: [5]u16 };
    const s: Str = .{ .len = 5, .chars = .{ 'a', '/', 0xe9, '.', 'b' } };
    try testing.expectEqualStrings("a/é.b", textOf(false, @intFromPtr(&s), &buf));
    try testing.expectEqualStrings("", textOf(false, 0, &buf));
    const chars = [_]u16{ 'H', 'e', 'r', 'o' };
    const span: Span = .{ .begin = &chars, .length = 4 };
    try testing.expectEqualStrings("Hero", textOf(true, &span, &buf));
    try testing.expectEqualStrings("", textOf(true, null, &buf));
}

test "types by their short names" {
    try testing.expectEqualStrings("Texture2D", shortType("UnityEngine.Texture2D"));
    try testing.expectEqualStrings("Plain", shortType("Plain"));
}
