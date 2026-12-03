//! Unreal in Resources: packages and assets, loaded or on disk, in the explorer, and what loads in Requests.

const std = @import("std");
const sdk = @import("wraith_sdk");

const Unreal = @import("ue/Unreal.zig");
const object = @import("ue/objects.zig").object;
const Loop = @import("loop.zig").Loop;
const gpu = @import("gpu.zig");
const textures_ = @import("textures.zig");
const Textures = textures_.Textures;
const TArray = Unreal.TArray;

const W = sdk.api.wraith;
const R = W.Resources;
const rt = sdk.salamander.rt;
const log = sdk.log.scoped(.unreal);
const gpa = std.heap.smp_allocator;

/// How long a tick can spend on the explorer's ask, and on watching for loads
const ask_budget_ns = 2 * std.time.ns_per_ms;
const watch_budget_ns = std.time.ns_per_ms / 4;
/// How long the explorer waits for the game thread
const wait_ns = 10 * std.time.ns_per_s;
/// The explorer's told packages changed at most this often
const changed_every_ns = 2 * std.time.ns_per_s;
const max_items = 200_000;
/// Most of the registry's assets read
const max_assets = 1_000_000;
const not_loaded = "Package (not loaded)";
/// How long a texture's full mips get to stream in, and how long they're kept asked for
const stream_wait_ns = 3 * std.time.ns_per_s;
const resident_seconds: f32 = 30;

/// `RF_Public`, which assets are, and `RF_ClassDefaultObject | RF_ArchetypeObject`
const public_flag = 0x1;
const template_flags = 0x10 | 0x20;

/// What a worker wants of the game thread, and what it got.
const Ask = struct {
    what: enum { packages, inside, registry, texture, extras },
    /// The package's name, like `/Game/Maps/Town`, for `inside` and `texture`
    name: []const u8 = "",
    /// For `texture`: the asset's name, its registry record to load it by, and its path hashed for `last`
    asset: []const u8 = "",
    /// A texture parameter's name or a font's `Page N`, after the asset's `:`
    param: []const u8 = "",
    record: usize = 0,
    key: u64 = 0,
    object: usize = 0,
    texture: R.Texture = std.mem.zeroes(R.Texture),
    /// Its full mips are still streaming in, so ask again
    again: bool = false,
    /// Takes the texture at the mips it has, done waiting for the rest
    as_is: bool = false,
    missing: bool = false,
    a: std.mem.Allocator,
    items: std.ArrayList(R.Item) = .empty,
    /// Where the walk's got to, and the package once found
    at: usize = 0,
    package: usize = 0,
    found: bool = false,
    /// The registry's assets, for `registry`
    array: TArray = std.mem.zeroes(TArray),
    /// A base material's texture known only by name, looked for among the objects, and what was found
    search: ?Unreal.FName = null,
    searched: bool = false,
    named: usize = 0,
    failed: bool = false,
    done: std.atomic.Value(bool) = .init(false),
};

/// The asset registry's `GetAllAssets`, and where `FAssetData` keeps what's listed.
const Registry = struct {
    impl_class: usize,
    /// `AssetRegistryHelpers.GetAssetRegistry` on its default object, which gives the registry however it's kept
    helpers: usize,
    get_registry: ?Unreal.Call,
    get_all: Unreal.Call,
    /// `AssetRegistryHelpers.GetAsset`, which loads one
    get_asset: ?Unreal.Call,
    on_disk: Unreal.Bit,
    stride: usize,
    package_at: usize,
    asset_at: usize,
    /// The class's short name: `AssetClass`, or `AssetClassPath`'s asset name from 5.1
    class_at: usize,
};

/// `record` is its `FAssetData` in the engine's array, kept for good.
const Asset = struct { name: []const u8, class: []const u8, record: usize };

/// What the registry has on disk, by package name without its first slash, read once.
const OnDisk = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    packages: std.StringArrayHashMapUnmanaged(std.ArrayList(Asset)) = .empty,

    fn deinit(d: *OnDisk) void {
        d.arena.deinit();
        d.* = .{};
    }
};

