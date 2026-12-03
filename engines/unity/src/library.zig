//! Unity in the Workbench's Resources explorer: the loaded bundles and what's in them, and every object
//! Unity has loaded. The explorer asks from a worker; Unity's asked at the next tick on its main thread.

const std = @import("std");
const sdk = @import("wraith_sdk");

const engine_ = @import("engine.zig");
const Handle = engine_.Handle;
const addressables = @import("addressables.zig");
const Loads = @import("resources.zig").Loads;

const W = sdk.api.wraith;
const R = W.Resources;
const rt = sdk.salamander.rt;
const log = sdk.log.scoped(.unity);
const gpa = std.heap.smp_allocator;

/// How long a call waits for Unity's main thread, which stops when the game's paused in the background
const wait_ns = 5 * std.time.ns_per_s;
/// Most objects listed
const max_objects = 200_000;
const max_names = 100_000;

const bundles_folder = "Bundles/";
const loaded_path = "Loaded objects";
const loaded_folder = loaded_path ++ "/";
const addressables_folder = "Addressables/";
const loose_path = addressables_folder ++ "Not in a bundle";
/// Most bytes read of a file
const max_read = 64 << 20;

const Calls = struct {
    loaded: ?*const fn () callconv(.c) engine_.List = null,
    all_of: ?*const fn (engine_.TypeArg) callconv(.c) engine_.List = null,
    all_of_api: ?*const fn (engine_.TypeArg) callconv(.c) engine_.List = null,
    name: ?*const fn (Handle) callconv(.c) engine_.Text = null,
    /// 0 outside development builds
    size: ?*const fn (Handle) callconv(.c) i64 = null,

    const names = .{
        .loaded = .{ "UnityEngine.AssetBundle", "GetAllLoadedAssetBundles_Native" },
        .all_of = .{ "UnityEngine.Resources", "FindObjectsOfTypeAll" },
        .all_of_api = .{ "UnityEngine.ResourcesAPIInternal", "FindObjectsOfTypeAll" },
        .name = .{ "UnityEngine.Object", "GetName" },
        .size = .{ "UnityEngine.Profiling.Profiler", "GetRuntimeMemorySizeLong" },
    };
    /// IL2CPP's, for when it's stripped their metadata
    pub const lists = .{ .loaded = engine_.Back.array, .all_of = engine_.Back.array, .all_of_api = engine_.Back.array };
};

/// What a worker wants of the main thread, and what it got.
const Ask = struct {
    what: enum { files, bundle, objects, bytes },
    /// The bundle's name, for `bundle`
    name: []const u8 = "",
    /// The object and most bytes, for `bytes`
    object: Handle = .none,
    max: u64 = 0,
    a: std.mem.Allocator,
    items: std.ArrayList(R.Item) = .empty,
    bytes: []const u8 = "",
    failed: bool = false,
    /// It's there, but has no bytes to give
    missing: bool = false,
    done: std.atomic.Value(bool) = .init(false),
};

