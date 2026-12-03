//! Addressables' catalogs: every bundle they know, loaded or not, and the assets in each. They're plain C#,
//! so they're read from a worker through their public interfaces, which reach any version's own classes.
//! Everything kept across calls is held, since CoreCLR moves objects and the others collect them.

const std = @import("std");
const sdk = @import("wraith_sdk");

const W = sdk.api.wraith;
const Value = W.Managed.Value;
const log = sdk.log.scoped(.unity);
const gpa = std.heap.smp_allocator;

/// Most locations read, over every catalog
const max_locations = 500_000;

const enumerable = "System.Collections.IEnumerable";
const enumerator = "System.Collections.IEnumerator";
const locator_trait = "UnityEngine.AddressableAssets.ResourceLocators.IResourceLocator";
const location_trait = "UnityEngine.ResourceManagement.ResourceLocations.IResourceLocation";
const location_map = "UnityEngine.AddressableAssets.ResourceLocators.ResourceLocationMap";

pub const Asset = struct {
    /// Its address, the key it's loaded by
    address: []const u8,
    /// Where its provider finds it, like its path in its bundle
    id: []const u8,
    /// Its type's short name
    type: []const u8,
};

pub const Bundle = struct {
    /// Like `aa/StandaloneWindows64/chars.bundle`
    path: []const u8,
    /// Where it's loaded from, a file or a URL
    file: []const u8,
    assets: std.ArrayList(Asset) = .empty,
};

pub const Catalog = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    bundles: std.ArrayList(Bundle) = .empty,
    /// Assets without a bundle, like ones from Resources or scenes in the build
    loose: std.ArrayList(Asset) = .empty,
    /// The catalogs it's from, by their locators' ids, so it's read again only when they change
    key: u64 = 0,

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
        self.* = .{};
    }

    pub fn bundleAt(self: *const Catalog, path: []const u8) ?*const Bundle {
        for (self.bundles.items) |*b| if (std.mem.eql(u8, b.path, path)) return b;
        return null;
    }
};

pub const Read = union(enum) {
    /// The game hasn't Addressables
    none,
    /// Its catalogs are the ones `known` came from
    same,
    fresh: Catalog,
};

/// The catalogs as they are now, unless they're the ones keyed `known`. Gives up once `stop` is set.
pub fn read(m: W.Managed, known: u64, stop: *const std.atomic.Value(bool)) !Read {
    var r: Reader = .{ .m = m, .stop = stop };
    defer r.deinit();
    const locators = r.holdValue(r.call("UnityEngine.AddressableAssets.Addressables", "get_ResourceLocators", 0, &.{}) catch return .none) catch return .none;
    defer r.release(locators);
    const ids = try r.locatorIds(locators);
    if (ids.count == 0) return .none;
    if (ids.key == known) return .same;
    var next: Catalog = .{ .key = ids.key };
    errdefer next.deinit();
    var b: Builder = .{ .r = &r, .catalog = &next };
    defer b.deinit();
    try r.each(locators, &b, Builder.locator);
    log.debug("Addressables: {d} bundles from {d} catalogs", .{ next.bundles.items.len, ids.count });
    return .{ .fresh = next };
}