pub const Resources = struct {
    ctx: *sdk.Context = undefined,
    ue: *const Unreal = undefined,
    loop: *Loop = undefined,
    /// UPackage, every outermost object's class
    package_class: usize = 0,
    listing: ?R.Listing = null,
    feed: ?R.Feed = null,
    stopping: std.atomic.Value(bool) = .init(false),

    /// The ask the game thread's on, under `lock`, which the game thread holds while it works on it
    lock: sdk.sync.Mutex = .{},
    waiting: ?*Ask = null,
    /// What the last call gave, kept till the next
    answer: std.heap.ArenaAllocator = .init(gpa),
    /// The worker's, between calls
    registry: ?Registry = null,
    registry_tried: bool = false,
    on_disk: ?OnDisk = null,
    textures: ?Textures = null,
    textures_tried: bool = false,
    modules: ?gpu.Modules = null,

    // Game thread from here down
    /// Each slot's object as last seen, so new ones stand out
    seen: std.ArrayList(usize) = .empty,
    watch_at: usize = 0,
    /// The first pass only notes what's there
    baseline: bool = true,
    /// New packages the explorer hasn't been told about, and when it was last
    packages_new: bool = false,
    changed_at: u64 = 0,
    /// The texture found last, by its path's hash, checked it's still in its slot
    last: struct { key: u64 = 0, object: usize = 0, slot: u32 = 0, named: usize = 0, named_slot: u32 = 0 } = .{},

    /// Not on the render thread. Nothing if Wraith won't take it.
    pub fn start(self: *Resources, ctx: *sdk.Context, ue: *const Unreal, loop: *Loop) void {
        self.* = .{ .ctx = ctx, .ue = ue, .loop = loop };
        const core_package = ue.outerOf(ue.core.class) orelse return log.warn("Nothing of Unreal's in Resources: no CoreUObject package", .{});
        self.package_class = ue.classOf(core_package) orelse return log.warn("Nothing of Unreal's in Resources: no Package class", .{});
        const res = ctx.wraith.resources();
        self.feed = res.addFeed() catch |err| blk: {
            log.warn("No feeding Wraith what Unreal loads: {t}", .{err});
            break :blk null;
        };
        const obj: R.Library = .init(self, rt.implement(R.Library, Impl));
        self.listing = res.addLibrary(obj) catch |err| blk: {
            log.warn("Nothing of Unreal's in Resources' explorer: {t}", .{err});
            break :blk null;
        };
    }

    /// While ticks still run, so an ask in flight finishes.
    pub fn stop(self: *Resources) void {
        self.stopping.store(true, .release);
        {
            self.lock.lock();
            defer self.lock.unlock();
            if (self.waiting) |ask| {
                self.waiting = null;
                ask.failed = true;
                ask.done.store(true, .release);
            }
        }
        // Waits for a call in flight, which gives up now
        if (self.listing) |l| l.remove();
        self.listing = null;
        if (self.feed) |f| f.remove();
        self.feed = null;
        self.seen.deinit(gpa);
        self.seen = .empty;
        self.answer.deinit();
        self.answer = .init(gpa);
        if (self.on_disk) |*d| d.deinit();
        self.on_disk = null;
    }

    // The worker's side

    /// Hands `ask` to the game thread and waits for it, or gives up.
    fn askGame(self: *Resources, ask: *Ask) !void {
        {
            self.lock.lock();
            defer self.lock.unlock();
            if (self.stopping.load(.acquire)) return error.Failed;
            self.waiting = ask;
        }
        const began = sdk.timing.now();
        while (!ask.done.load(.acquire)) {
            if (sdk.timing.now() -| began > wait_ns or self.stopping.load(.acquire)) {
                self.lock.lock();
                defer self.lock.unlock();
                // Not done means the game thread won't touch it again once it's taken back
                if (!ask.done.load(.acquire)) {
                    if (self.waiting == ask) self.waiting = null;
                    return error.Failed;
                }
                break;
            }
            self.ctx.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
        if (ask.failed) return error.Failed;
    }

    fn list(self: *Resources, what: @FieldType(Ask, "what"), name: []const u8) ![]const R.Item {
        _ = self.answer.reset(.retain_capacity);
        var ask: Ask = .{ .what = what, .name = name, .a = self.answer.allocator() };
        try self.askGame(&ask);
        return ask.items.items;
    }

    /// Loaded packages, then the registry's that aren't.
    fn allFiles(self: *Resources) ![]const R.Item {
        const loaded_items = try self.list(.packages, "");
        const disk = self.onDisk() orelse return loaded_items;
        const a = self.answer.allocator();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (loaded_items) |it| try seen.put(a, it.path, {});
        var items: std.ArrayList(R.Item) = .empty;
        try items.ensureTotalCapacity(a, loaded_items.len + disk.packages.count());
        items.appendSliceAssumeCapacity(loaded_items);
        for (disk.packages.keys()) |name| {
            if (seen.contains(name)) continue;
            items.appendAssumeCapacity(.{ .path = name, .kind = .package, .type = not_loaded, .container = true });
        }
        return items.items;
    }

    /// What's loaded of a package, then what the registry has in it that isn't.
    fn inside(self: *Resources, path: []const u8) ![]const R.Item {
        // `Game/MI_Hero.MI_Hero` is an asset, whose insides are its textures
        const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse 0;
        if (std.mem.indexOfScalarPos(u8, path, slash, '.')) |dot| return self.insideAsset(path, dot);
        var buf: [512]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "/{s}", .{path}) catch return error.NotFound;
        _ = self.textureCalls();
        const loaded_items = try self.list(.inside, name);
        const disk = self.onDisk() orelse return loaded_items;
        const assets = disk.packages.get(path) orelse return loaded_items;
        const a = self.answer.allocator();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (loaded_items) |it| try seen.put(a, it.path, {});
        var items: std.ArrayList(R.Item) = .empty;
        try items.appendSlice(a, loaded_items);
        for (assets.items) |asset| {
            const item_path = try std.fmt.allocPrint(a, "{s}.{s}", .{ path, asset.name });
            if (seen.contains(item_path)) continue;
            try items.append(a, .{ .path = item_path, .name = asset.name, .kind = .asset, .type = asset.class, .previews = .{ .texture = textures_.previewableClass(asset.class) } });
        }
        return items.items;
    }

    fn insideAsset(self: *Resources, path: []const u8, dot: usize) ![]const R.Item {
        _ = self.textureCalls() orelse return error.NotFound;
        _ = self.answer.reset(.retain_capacity);
        const a = self.answer.allocator();
        var ask: Ask = .{
            .what = .extras,
            .name = try std.mem.concat(a, u8, &.{ "/", path[0..dot] }),
            .asset = try a.dupe(u8, path[dot + 1 ..]),
            .key = std.hash.Wyhash.hash(0, path),
            .a = a,
        };
        try self.askGame(&ask);
        return ask.items.items;
    }

    /// The registry's packages, read the first time they're asked for. Null if there's no registry.
    fn onDisk(self: *Resources) ?*OnDisk {
        if (self.on_disk) |*d| return d;
        if (self.registry_tried and self.registry == null) return null;
        if (!self.registry_tried) self.registry = findRegistry(self.ue);
        self.registry_tried = true;
        if (self.registry == null) return null;
        var ask: Ask = .{ .what = .registry, .a = self.answer.allocator() };
        self.askGame(&ask) catch return null;
        self.on_disk = self.readRegistry(ask.array) catch |err| {
            log.warn("Couldn't read the asset registry: {t}", .{err});
            return null;
        };
        log.info("The asset registry has {d} packages on disk", .{self.on_disk.?.packages.count()});
        return &self.on_disk.?;
    }

    /// Its assets' names, read here off the game thread. The array's the engine's, kept for good.
    fn readRegistry(self: *Resources, array: TArray) !OnDisk {
        const r = self.registry.?;
        const ue = self.ue;
        var d: OnDisk = .{};
        errdefer d.deinit();
        const a = d.arena.allocator();
        var classes: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer classes.deinit(gpa);
        var buf: [512]u8 = undefined;
        const n: usize = @intCast(std.math.clamp(array.num, 0, max_assets));
        for (0..n) |i| {
            const at = array.data + i * r.stride;
            const package = ue.fname(at + r.package_at, &buf) orelse continue;
            if (!shown(package)) continue;
            const got = try d.packages.getOrPut(a, package[1..]);
            if (!got.found_existing) {
                got.key_ptr.* = try a.dupe(u8, package[1..]);
                got.value_ptr.* = .empty;
            }
            const name = try a.dupe(u8, ue.fname(at + r.asset_at, &buf) orelse continue);
            const class_name = ue.fname(at + r.class_at, &buf) orelse "";
            // Few classes, so each is kept once
            const class = classes.get(class_name) orelse blk: {
                const c = try a.dupe(u8, class_name);
                try classes.put(gpa, c, c);
                break :blk c;
            };
            try got.value_ptr.append(a, .{ .name = name, .class = class, .record = at });
        }
        return d;
    }

    /// An asset's GPU texture by its path, like `Game/T_Hero.T_Hero`, loaded and streamed in first.
    fn textureItem(self: *Resources, path: []const u8) !R.Texture {
        // `Game/MI_Hero.MI_Hero:BaseColor` names a parameter, or a font's page
        const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse 0;
        const colon = std.mem.indexOfScalarPos(u8, path, slash, ':');
        const asset_path = path[0 .. colon orelse path.len];
        const dot = std.mem.lastIndexOfScalar(u8, asset_path, '.') orelse return error.NotFound;
        const package = path[0..dot];
        _ = self.textureCalls() orelse return error.NotFound;
        if (self.modules == null) self.modules = gpu.Modules.find();
        const record: usize = blk: {
            const disk = self.onDisk() orelse break :blk 0;
            const assets = disk.packages.get(package) orelse break :blk 0;
            for (assets.items) |a| if (std.mem.eql(u8, a.name, asset_path[dot + 1 ..])) break :blk a.record;
            break :blk 0;
        };
        _ = self.answer.reset(.retain_capacity);
        const a = self.answer.allocator();
        const base: Ask = .{
            .what = .texture,
            .name = try std.mem.concat(a, u8, &.{ "/", package }),
            .asset = try a.dupe(u8, asset_path[dot + 1 ..]),
            .param = if (colon) |c| try a.dupe(u8, path[c + 1 ..]) else "",
            .record = record,
            .key = std.hash.Wyhash.hash(0, path),
            .a = a,
        };
        const began = sdk.timing.now();
        while (true) {
            var ask = base;
            ask.as_is = sdk.timing.now() -| began > stream_wait_ns or self.stopping.load(.acquire);
            try self.askGame(&ask);
            if (ask.missing) return error.NotFound;
            if (!ask.again) return ask.texture;
            self.ctx.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
    }

    /// Found the first time a texture's asked for or a package listed. Null if this Unreal has no Texture2D.
    fn textureCalls(self: *Resources) ?*const Textures {
        if (self.textures) |*t| return t;
        if (self.textures_tried) return null;
        self.textures_tried = true;
        self.textures = Textures.find(self.ue) orelse return null;
        return &self.textures.?;
    }

    const Impl = struct {
        pub fn describe(_: *Resources) R.LibraryInfo {
            return .{ .title = "Unreal", .help = "The packages Unreal has loaded, those its asset registry knows on disk, and the assets in them. They're asked of its game thread, so the game has to be running." };
        }

        pub fn listFiles(self: *Resources) rt.Plain(R.Library, "listFiles") {
            return self.allFiles() catch error.Failed;
        }

        pub fn listInside(self: *Resources, path: []const u8) rt.Plain(R.Library, "listInside") {
            const got = self.inside(path) catch |err| return if (err == error.NotFound) error.NotFound else error.Failed;
            return if (got.len == 0) error.NotFound else got;
        }

        pub fn read(_: *Resources, _: []const u8, _: u64) rt.Plain(R.Library, "read") {
            return error.NotFound;
        }

        pub fn pathOf(self: *Resources, id: R.Id) rt.Plain(R.Library, "pathOf") {
            _ = self.answer.reset(.retain_capacity);
            return itemPath(self.answer.allocator(), id) catch |err| switch (err) {
                error.NotFound => error.NotFound,
                else => error.Failed,
            };
        }

        pub fn texture(self: *Resources, path: []const u8) rt.Plain(R.Library, "texture") {
            return self.textureItem(path) catch |err| switch (err) {
                error.NotFound => error.NotFound,
                else => error.Failed,
            };
        }
    };

    // The game thread

    /// Game thread, once a tick.
    pub fn tick(self: *Resources) void {
        if (self.package_class == 0 or self.stopping.load(.acquire)) return;
        self.answerSome();
        if (self.feed != null) self.watchSome();
    }

    fn answerSome(self: *Resources) void {
        self.lock.lock();
        defer self.lock.unlock();
        const ask = self.waiting orelse return;
        const finished = self.walkSome(ask) catch |err| blk: {
            log.debug("Couldn't list Unreal's {t}: {t}", .{ ask.what, err });
            ask.failed = true;
            break :blk true;
        };
        if (!finished) return;
        if (ask.what == .texture and !ask.failed) {
            self.finishTexture(ask);
            // Looking for its texture by name first
            if (ask.search != null) return;
        }
        if (ask.what == .extras and !ask.failed) self.listExtras(ask);
        self.waiting = null;
        ask.done.store(true, .release);
    }

    /// True once it's been through every object.
    fn walkSome(self: *Resources, ask: *Ask) !bool {
        if (ask.search) |name| return self.searchSome(ask, name);
        if (ask.what == .registry) {
            ask.array = try self.allAssets();
            return true;
        }
        // Asked again while its mips stream in
        if ((ask.what == .texture or ask.what == .extras) and ask.at == 0 and !ask.found and self.last.key == ask.key and self.ue.objects.isAt(self.last.object, self.last.slot)) {
            ask.object = self.last.object;
            return true;
        }
        const objects = &self.ue.objects;
        const count = objects.countPlain();
        const started = sdk.timing.now();
        var buf: [512]u8 = undefined;
        while (ask.at < count) : (ask.at += 1) {
            if (ask.at % 256 == 0 and sdk.timing.now() - started > ask_budget_ns) return false;
            if (ask.items.items.len >= max_items) return true;
            const obj = objects.getPlain(ask.at);
            if (obj == 0) continue;
            switch (ask.what) {
                .packages => {
                    if (plain(usize, obj + object.class) != self.package_class) continue;
                    const name = self.ue.nameOfLive(obj, &buf) orelse continue;
                    if (!shown(name)) continue;
                    try ask.items.append(ask.a, .{ .path = try ask.a.dupe(u8, name[1..]), .kind = .package, .type = "Package", .container = true });
                },
                .inside, .texture, .extras => if (!ask.found) {
                    if (plain(usize, obj + object.class) != self.package_class) continue;
                    if (!std.mem.eql(u8, self.ue.nameOfLive(obj, &buf) orelse continue, ask.name)) continue;
                    ask.package = obj;
                    ask.found = true;
                    // What's in it can come before it
                    ask.at = 0;
                    return false;
                } else {
                    if (plain(usize, obj + self.ue.outerAt()) != ask.package) continue;
                    if (plain(u32, obj + object.flags) & template_flags != 0) continue;
                    if (ask.what != .inside) {
                        if (!std.mem.eql(u8, self.ue.nameOfLive(obj, &buf) orelse continue, ask.asset)) continue;
                        ask.object = obj;
                        return true;
                    }
                    try ask.items.append(ask.a, try self.itemOf(ask.a, obj, ask.name));
                },
                .registry => unreachable,
            }
        }
        return true;
    }

    /// A texture named `name`, for a base material that only names it. True once it's been through them.
    fn searchSome(self: *Resources, ask: *Ask, name: Unreal.FName) bool {
        const t = &(self.textures orelse return true);
        const objects = &self.ue.objects;
        const count = objects.countPlain();
        const started = sdk.timing.now();
        while (ask.at < count) : (ask.at += 1) {
            if (ask.at % 1024 == 0 and sdk.timing.now() - started > ask_budget_ns) return false;
            const obj = objects.getPlain(ask.at);
            if (obj == 0) continue;
            const got = self.ue.nameFrom(@as([*]const u8, @ptrFromInt(obj + object.name))[0..self.ue.name_size]);
            if (got.index != name.index or got.number != name.number or t.kindOf(self.ue, obj) == null) continue;
            ask.named = obj;
            break;
        }
        ask.search = null;
        ask.searched = true;
        return true;
    }

    /// The texture behind `ask.object`, loaded first if it wasn't found, on the GPU.
    fn finishTexture(self: *Resources, ask: *Ask) void {
        const t = &(self.textures orelse return);
        if (ask.object == 0 and ask.record != 0) ask.object = self.loadAsset(ask.record);
        if (ask.object == 0) {
            ask.missing = true;
            return;
        }
        var source = t.resolve(self.ue, ask.object, ask.param) orelse {
            ask.missing = true;
            return;
        };
        if (source.by_name) |name| {
            const l = &self.last;
            if (ask.named == 0 and l.key == ask.key and l.named != 0 and self.ue.objects.isAt(l.named, l.named_slot)) ask.named = l.named;
            if (ask.named == 0 and !ask.searched) {
                ask.search = name;
                ask.at = 0;
                return;
            }
            source.texture = ask.named;
        }
        const tex = source.texture;
        const kind = t.kindOf(self.ue, tex) orelse {
            ask.missing = true;
            return;
        };
        self.last = .{ .key = ask.key, .object = ask.object, .slot = self.ue.objects.slotOf(ask.object) };
        if (ask.named != 0) {
            self.last.named = ask.named;
            self.last.named_slot = self.ue.objects.slotOf(ask.named);
        }
        const w, const h = t.sizeOf(self.ue, self.loop, tex, kind);
        const streams = kind == .texture2d;
        if (streams and !ask.as_is) t.forceResident(self.loop, tex, resident_seconds);
        const modules = &(self.modules orelse return);
        const class_size: usize = @intCast(@max(self.ue.structSize(self.ue.classOf(tex) orelse 0) orelse 0, 0));
        const found = gpu.find(self.ue.mem, modules, tex, self.ue.objectSize(), class_size, w, h) orelse {
            // Its resource is made on the render thread, a frame or so after it loads
            if (ask.as_is) ask.missing = true else ask.again = true;
            return;
        };
        if (streams and !ask.as_is and w != 0 and found.width < w) {
            gpu.release(@ptrFromInt(found.handle));
            ask.again = true;
            return;
        }
        ask.texture = std.mem.zeroes(R.Texture);
        ask.texture.api = found.api;
        ask.texture.handle = found.handle;
        ask.texture.width = found.width;
        ask.texture.height = found.height;
        ask.texture.mips = found.mips;
        ask.texture.crop_x, ask.texture.crop_y, ask.texture.crop_width, ask.texture.crop_height = source.crop;
    }

    /// A loaded material's texture parameters, or a font's pages, inside it, by `Asset:Name`.
    fn listExtras(self: *Resources, ask: *Ask) void {
        const t = &(self.textures orelse return);
        if (ask.object == 0) return;
        self.last = .{ .key = ask.key, .object = ask.object, .slot = self.ue.objects.slotOf(ask.object) };
        self.addExtras(t, ask) catch {
            ask.failed = true;
        };
    }

    fn addExtras(self: *Resources, t: *const Textures, ask: *Ask) !void {
        var extras: std.ArrayList(textures_.Extra) = .empty;
        try t.extras(self.ue, ask.a, ask.object, &extras);
        const asset_path = try std.fmt.allocPrint(ask.a, "{s}.{s}", .{ ask.name[1..], ask.asset });
        for (extras.items) |e| try ask.items.append(ask.a, .{
            .path = try std.fmt.allocPrint(ask.a, "{s}:{s}", .{ asset_path, e.name }),
            .name = e.name,
            .kind = .asset,
            .type = e.type,
            .previews = .{ .texture = true },
        });
    }

    /// Loads an asset by its registry record, as `GetAsset` does, and gives it, or 0.
    fn loadAsset(self: *Resources, record: usize) usize {
        const r = self.registry orelse return 0;
        const c = r.get_asset orelse return 0;
        var params: [512]u8 align(16) = @splat(0);
        if (c.size > params.len or c.params[0] + r.stride > params.len) return 0;
        @memcpy(params[c.params[0]..][0..r.stride], @as([*]const u8, @ptrFromInt(record))[0..r.stride]);
        self.loop.call(r.helpers, c.function, params[0..c.size]);
        return std.mem.readInt(usize, params[c.params[1]..][0..@sizeOf(usize)], .little);
    }

    /// `GetAllAssets`, on disk only, which also skips making one for every object in memory.
    fn allAssets(self: *Resources) !TArray {
        const r = self.registry orelse return error.NoRegistry;
        const impl = self.registryObject(r) orelse return error.NoRegistry;
        var params: [256]u8 align(16) = @splat(0);
        if (r.get_all.size > params.len) return error.TooBig;
        params[r.on_disk.offset] |= r.on_disk.mask;
        self.loop.call(impl, r.get_all.function, params[0..r.get_all.size]);
        return std.mem.bytesToValue(TArray, params[r.get_all.params[0]..][0..@sizeOf(TArray)]);
    }

    /// From the helpers, else any object of the impl's class, its default one too, which some versions use.
    fn registryObject(self: *Resources, r: Registry) ?usize {
        if (r.get_registry) |call| if (call.size <= 64) {
            var params: [64]u8 align(16) = @splat(0);
            self.loop.call(r.helpers, call.function, params[0..call.size]);
            const got = std.mem.readInt(usize, params[call.params[0]..][0..@sizeOf(usize)], .little);
            if (got != 0) return got;
        };
        const objects = &self.ue.objects;
        for (0..objects.countPlain()) |i| {
            const obj = objects.getPlain(i);
            if (obj != 0 and plain(usize, obj + object.class) == r.impl_class) return obj;
        }
        return null;
    }

    /// An asset in `package`, by its path like `Game/Maps/Town.Town`.
    fn itemOf(self: *Resources, a: std.mem.Allocator, obj: usize, package: []const u8) !R.Item {
        var buf: [256]u8 = undefined;
        var class_buf: [256]u8 = undefined;
        const name = self.ue.nameOfLive(obj, &buf) orelse "?";
        const path = try std.fmt.allocPrint(a, "{s}.{s}", .{ package[1..], name });
        return .{
            .path = path,
            .name = path[package.len..],
            .kind = .asset,
            .type = try a.dupe(u8, self.classNameLive(obj, &class_buf)),
            .previews = .{ .texture = if (self.textures) |*t| t.previewable(self.ue, obj) else false },
            .container = if (self.textures) |*t| t.hasExtras(self.ue, obj) else false,
        };
    }

    fn classNameLive(self: *Resources, obj: usize, buf: []u8) []const u8 {
        return self.ue.nameOfLive(plain(usize, obj + object.class), buf) orelse "";
    }

    /// Reports objects new in their slots since the last pass, a slice a tick.
    fn watchSome(self: *Resources) void {
        const objects = &self.ue.objects;
        const count = objects.countPlain();
        if (self.seen.items.len < count) self.seen.appendNTimes(gpa, 0, count - self.seen.items.len) catch return;
        const started = sdk.timing.now();
        while (self.watch_at < count) : (self.watch_at += 1) {
            if (self.watch_at % 1024 == 0 and sdk.timing.now() - started > watch_budget_ns) break;
            const obj = objects.getPlain(self.watch_at);
            const was = &self.seen.items[self.watch_at];
            if (obj == was.*) continue;
            was.* = obj;
            if (obj != 0 and !self.baseline) self.loaded(obj);
        } else {
            self.watch_at = 0;
            self.baseline = false;
        }
        if (self.packages_new and started -| self.changed_at > changed_every_ns) {
            self.packages_new = false;
            self.changed_at = started;
            if (self.listing) |l| l.changed();
        }
    }

    /// A package, or an asset in one, that's new.
    fn loaded(self: *Resources, obj: usize) void {
        const flags = plain(u32, obj + object.flags);
        if (flags & template_flags != 0) return;
        var buf: [512]u8 = undefined;
        var class_buf: [256]u8 = undefined;
        if (plain(usize, obj + object.class) == self.package_class) {
            const name = self.ue.nameOfLive(obj, &buf) orelse return;
            if (!shown(name)) return;
            self.packages_new = true;
            return self.report(.package, name, "Package");
        }
        if (flags & public_flag == 0) return;
        const outer = plain(usize, obj + self.ue.outerAt());
        if (outer == 0 or plain(usize, outer + object.class) != self.package_class) return;
        const package = self.ue.nameOfLive(outer, &buf) orelse return;
        if (!shown(package) or package.len + 2 >= buf.len) return;
        const name = self.ue.nameOfLive(obj, buf[package.len + 1 ..]) orelse return;
        buf[package.len] = '.';
        self.report(.asset, buf[0 .. package.len + 1 + name.len], self.classNameLive(obj, &class_buf));
    }

    fn report(self: *Resources, kind: R.Kind, path: []const u8, type_name: []const u8) void {
        const f = self.feed orelse return;
        const ids = [_]R.Id{.{ .form = .path, .scope = "", .text = path, .value = 0 }};
        f.report(.{ .kind = kind, .ids = &ids, .type = type_name, .outcome = .loaded, .previews = .{ .texture = textures_.previewableClass(type_name) } });
    }
};

/// The registry's classes and `FAssetData`'s layout, or null if this Unreal hasn't one. Walks every object.
fn findRegistry(ue: *const Unreal) ?Registry {
    var classes: [5]usize = undefined;
    ue.findIn("/Script/AssetRegistry", &.{ "AssetRegistry", "AssetRegistryImpl", "AssetRegistryHelpers", "Default__AssetRegistryHelpers", "AssetData" }, &classes);
    // Newer engines keep AssetData in CoreUObject
    var data: [1]usize = .{classes[4]};
    if (data[0] == 0) ue.findIn("/Script/CoreUObject", &.{"AssetData"}, &data);
    const missing_class = for ([_]usize{ classes[0], classes[1], data[0] }, [_][]const u8{ "AssetRegistry", "AssetRegistryImpl", "AssetData" }) |c, n| {
        if (c == 0) break n;
    } else null;
    if (missing_class) |n| {
        log.info("No asset registry in Resources: this Unreal's missing {s}", .{n});
        return null;
    }
    var missing: []const u8 = "";
    const get_all = ue.callOf(classes[0], "GetAllAssets", &.{"OutAssetData"}, &missing) catch {
        log.info("No asset registry in Resources: this Unreal's missing {s}", .{missing});
        return null;
    };
    const asset_data = data[0];
    const get_registry: ?Unreal.Call = if (classes[2] != 0 and classes[3] != 0)
        ue.callOf(classes[2], "GetAssetRegistry", &.{"ReturnValue"}, &missing) catch null
    else
        null;
    const class_at = if (ue.offsetOf(asset_data, "AssetClassPath")) |at| at + ue.name_size else ue.offsetOf(asset_data, "AssetClass");
    const fields = .{ "PackageName", "AssetName" };
    var at: [2]usize = undefined;
    inline for (fields, &at) |f, *o| o.* = ue.offsetOf(asset_data, f) orelse {
        log.info("No asset registry in Resources: AssetData has no {s}", .{f});
        return null;
    };
    const r: Registry = .{
        .impl_class = classes[1],
        .helpers = classes[3],
        .get_registry = get_registry,
        .get_asset = if (classes[2] != 0 and classes[3] != 0) ue.callOf(classes[2], "GetAsset", &.{ "InAssetData", "ReturnValue" }, &missing) catch null else null,
        .get_all = get_all,
        .on_disk = ue.bitOf(get_all.function, "bIncludeOnlyOnDiskAssets") orelse {
            log.info("No asset registry in Resources: GetAllAssets has no bIncludeOnlyOnDiskAssets", .{});
            return null;
        },
        .stride = @intCast(ue.structSize(asset_data) orelse return null),
        .package_at = at[0],
        .asset_at = at[1],
        .class_at = class_at orelse {
            log.info("No asset registry in Resources: AssetData has no AssetClass", .{});
            return null;
        },
    };
    if (r.stride == 0) return null;
    return r;
}

/// Packages worth listing: the game's and the engine's content, not code or scratch.
fn shown(name: []const u8) bool {
    if (name.len < 2 or name[0] != '/') return false;
    for ([_][]const u8{ "/Script/", "/Temp/", "/Memory/", "/Engine/Transient" }) |skip| {
        if (std.mem.startsWith(u8, name, skip)) return false;
    }
    return true;
}

/// The explorer's path for a reported id: the object's path without its first slash.
fn itemPath(a: std.mem.Allocator, id: R.Id) ![]const u8 {
    if (id.form != .path or id.text.len < 2 or id.text[0] != '/') return error.NotFound;
    return a.dupe(u8, id.text[1..]);
}

fn plain(comptime T: type, at: usize) T {
    return @as(*align(1) const T, @ptrFromInt(at)).*;
}

test "packages shown" {
    try std.testing.expect(shown("/Game/Maps/Town"));
    try std.testing.expect(shown("/Engine/EngineMaterials/DefaultMaterial"));
    try std.testing.expect(!shown("/Script/Engine"));
    try std.testing.expect(!shown("/Engine/Transient"));
    try std.testing.expect(!shown("None"));
}

test "item path of an id" {
    const a = std.testing.allocator;
    const p = try itemPath(a, .{ .form = .path, .scope = "", .text = "/Game/T_Hero.T_Hero", .value = 0 });
    defer a.free(p);
    try std.testing.expectEqualStrings("Game/T_Hero.T_Hero", p);
    try std.testing.expectError(error.NotFound, itemPath(a, .{ .form = .name, .scope = "", .text = "x", .value = 0 }));
}