pub const Library = struct {
    ctx: *sdk.Context = undefined,
    managed: W.Managed = undefined,
    ticks: ?sdk.Lease = null,
    /// Where loaded bundles' files are, for reading them
    loads: ?*Loads = null,
    calls: Calls = .{},
    object_type: engine_.TypeArg = .none,
    listing: ?R.Listing = null,
    tick_sub: ?sdk.threads.Subscription = null,
    stopping: std.atomic.Value(bool) = .init(false),

    /// The one waiting for the main thread, taken there
    lock: sdk.sync.Mutex = .{},
    waiting: ?*Ask = null,
    /// What the last call gave, kept till the next
    answer: std.heap.ArenaAllocator = .init(gpa),
    /// Addressables', read in the background since a big catalog takes a while, swapped in under `catalog_lock`
    catalog: addressables.Catalog = .{},
    catalog_lock: sdk.sync.Mutex = .{},
    /// Reading the catalogs, one at a time; joined in `stop`
    reader: ?std.Thread = null,
    reading: std.atomic.Value(bool) = .init(false),

    // Main thread from here down
    /// Class names by an object's first word, its class or vtable, so each is asked once
    classes: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
    classes_arena: std.heap.ArenaAllocator = .init(gpa),

    /// Blocks while the game's runtime looks, so not on the render thread. Nothing if this Unity can't list.
    pub fn start(self: *Library, ctx: *sdk.Context, managed: W.Managed, ticks: ?sdk.Lease) void {
        self.ctx = ctx;
        self.managed = managed;
        self.ticks = ticks;
        self.calls = engine_.findOptionalCalls(Calls, Calls.names, managed);
        self.object_type = engine_.typeArg(managed, "UnityEngine.Object") catch .none;
        if (self.calls.loaded == null and self.allOf() == null) return log.info("Nothing of Unity's to list in Resources: this Unity's missing its lists of bundles and objects", .{});
        self.tick_sub = sdk.threads.onTick(self, tick) catch |err| return log.warn("Nothing of Unity's in Resources: {t}", .{err});
        const obj: R.Library = .init(self, rt.implement(R.Library, Impl));
        self.listing = ctx.wraith.resources().addLibrary(obj) catch |err| {
            log.warn("Nothing of Unity's in Resources: {t}", .{err});
            self.tick_sub.?.unsubscribe();
            self.tick_sub = null;
            return;
        };
    }

    /// Waits for a call in flight, which gives up once it's told.
    pub fn stop(self: *Library) void {
        self.stopping.store(true, .release);
        // It tells the listing when it's done, so it goes first
        if (self.reader) |t| t.join();
        self.reader = null;
        if (self.listing) |l| l.remove();
        self.listing = null;
        if (self.tick_sub) |s| s.unsubscribe();
        self.tick_sub = null;
        self.classes.deinit(gpa);
        self.classes = .empty;
        self.classes_arena.deinit();
        self.classes_arena = .init(gpa);
        self.answer.deinit();
        self.answer = .init(gpa);
        self.catalog.deinit();
    }

    /// Bundles came or went, so the explorer lists them again. Any thread.
    pub fn changed(self: *Library) void {
        if (self.listing) |l| l.changed();
    }

    fn allOf(self: *const Library) ?*const fn (engine_.TypeArg) callconv(.c) engine_.List {
        return self.calls.all_of orelse self.calls.all_of_api;
    }

    // The worker's side

    /// Hands `ask` to the main thread and waits for it, or gives up.
    fn askUnity(self: *Library, ask: *Ask) !void {
        {
            self.lock.lock();
            defer self.lock.unlock();
            self.waiting = ask;
        }
        const io = self.ctx.io;
        const began = sdk.timing.now();
        while (!ask.done.load(.acquire)) {
            const late = sdk.timing.now() -| began > wait_ns;
            if (late or self.stopping.load(.acquire)) {
                self.lock.lock();
                const taken = self.waiting != ask;
                if (!taken) self.waiting = null;
                self.lock.unlock();
                // Taken means the main thread's on it, so it's waited for
                if (!taken) return error.Failed;
            }
            io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
        if (ask.failed) return error.Failed;
    }

    fn list(self: *Library, what: @FieldType(Ask, "what"), name: []const u8) ![]const R.Item {
        _ = self.answer.reset(.retain_capacity);
        var ask: Ask = .{ .what = what, .name = name, .a = self.answer.allocator() };
        try self.askUnity(&ask);
        return ask.items.items;
    }

    /// Unity's own, then Addressables' as last read. They're read again behind, and listed again if they changed.
    fn allFiles(self: *Library) ![]const R.Item {
        self.readCatalogBehind();
        const own = self.list(.files, "") catch |err| blk: {
            // Addressables' still list without Unity's main thread
            if (!self.hasCatalog()) return err;
            break :blk &.{};
        };
        const a = self.answer.allocator();
        var items: std.ArrayList(R.Item) = .empty;
        try items.appendSlice(a, own);
        self.catalog_lock.lock();
        defer self.catalog_lock.unlock();
        for (self.catalog.bundles.items) |b| try items.append(a, .{
            .path = try std.mem.concat(a, u8, &.{ addressables_folder, b.path }),
            .kind = .bundle,
            .type = "AssetBundle",
            .container = true,
        });
        if (self.catalog.loose.items.len > 0) try items.append(a, .{ .path = loose_path, .kind = .other, .container = true });
        return items.items;
    }

    fn hasCatalog(self: *Library) bool {
        self.catalog_lock.lock();
        defer self.catalog_lock.unlock();
        return self.catalog.key != 0;
    }

    /// Starts reading the catalogs, unless they're being read already.
    fn readCatalogBehind(self: *Library) void {
        if (self.stopping.load(.acquire) or self.reading.swap(true, .acq_rel)) return;
        if (self.reader) |t| t.join();
        self.reader = std.Thread.spawn(.{}, readCatalog, .{self}) catch |err| {
            self.reader = null;
            self.reading.store(false, .release);
            return log.debug("Couldn't read Addressables' catalogs: {t}", .{err});
        };
    }

    fn readCatalog(self: *Library) void {
        defer self.reading.store(false, .release);
        // The explorer says it's still looking till it's done
        if (self.listing) |l| l.busy(true);
        defer if (self.listing) |l| l.busy(false);
        const known = blk: {
            self.catalog_lock.lock();
            defer self.catalog_lock.unlock();
            break :blk self.catalog.key;
        };
        switch (addressables.read(self.managed, known, &self.stopping) catch |err| {
            if (err != error.Stopped) log.debug("Couldn't read Addressables' catalogs: {t}", .{err});
            return;
        }) {
            .none, .same => {},
            .fresh => |fresh| {
                {
                    self.catalog_lock.lock();
                    defer self.catalog_lock.unlock();
                    self.catalog.deinit();
                    self.catalog = fresh;
                }
                self.changed();
            },
        }
    }

    /// The assets Addressables puts in a bundle, or in none.
    fn listCatalog(self: *Library, path: []const u8) ![]const R.Item {
        self.catalog_lock.lock();
        defer self.catalog_lock.unlock();
        const assets = if (std.mem.eql(u8, path, loose_path))
            self.catalog.loose.items
        else if (self.catalog.bundleAt(path[addressables_folder.len..])) |b| b.assets.items else return error.NotFound;
        _ = self.answer.reset(.retain_capacity);
        const a = self.answer.allocator();
        const out = try a.alloc(R.Item, assets.len);
        for (assets, out) |asset, *o| o.* = .{
            .path = try std.mem.concat(a, u8, &.{ path, "/", asset.id }),
            .name = try a.dupe(u8, if (asset.address.len > 0) asset.address else std.fs.path.basenamePosix(asset.id)),
            .kind = .asset,
            .type = try a.dupe(u8, asset.type),
        };
        return out;
    }

    /// A bundle's file, or a loaded object's bytes.
    fn readItem(self: *Library, path: []const u8, max: u64) ![]const u8 {
        _ = self.answer.reset(.retain_capacity);
        const limit: usize = @intCast(@min(max, max_read));
        if (std.mem.startsWith(u8, path, addressables_folder)) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const file = blk: {
                self.catalog_lock.lock();
                defer self.catalog_lock.unlock();
                const b = self.catalog.bundleAt(path[addressables_folder.len..]) orelse return error.NotFound;
                if (b.file.len > buf.len) return error.NotFound;
                @memcpy(buf[0..b.file.len], b.file);
                break :blk buf[0..b.file.len];
            };
            return self.readFile(file, limit);
        }
        if (std.mem.startsWith(u8, path, bundles_folder)) {
            const loads = self.loads orelse return error.NotFound;
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const file = loads.pathOf(path[bundles_folder.len..], &buf) orelse return error.NotFound;
            return self.readFile(file, limit);
        }
        if (std.mem.startsWith(u8, path, loaded_folder)) {
            const id = std.fmt.parseInt(u64, path[loaded_folder.len..], 10) catch return error.NotFound;
            var ask: Ask = .{ .what = .bytes, .object = @fromBackingInt(id), .max = limit, .a = self.answer.allocator() };
            try self.askUnity(&ask);
            if (ask.missing) return error.NotFound;
            return ask.bytes;
        }
        return error.NotFound;
    }

    /// Up to `limit` of a file's bytes. URLs aren't read.
    fn readFile(self: *Library, file: []const u8, limit: usize) ![]const u8 {
        if (std.mem.indexOf(u8, file, "://") != null) return error.NotFound;
        const io = self.ctx.io;
        const f = std.Io.Dir.cwd().openFile(io, file, .{}) catch return error.NotFound;
        defer f.close(io);
        const buf = try self.answer.allocator().alloc(u8, limit);
        const n = try f.readPositionalAll(io, buf, 0);
        return buf[0..n];
    }

    const Impl = struct {
        pub fn describe(_: *Library) R.LibraryInfo {
            return .{ .title = "Unity", .help = "The bundles Unity has loaded, everything it has in memory, and every bundle Addressables' catalogs list. Unity's own are asked of its main thread, so the game has to be running." };
        }

        pub fn listFiles(self: *Library) rt.Plain(R.Library, "listFiles") {
            return self.allFiles() catch error.Failed;
        }

        pub fn listInside(self: *Library, path: []const u8) rt.Plain(R.Library, "listInside") {
            if (std.mem.eql(u8, path, loaded_path)) return self.list(.objects, "") catch error.Failed;
            if (std.mem.startsWith(u8, path, addressables_folder)) return self.listCatalog(path) catch |err| switch (err) {
                error.NotFound => error.NotFound,
                else => error.Failed,
            };
            if (!std.mem.startsWith(u8, path, bundles_folder)) return error.NotFound;
            const got = self.list(.bundle, path[bundles_folder.len..]) catch return error.Failed;
            return if (got.len == 0) error.NotFound else got;
        }

        pub fn read(self: *Library, path: []const u8, max: u64) rt.Plain(R.Library, "read") {
            const bytes = self.readItem(path, max) catch |err| return switch (err) {
                error.NotFound => error.NotFound,
                else => error.Failed,
            };
            return rt.blobs.copy(bytes) catch error.Failed;
        }
    };

    // Unity's main thread

    fn tick(self: *Library) void {
        // Ticks on the render thread would call Unity from the wrong thread
        const ticks = self.ticks orelse return;
        if (!ticks.held()) return;
        const ask = blk: {
            self.lock.lock();
            defer self.lock.unlock();
            const a = self.waiting orelse return;
            self.waiting = null;
            break :blk a;
        };
        defer ask.done.store(true, .release);
        const got = switch (ask.what) {
            .files => self.listFiles(ask),
            .bundle => self.listBundle(ask),
            .objects => self.listObjects(ask),
            .bytes => self.readObject(ask),
        };
        got catch |err| {
            log.debug("Couldn't list Unity's {t}: {t}", .{ ask.what, err });
            ask.failed = true;
        };
    }

    fn listFiles(self: *Library, ask: *Ask) !void {
        const a = ask.a;
        if (self.allOf() != null) try ask.items.append(a, .{ .path = loaded_path, .kind = .other, .container = true });
        const loaded = self.calls.loaded orelse return;
        // On the stack, where the collector sees it, and what's in it through it
        const found = loaded();
        defer found.deinit();
        var bundles: std.ArrayList(Handle) = .empty;
        try found.read(a, &bundles, max_names);
        for (bundles.items) |b| {
            const name = self.nameOf(a, b);
            if (name.len == 0) continue;
            try ask.items.append(a, .{
                .path = try std.mem.concat(a, u8, &.{ bundles_folder, name }),
                .kind = .bundle,
                .type = "AssetBundle",
                .container = true,
            });
        }
        std.mem.doNotOptimizeAway(found.at);
    }

    /// The bundle called `ask.name`: its assets' paths, then its scenes'.
    fn listBundle(self: *Library, ask: *Ask) !void {
        const a = ask.a;
        const loaded = self.calls.loaded orelse return;
        const found = loaded();
        defer found.deinit();
        var bundles: std.ArrayList(Handle) = .empty;
        try found.read(a, &bundles, max_names);
        const bundle = for (bundles.items) |b| {
            if (std.mem.eql(u8, self.nameOf(a, b), ask.name)) break b;
        } else return;
        const path = try std.mem.concat(a, u8, &.{ bundles_folder, ask.name });
        try self.addNames(ask, bundle, "GetAllAssetNames", path, .asset);
        try self.addNames(ask, bundle, "GetAllScenePaths", path, .scene);
        std.mem.doNotOptimizeAway(found.at);
    }

    /// The `string[]` a bundle's `method` gives, each under `under`.
    fn addNames(self: *Library, ask: *Ask, bundle: Handle, comptime method: []const u8, under: []const u8, kind: R.Kind) !void {
        const a = ask.a;
        const got = engine_.invoke(self.managed, "UnityEngine.AssetBundle", method, bundle, &.{}) catch |err| {
            log.debug("No AssetBundle.{s}: {t}", .{ method, err });
            return;
        };
        if (got.kind != .object or got.object == 0) return;
        const items = engine_.arrayItems(got.object);
        for (items[0..@min(items.len, max_names)]) |at| {
            if (at == 0) continue;
            const text = self.managed.readString(at) catch continue;
            const name = try a.dupe(u8, text);
            try ask.items.append(a, .{
                .path = try std.mem.concat(a, u8, &.{ under, "/", name }),
                .name = std.fs.path.basenamePosix(name),
                .kind = kind,
                .type = typeByExtension(name),
            });
        }
    }

    /// Every object Unity has, with its name, class and size.
    fn listObjects(self: *Library, ask: *Ask) !void {
        const a = ask.a;
        const all_of = self.allOf() orelse return;
        if (self.object_type == .none) return error.NoType;
        const found = all_of(self.object_type);
        defer found.deinit();
        var objects: std.ArrayList(Handle) = .empty;
        try found.read(a, &objects, max_objects);
        try ask.items.ensureTotalCapacity(a, objects.items.len);
        for (objects.items) |h| {
            const size: u64 = if (self.calls.size) |f| @intCast(@max(f(h), 0)) else 0;
            ask.items.appendAssumeCapacity(.{
                .path = try std.fmt.allocPrint(a, "{s}/{d}", .{ loaded_path, @backingInt(h) }),
                .name = self.nameOf(a, h),
                .kind = .asset,
                .type = self.classOf(h),
                .size = size,
            });
        }
        std.mem.doNotOptimizeAway(found.at);
    }

    /// A loaded TextAsset's bytes. Others have none to give.
    fn readObject(self: *Library, ask: *Ask) !void {
        ask.missing = true;
        // It may be long gone since it was listed
        if (!engine_.aliveChecked(ask.object)) return;
        if (!std.mem.eql(u8, self.classOf(ask.object), "TextAsset")) return;
        const got = try engine_.invoke(self.managed, "UnityEngine.TextAsset", "get_bytes", ask.object, &.{});
        if (got.kind != .object or got.object == 0) return;
        const bytes = engine_.arrayBytes(got.object);
        ask.bytes = try ask.a.dupe(u8, bytes[0..@min(bytes.len, ask.max)]);
        ask.missing = false;
    }

    fn nameOf(self: *Library, a: std.mem.Allocator, h: Handle) []const u8 {
        const get = self.calls.name orelse return "";
        const text = get(h);
        defer text.deinit();
        var buf: [256 * 3]u8 = undefined;
        return a.dupe(u8, text.read(&buf)) catch "";
    }

    /// Its class's short name, asked once a class.
    fn classOf(self: *Library, h: Handle) []const u8 {
        const object = engine_.objectOf(h);
        if (object == 0) return "";
        const class_word = @as(*const usize, @ptrFromInt(object)).*;
        if (self.classes.get(class_word)) |n| return n;
        const full = self.managed.classOf(object) catch return "";
        const short = full[if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| dot + 1 else 0..];
        const n = self.classes_arena.allocator().dupe(u8, short) catch return "";
        self.classes.put(gpa, class_word, n) catch {};
        return n;
    }
};