/// Calls into the game's C#, any thread.
const Reader = struct {
    m: W.Managed,
    stop: *const std.atomic.Value(bool),
    /// Its type names, by the `System.Type`'s address
    types: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
    types_arena: std.heap.ArenaAllocator = .init(gpa),
    read: u32 = 0,

    fn deinit(self: *Reader) void {
        self.types.deinit(gpa);
        self.types_arena.deinit();
    }

    fn call(self: *Reader, class: []const u8, method: []const u8, target: usize, args: []const Value) !Value {
        return self.m.invoke(class, method, target, args);
    }

    /// `method` on a held object.
    fn on(self: *Reader, class: []const u8, method: []const u8, held: u32) !Value {
        return self.call(class, method, try self.m.heldAt(held), &.{});
    }

    fn holdValue(self: *Reader, v: Value) !u32 {
        if (v.kind != .object or v.object == 0) return error.Null;
        return self.m.hold(v.object);
    }

    fn release(self: *Reader, held: u32) void {
        self.m.release(held);
    }

    /// A string property, copied into `a`.
    fn text(self: *Reader, a: std.mem.Allocator, class: []const u8, method: []const u8, held: u32) []const u8 {
        const v = self.on(class, method, held) catch return "";
        return if (v.kind == .text) a.dupe(u8, v.text) catch "" else "";
    }

    /// `f(ctx, item)` for each item, held while it runs, of a held `IEnumerable`.
    fn each(self: *Reader, list: u32, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32) anyerror!void) !void {
        const it = try self.holdValue(try self.on(enumerable, "GetEnumerator", list));
        defer self.release(it);
        while (self.read < max_locations) {
            if (self.stop.load(.acquire)) return error.Stopped;
            const more = try self.on(enumerator, "MoveNext", it);
            if (!more.flag) return;
            self.read += 1;
            const item = self.holdValue(try self.on(enumerator, "get_Current", it)) catch continue;
            defer self.release(item);
            try f(ctx, item);
        }
    }

    const Ids = struct { key: u64, count: u32 };

    fn locatorIds(self: *Reader, locators: u32) !Ids {
        const Ctx = struct {
            r: *Reader,
            hash: std.hash.Wyhash = .init(0),
            count: u32 = 0,

            fn add(c: *@This(), locator: u32) !void {
                var buf: [512]u8 = undefined;
                var fba: std.heap.FixedBufferAllocator = .init(&buf);
                c.hash.update(c.r.text(fba.allocator(), locator_trait, "get_LocatorId", locator));
                c.hash.update("\x00");
                c.count += 1;
            }
        };
        var ctx: Ctx = .{ .r = self };
        try self.each(locators, &ctx, Ctx.add);
        self.read = 0;
        return .{ .key = ctx.hash.final() ^ ctx.count, .count = ctx.count };
    }

    /// A held `System.Type`'s short name, asked once a type.
    fn typeName(self: *Reader, location: u32) []const u8 {
        const t = self.on(location_trait, "get_ResourceType", location) catch return "";
        if (t.kind != .object or t.object == 0) return "";
        if (self.types.get(t.object)) |n| return n;
        const full = self.call("System.Type", "get_Name", t.object, &.{}) catch return "";
        if (full.kind != .text) return "";
        const n = self.types_arena.allocator().dupe(u8, full.text) catch return "";
        self.types.put(gpa, t.object, n) catch {};
        return n;
    }
};

