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
/// Not listed: what `Resources.Load` loads, for textures the game asked for by path
const resources_folder = "Resources/";
const loose_path = addressables_folder ++ "Not in a bundle";
/// Most bytes read of a file
const max_read = 64 << 20;
/// How long a texture's full mips get to stream in, and how long they're kept asked for after
const stream_wait_ns = 3 * std.time.ns_per_s;
const stream_keep_ns = 2 * std.time.ns_per_s;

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
    what: enum { files, bundle, objects, bytes, texture },
    /// The bundle's name, for `bundle`
    name: []const u8 = "",
    /// The object and most bytes, for `bytes`. For `texture`, the object, else the asset at `asset` in the
    /// loaded bundle `name`, else in the bundle file `file`
    object: Handle = .none,
    asset: []const u8 = "",
    file: []const u8 = "",
    /// `asset` is a `Resources.Load` path
    resource: bool = false,
    /// A sprite's rect in its texture: x, y, width, height
    crop: [4]u32 = @splat(0),
    max: u64 = 0,
    a: std.mem.Allocator,
    items: std.ArrayList(R.Item) = .empty,
    bytes: []const u8 = "",
    failed: bool = false,
    /// It's there, but has no bytes to give
    missing: bool = false,
    /// For `texture`, with a D3D one's ref taken
    texture: R.Texture = std.mem.zeroes(R.Texture),
    /// Its full mips are still streaming in, so ask again
    again: bool = false,
    /// Takes the texture at the mips it has, done waiting for the rest
    as_is: bool = false,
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
    /// A texture whose full mips were asked for, and when, so the ask's cleared once it's been read
    streamed: Handle = .none,
    streamed_at: u64 = 0,
    /// A bundle opened to load a texture from, unloaded once it's been read
    opened: Handle = .none,
    opened_file: std.ArrayList(u8) = .empty,
    opened_at: u64 = 0,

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
        self.opened_file.deinit(gpa);
        self.opened_file = .empty;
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
            .previews = previewsOf(asset.type, false),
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

    /// A texture's GPU copy, once its full mips are in. Ones in bundles the game hasn't loaded are loaded.
    fn textureItem(self: *Library, path: []const u8) !R.Texture {
        _ = self.answer.reset(.retain_capacity);
        var base: Ask = .{ .what = .texture, .a = self.answer.allocator() };
        if (std.mem.startsWith(u8, path, loaded_folder)) {
            base.object = @fromBackingInt(std.fmt.parseInt(u64, path[loaded_folder.len..], 10) catch return error.NotFound);
        } else if (std.mem.startsWith(u8, path, bundles_folder)) {
            // `Bundles/<bundle>/<asset>`; bundle names can have slashes, so it's split by what's loaded
            base.name = path[bundles_folder.len..];
        } else if (std.mem.startsWith(u8, path, resources_folder)) {
            base.asset = path[resources_folder.len..];
            base.resource = true;
        } else if (std.mem.startsWith(u8, path, addressables_folder)) {
            try self.catalogAsset(path[addressables_folder.len..], &base);
        } else return error.NotFound;

        const began = sdk.timing.now();
        while (true) {
            var ask = base;
            // Streaming in; shown at what it has once it's waited long enough
            ask.as_is = sdk.timing.now() -| began > stream_wait_ns or self.stopping.load(.acquire);
            try self.askUnity(&ask);
            if (ask.missing) return error.NotFound;
            if (!ask.again) return ask.texture;
            self.ctx.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
    }

    /// An Addressables asset's bundle file and its id in it, from `<bundle path>/<asset id>`.
    fn catalogAsset(self: *Library, rest: []const u8, ask: *Ask) !void {
        self.catalog_lock.lock();
        defer self.catalog_lock.unlock();
        const a = self.answer.allocator();
        for (self.catalog.bundles.items) |b| {
            if (rest.len <= b.path.len or !std.mem.startsWith(u8, rest, b.path) or rest[b.path.len] != '/') continue;
            const id = rest[b.path.len + 1 ..];
            for (b.assets.items) |asset| if (std.mem.eql(u8, asset.id, id)) {
                // Remote ones aren't fetched
                if (std.mem.indexOf(u8, b.file, "://") != null) return error.NotFound;
                ask.file = try a.dupe(u8, b.file);
                ask.asset = try a.dupe(u8, id);
                return;
            };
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

        pub fn pathOf(self: *Library, id: R.Id) rt.Plain(R.Library, "pathOf") {
            _ = self.answer.reset(.retain_capacity);
            return itemPath(self.answer.allocator(), id) catch |err| switch (err) {
                error.NotFound => error.NotFound,
                else => error.Failed,
            };
        }

        pub fn texture(self: *Library, path: []const u8) rt.Plain(R.Library, "texture") {
            return self.textureItem(path) catch |err| switch (err) {
                error.NotFound => error.NotFound,
                else => error.Failed,
            };
        }
    };

    // Unity's main thread

    fn tick(self: *Library) void {
        // Ticks on the render thread would call Unity from the wrong thread
        const ticks = self.ticks orelse return;
        if (!ticks.held()) return;
        self.unstream(false);
        self.closeOpened(false);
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
            .texture => self.textureObject(ask),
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
                .previews = if (kind == .asset) previewsOf(typeByExtension(name), false) else .{},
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
                .previews = previewsOf(self.classOf(h), false),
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

    /// A loaded 2D texture's GPU copy. Unity makes it if it hasn't. With streaming mips, asks for them all
    /// first, unless `ask.as_is`.
    fn textureObject(self: *Library, ask: *Ask) !void {
        ask.missing = true;
        if (ask.object == .none) ask.object = try self.loadAsset(ask);
        if (!engine_.aliveChecked(ask.object)) return;
        ask.object = self.textureBehind(ask.object, &ask.crop);
        if (!engine_.aliveChecked(ask.object)) return;
        const class = self.classOf(ask.object);
        const is_2d = std.mem.eql(u8, class, "Texture2D");
        if (!is_2d and !std.mem.eql(u8, class, "RenderTexture")) return;
        const api = graphicsApi(self.managed);
        if (api == .unknown) return;
        if (is_2d and !ask.as_is and self.streams(ask.object)) {
            const loaded = engine_.invoke(self.managed, "UnityEngine.Texture2D", "IsRequestedMipmapLevelLoaded", ask.object, &.{}) catch return error.Failed;
            const requested = engine_.invoke(self.managed, "UnityEngine.Texture2D", "get_requestedMipmapLevel", ask.object, &.{}) catch return error.Failed;
            if (requested.integer != 0 or !loaded.flag) {
                if (self.streamed != ask.object) self.unstream(true);
                _ = engine_.invoke(self.managed, "UnityEngine.Texture2D", "set_requestedMipmapLevel", ask.object, &.{.{ .kind = .integer, .integer = 0 }}) catch return error.Failed;
                self.streamed = ask.object;
                self.streamed_at = sdk.timing.now();
                ask.missing = false;
                ask.again = true;
                return;
            }
        }
        const ptr = try self.textureInt(ask.object, "GetNativeTexturePtr");
        if (ptr == 0) return;
        const handle: u64 = switch (api) {
            // A pointer to the `VkImage`
            .vulkan => @as(*const u64, @ptrFromInt(@as(usize, @intCast(ptr)))).*,
            .opengl => @intCast(ptr),
            else => blk: {
                addRef(@ptrFromInt(@as(usize, @intCast(ptr))));
                break :blk @intCast(ptr);
            },
        };
        ask.texture = .{
            .api = api,
            .handle = handle,
            .state = 0,
            // Vulkan can't be asked, so it's Unity's `GraphicsFormat` as a `VkFormat`; older Unity has none
            .format = if (api == .vulkan) vulkanFormat(self.textureInt(ask.object, "get_graphicsFormat") catch 0) else 0,
            .width = @intCast(@max(try self.textureInt(ask.object, "get_width"), 0)),
            .height = @intCast(@max(try self.textureInt(ask.object, "get_height"), 0)),
            .mips = @intCast(@max(self.textureInt(ask.object, "get_mipmapCount") catch 1, 1)),
            .crop_x = ask.crop[0],
            .crop_y = ask.crop[1],
            .crop_width = ask.crop[2],
            .crop_height = ask.crop[3],
        };
        if (self.streamed == ask.object) self.streamed_at = sdk.timing.now();
        if (self.opened != .none and ask.file.len > 0) self.opened_at = sdk.timing.now();
        ask.missing = false;
    }

    /// The asset an ask names, loaded from its bundle, as the game would. A sprite gives its texture.
    fn loadAsset(self: *Library, ask: *Ask) !Handle {
        if (ask.resource) {
            const got = self.managed.invoke("UnityEngine.Resources", "Load", 0, &.{.{ .kind = .text, .text = ask.asset }}) catch return .none;
            if (got.kind != .object or got.object == 0) return .none;
            return engine_.handleOf(got.object);
        }
        const bundle = if (ask.file.len > 0)
            self.loadedBundle(ask.a, std.fs.path.basename(ask.file), false) orelse try self.openBundle(ask.file)
        else
            self.loadedBundle(ask.a, ask.name, true) orelse return .none;
        if (ask.file.len == 0) ask.asset = ask.name[self.nameOf(ask.a, bundle).len + 1 ..];
        if (bundle == .none) return .none;
        const got = engine_.invoke(self.managed, "UnityEngine.AssetBundle", "LoadAsset", bundle, &.{.{ .kind = .text, .text = ask.asset }}) catch return .none;
        if (got.kind != .object or got.object == 0) return .none;
        return engine_.handleOf(got.object);
    }

    /// The texture a sprite, UI image or material shows, else itself. A sprite's rect goes in `crop`.
    fn textureBehind(self: *Library, h: Handle, crop: *[4]u32) Handle {
        const class = self.classOf(h);
        if (std.mem.eql(u8, class, "Sprite")) return self.spriteTexture(h, crop);
        if (std.mem.eql(u8, class, "Image")) {
            // What it shows: its override, else its own
            const sprite = self.objectCall(h, "UnityEngine.UI.Image", "get_overrideSprite");
            return self.spriteTexture(if (sprite != .none) sprite else self.objectCall(h, "UnityEngine.UI.Image", "get_sprite"), crop);
        }
        if (std.mem.eql(u8, class, "RawImage")) return self.objectCall(h, "UnityEngine.UI.RawImage", "get_texture");
        if (std.mem.eql(u8, class, "Material")) return self.objectCall(h, "UnityEngine.Material", "get_mainTexture");
        return h;
    }

    /// Its texture, and where it is in it. Tightly packed ones have no rect, so show it all.
    fn spriteTexture(self: *Library, sprite: Handle, crop: *[4]u32) Handle {
        if (sprite == .none) return .none;
        const texture = self.objectCall(sprite, "UnityEngine.Sprite", "get_texture");
        const rect = engine_.invoke(self.managed, "UnityEngine.Sprite", "get_textureRect", sprite, &.{}) catch return texture;
        if (rect.kind != .object or rect.object == 0) return texture;
        var got: [4]u32 = undefined;
        // The boxed `Rect`, with its bottom row first as the GPU keeps Unity's
        for (&got, [_][]const u8{ "m_XMin", "m_YMin", "m_Width", "m_Height" }) |*o, field| {
            const v = self.managed.getField(rect.object, field) catch return texture;
            o.* = @intFromFloat(@max(@round(v.number), 0));
        }
        if (got[2] > 0 and got[3] > 0) crop.* = got;
        return texture;
    }

    /// An object a method gives, or none.
    fn objectCall(self: *Library, h: Handle, comptime class: []const u8, comptime method: []const u8) Handle {
        const got = engine_.invoke(self.managed, class, method, h, &.{}) catch return .none;
        return if (got.kind == .object and got.object != 0) engine_.handleOf(got.object) else .none;
    }

    /// The game's loaded bundle called `name`, or with `under`, the one `name` is a path in.
    fn loadedBundle(self: *Library, a: std.mem.Allocator, name: []const u8, under: bool) ?Handle {
        const loaded = self.calls.loaded orelse return null;
        const found = loaded();
        defer found.deinit();
        var bundles: std.ArrayList(Handle) = .empty;
        found.read(a, &bundles, max_names) catch return null;
        defer std.mem.doNotOptimizeAway(found.at);
        for (bundles.items) |b| {
            const n = self.nameOf(a, b);
            if (!under and std.ascii.eqlIgnoreCase(n, name)) return b;
            if (under and n.len > 0 and name.len > n.len + 1 and name[n.len] == '/' and std.mem.eql(u8, name[0..n.len], n)) return b;
        }
        return null;
    }

    /// A bundle the game hasn't loaded, opened from its file till what's loaded from it has been read.
    fn openBundle(self: *Library, file: []const u8) !Handle {
        if (self.opened != .none and std.mem.eql(u8, self.opened_file.items, file) and engine_.aliveChecked(self.opened)) {
            self.opened_at = sdk.timing.now();
            return self.opened;
        }
        self.closeOpened(true);
        const got = self.managed.invoke("UnityEngine.AssetBundle", "LoadFromFile", 0, &.{.{ .kind = .text, .text = file }}) catch return .none;
        if (got.kind != .object or got.object == 0) return .none;
        self.opened_file.clearRetainingCapacity();
        try self.opened_file.appendSlice(gpa, file);
        self.opened = engine_.handleOf(got.object);
        self.opened_at = sdk.timing.now();
        log.debug("Opened {s} to load a texture from it", .{file});
        return self.opened;
    }

    /// Unloads the bundle opened for a texture, with what was loaded from it, once it's been read or `now`.
    fn closeOpened(self: *Library, now: bool) void {
        if (self.opened == .none) return;
        if (!now and sdk.timing.now() -| self.opened_at < stream_keep_ns) return;
        if (self.streamed != .none) self.unstream(true);
        if (engine_.aliveChecked(self.opened)) _ = engine_.invoke(self.managed, "UnityEngine.AssetBundle", "Unload", self.opened, &.{.{ .kind = .flag, .flag = true }}) catch {};
        self.opened = .none;
    }

    fn textureInt(self: *Library, h: Handle, comptime method: []const u8) !i64 {
        const got = try engine_.invoke(self.managed, "UnityEngine.Texture", method, h, &.{});
        return got.integer;
    }

    fn streams(self: *Library, h: Handle) bool {
        const got = engine_.invoke(self.managed, "UnityEngine.Texture2D", "get_streamingMipmaps", h, &.{}) catch return false;
        return got.flag;
    }

    /// Lets the game's streaming have its mips back, once they've been read or `now`.
    fn unstream(self: *Library, now: bool) void {
        if (self.streamed == .none) return;
        if (!now and sdk.timing.now() -| self.streamed_at < stream_keep_ns) return;
        if (engine_.aliveChecked(self.streamed)) _ = engine_.invoke(self.managed, "UnityEngine.Texture2D", "ClearRequestedMipmapLevel", self.streamed, &.{}) catch {};
        self.streamed = .none;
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

/// The API Unity draws with, from `SystemInfo.graphicsDeviceType`.
fn graphicsApi(managed: W.Managed) W.GraphicsApi {
    const got = managed.invoke("UnityEngine.SystemInfo", "get_graphicsDeviceType", 0, &.{}) catch return .unknown;
    return apiOfDevice(got.integer);
}

fn apiOfDevice(device: i64) W.GraphicsApi {
    return switch (device) {
        1 => .d3d9,
        2 => .d3d11,
        18 => .d3d12,
        8, 11, 17 => .opengl,
        21 => .vulkan,
        else => .unknown,
    };
}

/// The item an id Loads reported names: an asset by name in its bundle, or a `Resources.Load` path.
fn itemPath(a: std.mem.Allocator, id: R.Id) ![]const u8 {
    if (id.text.len == 0) return error.NotFound;
    if (id.form == .path and std.mem.eql(u8, id.scope, "Resources")) return std.mem.concat(a, u8, &.{ resources_folder, id.text });
    if (id.form == .name and id.scope.len > 0 and !std.mem.eql(u8, id.scope, "memory")) return std.mem.concat(a, u8, &.{ bundles_folder, id.scope, "/", id.text });
    return error.NotFound;
}

/// Unity's `GraphicsFormat` as the `VkFormat` it makes, for ones DXGI has too. 0 for the rest.
fn vulkanFormat(format: i64) u32 {
    return switch (format) {
        4 => 43, // R8G8B8A8_SRGB
        5 => 9, // R8_UNorm
        6 => 16, // R8G8_UNorm
        8 => 37, // R8G8B8A8_UNorm
        9 => 10, // R8_SNorm
        10 => 17, // R8G8_SNorm
        12 => 38, // R8G8B8A8_SNorm
        21 => 70, // R16_UNorm
        22 => 77, // R16G16_UNorm
        24 => 91, // R16G16B16A16_UNorm
        45 => 76, // R16_SFloat
        46 => 83, // R16G16_SFloat
        48 => 97, // R16G16B16A16_SFloat
        49 => 100, // R32_SFloat
        50 => 103, // R32G32_SFloat
        52 => 109, // R32G32B32A32_SFloat
        57 => 50, // B8G8R8A8_SRGB
        59 => 44, // B8G8R8A8_UNorm
        68 => 4, // R5G6B5_UNormPack16
        73 => 123, // E5B9G9R9_UFloatPack32
        74 => 122, // B10G11R11_UFloatPack32
        75 => 64, // A2B10G10R10_UNormPack32
        96 => 134, // RGBA_DXT1_SRGB
        97 => 133, // RGBA_DXT1_UNorm
        98 => 136, // RGBA_DXT3_SRGB
        99 => 135, // RGBA_DXT3_UNorm
        100 => 138, // RGBA_DXT5_SRGB
        101 => 137, // RGBA_DXT5_UNorm
        102 => 139, // R_BC4_UNorm
        103 => 140, // R_BC4_SNorm
        104 => 141, // RG_BC5_UNorm
        105 => 142, // RG_BC5_SNorm
        106 => 143, // RGB_BC6H_UFloat
        107 => 144, // RGB_BC6H_SFloat
        108 => 146, // RGBA_BC7_SRGB
        109 => 145, // RGBA_BC7_UNorm
        else => 0,
    };
}

/// `IUnknown::AddRef`, so a D3D texture outlives Unity letting it go till Wraith's read it.
fn addRef(object: *anyopaque) void {
    const vtable: *const [3]*const fn (*anyopaque) callconv(.winapi) u32 = @ptrCast(@alignCast(@as(*const *const anyopaque, @ptrCast(@alignCast(object))).*));
    _ = vtable[1](object);
}

/// What a Unity type can be shown as; `unsure` counts one that doesn't say, like an unloaded request's.
pub fn previewsOf(type_name: []const u8, unsure: bool) R.Previews {
    if (unsure and (type_name.len == 0 or std.mem.eql(u8, type_name, "Object"))) return .{ .texture = true };
    if (std.mem.indexOf(u8, type_name, "Texture") != null) return .{ .texture = true };
    const short = type_name[if (std.mem.lastIndexOfScalar(u8, type_name, '.')) |dot| dot + 1 else 0..];
    for ([_][]const u8{ "Sprite", "Image", "RawImage", "Material" }) |n| if (std.mem.eql(u8, short, n)) return .{ .texture = true };
    return .{};
}

test "previews by type" {
    try std.testing.expect(previewsOf("UnityEngine.UI.Image", false).texture and previewsOf("Sprite", false).texture);
    try std.testing.expect(previewsOf("Texture2D", false).texture and !previewsOf("GameObject", false).texture);
    try std.testing.expect(previewsOf("", true).texture and !previewsOf("", false).texture);
}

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

test "requests name items" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Bundles/ui/icons/hero.png", try itemPath(a, .{ .form = .name, .scope = "ui/icons", .text = "hero.png", .value = 0 }));
    try std.testing.expectEqualStrings("Resources/Icons/hero", try itemPath(a, .{ .form = .path, .scope = "Resources", .text = "Icons/hero", .value = 0 }));
    try std.testing.expectError(error.NotFound, itemPath(a, .{ .form = .number, .scope = "memory", .text = "0x10", .value = 16 }));
}

test "Unity's graphics formats are Vulkan's" {
    try std.testing.expectEqual(@as(u32, 37), vulkanFormat(8));
    try std.testing.expectEqual(@as(u32, 146), vulkanFormat(108));
    try std.testing.expectEqual(@as(u32, 0), vulkanFormat(3));
}

test "Unity's device types are graphics APIs" {
    try std.testing.expectEqual(W.GraphicsApi.d3d11, apiOfDevice(2));
    try std.testing.expectEqual(W.GraphicsApi.vulkan, apiOfDevice(21));
    try std.testing.expectEqual(W.GraphicsApi.opengl, apiOfDevice(17));
    try std.testing.expectEqual(W.GraphicsApi.unknown, apiOfDevice(16));
}