/// What an asset path's extension says it is, as Unity imports it.
fn typeByExtension(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const kinds = [_][2][]const u8{
        .{ ".prefab", "Prefab" },                                 .{ ".unity", "Scene" },        .{ ".mat", "Material" },
        .{ ".png", "Texture" },                                   .{ ".jpg", "Texture" },        .{ ".tga", "Texture" },
        .{ ".psd", "Texture" },                                   .{ ".exr", "Texture" },        .{ ".fbx", "Model" },
        .{ ".obj", "Model" },                                     .{ ".anim", "AnimationClip" }, .{ ".controller", "AnimatorController" },
        .{ ".overridecontroller", "AnimatorOverrideController" }, .{ ".asset", "Asset" },        .{ ".wav", "AudioClip" },
        .{ ".ogg", "AudioClip" },                                 .{ ".mp3", "AudioClip" },      .{ ".shader", "Shader" },
        .{ ".txt", "TextAsset" },                                 .{ ".json", "TextAsset" },     .{ ".bytes", "TextAsset" },
        .{ ".ttf", "Font" },                                      .{ ".otf", "Font" },           .{ ".spriteatlas", "SpriteAtlas" },
        .{ ".mp4", "VideoClip" },                                 .{ ".playable", "Timeline" },
    };
    for (kinds) |k| if (std.ascii.eqlIgnoreCase(ext, k[0])) return k[1];
    return "";
}

test "asset paths say what they are by their extension" {
    try std.testing.expectEqualStrings("Prefab", typeByExtension("assets/chars/hero.prefab"));
    try std.testing.expectEqualStrings("Texture", typeByExtension("assets/ui/Icon.PNG"));
    try std.testing.expectEqualStrings("", typeByExtension("assets/data/thing"));
}