/// Fills a catalog from each locator's locations.
const Builder = struct {
    r: *Reader,
    catalog: *Catalog,
    /// Bundles by their files
    by_file: std.StringHashMapUnmanaged(u32) = .empty,
    /// Each set of dependencies' bundle, by its hash, so each set's looked through once
    by_deps: std.AutoHashMapUnmanaged(i64, ?u32) = .empty,
    /// What's been added, for catalogs that list a location under each of its keys
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *Builder) void {
        self.by_file.deinit(gpa);
        self.by_deps.deinit(gpa);
        self.seen.deinit(gpa);
    }

    fn a(self: *Builder) std.mem.Allocator {
        return self.catalog.arena.allocator();
    }

    fn locator(self: *Builder, held: u32) !void {
        // Addressables 1.21 and up list them all
        if (self.r.on(locator_trait, "get_AllLocations", held)) |all| {
            const list = self.r.holdValue(all) catch return;
            defer self.r.release(list);
            return self.r.each(list, self, location);
        } else |_| {}
        // Before, a map of keys to the locations they find
        const object = self.r.m.heldAt(held) catch return;
        const class = self.r.m.classOf(object) catch return;
        if (!std.mem.eql(u8, class, location_map)) return log.debug("Addressables: can't list a {s}", .{class});
        const map = self.r.holdValue(self.r.on(location_map, "get_Locations", held) catch return) catch return;
        defer self.r.release(map);
        const values = self.r.holdValue(self.r.on("System.Collections.IDictionary", "get_Values", map) catch return) catch return;
        defer self.r.release(values);
        try self.r.each(values, self, locations);
    }

    fn locations(self: *Builder, list: u32) !void {
        try self.r.each(list, self, location);
    }

    fn location(self: *Builder, held: u32) !void {
        const r = self.r;
        const al = self.a();
        const provider = r.text(al, location_trait, "get_ProviderId", held);
        const id = r.text(al, location_trait, "get_InternalId", held);
        if (id.len == 0) return;
        if (isBundle(provider)) {
            _ = try self.bundle(id);
            return;
        }
        const t = r.typeName(held);
        // Under each of its keys before 1.21
        const key = try std.mem.concat(al, u8, &.{ id, "\x00", t });
        const gop = try self.seen.getOrPut(gpa, key);
        if (gop.found_existing) return;
        const asset: Asset = .{ .address = r.text(al, location_trait, "get_PrimaryKey", held), .id = id, .type = t };
        if (try self.bundleOf(held)) |b| {
            try self.catalog.bundles.items[b].assets.append(al, asset);
        } else try self.catalog.loose.append(al, asset);
    }

    /// The bundle at `file`, added if it's new.
    fn bundle(self: *Builder, file: []const u8) !u32 {
        if (self.by_file.get(file)) |b| return b;
        const n: u32 = @intCast(self.catalog.bundles.items.len);
        // Folders in the explorer go by `/`
        const path = try self.a().dupe(u8, relative(file));
        std.mem.replaceScalar(u8, path, '\\', '/');
        try self.catalog.bundles.append(self.a(), .{ .path = path, .file = file });
        try self.by_file.put(gpa, file, n);
        return n;
    }

    /// The bundle among a location's dependencies.
    fn bundleOf(self: *Builder, held: u32) !?u32 {
        const r = self.r;
        const has = r.on(location_trait, "get_HasDependencies", held) catch return null;
        if (!has.flag) return null;
        const hash = (r.on(location_trait, "get_DependencyHashCode", held) catch Value{ .kind = .none }).integer;
        if (self.by_deps.get(hash)) |b| return b;
        const deps = r.holdValue(r.on(location_trait, "get_Dependencies", held) catch return null) catch return null;
        defer r.release(deps);
        const Find = struct {
            b: *Builder,
            found: ?u32 = null,

            fn dep(f: *@This(), d: u32) !void {
                if (f.found != null) return;
                const al = f.b.a();
                if (!isBundle(f.b.r.text(al, location_trait, "get_ProviderId", d))) return;
                const file = f.b.r.text(al, location_trait, "get_InternalId", d);
                if (file.len > 0) f.found = try f.b.bundle(file);
            }
        };
        var find: Find = .{ .b = self };
        // Their own count, so a catalog's limit isn't spent on them
        const was = r.read;
        try r.each(deps, &find, Find.dep);
        r.read = was;
        try self.by_deps.put(gpa, hash, find.found);
        return find.found;
    }
};

/// Addressables' bundle providers, and games' own built on them.
fn isBundle(provider: []const u8) bool {
    return std.mem.endsWith(u8, provider, "AssetBundleProvider");
}

/// A bundle's file from its build folder, `aa/` on, else from StreamingAssets, else its name.
pub fn relative(file: []const u8) []const u8 {
    var i = file.len;
    while (i > 0) : (i -= 1) {
        const rest = file[i - 1 ..];
        if (rest.len > 4 and (rest[0] == '/' or rest[0] == '\\') and std.ascii.startsWithIgnoreCase(rest[1..], "aa") and (rest[3] == '/' or rest[3] == '\\')) return file[i..];
    }
    for ([_][]const u8{ "StreamingAssets/", "StreamingAssets\\" }) |marker| {
        if (std.mem.indexOf(u8, file, marker)) |at| return file[at + marker.len ..];
    }
    return std.fs.path.basename(file);
}

test "bundles are named from their build folder on" {
    const t = std.testing;
    try t.expectEqualStrings("aa/StandaloneWindows64/chars.bundle", relative("C:/Games/Example/Example_Data/StreamingAssets/aa/StandaloneWindows64/chars.bundle"));
    try t.expectEqualStrings("aa\\StandaloneWindows64\\ui.bundle", relative("D:\\Example_Data\\StreamingAssets\\aa\\StandaloneWindows64\\ui.bundle"));
    try t.expectEqualStrings("remote/ui.bundle", relative("C:/Example_Data/StreamingAssets/remote/ui.bundle"));
    try t.expectEqualStrings("ui.bundle", relative("https://example.com/content/ui.bundle"));
    try t.expect(isBundle("UnityEngine.ResourceManagement.ResourceProviders.AssetBundleProvider"));
    try t.expect(!isBundle("UnityEngine.ResourceManagement.ResourceProviders.BundledAssetProvider"));
}
